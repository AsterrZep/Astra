#include "priv.h"

/* ============================================================
 * Astra Seed Compiler — Parser
 * Recursive descent + Pratt parsing
 * ============================================================ */

/* Maximum recursion depth of the recursive-descent parser.
 *
 * Hostile or machine-generated input can nest constructs until the C stack
 * overflows: 20k parentheses, `{` blocks, call chains, array literals or `if`
 * chains each segfaulted the compiler (stack-overflow under ASan), and the
 * compiler takes its input from the filesystem, so it cannot trust it.
 * Bounding the depth here also bounds the depth the type checker and the
 * emitter later walk, because all three traverse the same tree. 256 is far
 * above anything readable by a human and far below the ~8 MB default stack. */
#define PARSER_MAX_DEPTH 256

struct Parser {
    Lexer        *lexer;
    Arena        *arena;
    StringTable  *strings;
    Token         current;
    Token         previous;
    bool          had_error;
    /* Per-declaration error accounting: had_error is a sticky file-wide bit
     * (cleared only at creation), so after the first error it cannot tell
     * whether the CURRENT declaration failed. parse_declaration counts the
     * errors each statement produces and always synchronizes on a new one
     * (audit §2.11). */
    size_t        error_count;
    /* Current recursion depth (see PARSER_MAX_DEPTH). Zeroed by arena_new. */
    int           depth;
    /* Set once the depth limit is breached. Unlike an ordinary syntax error,
     * this is not recoverable: error recovery would re-descend the remaining
     * input and either loop over it or overflow the stack anyway. All parse
     * loops stop on this flag, so a deep input costs one diagnostic. */
    bool          aborted;
    /* Set while parsing a construct whose trailing `{` belongs to the
     * construct itself (if/while/for conditions), so an identifier followed
     * by `{` is not mistaken for a struct literal. */
    bool          no_struct_lit;
    /* True when the statement just parsed was terminated by a `;`. A block's
     * trailing expression must NOT be: `Block ::= "{" Statement* Expression?
     * "}"` is how research/001 §4.2 says a value is discarded. Without this
     * flag an expression statement ending in `;` was indistinguishable from a
     * tail expression, because optional_semi swallows both `;` and newlines. */
    bool          last_stmt_semi;
    /* True while parsing the items of a trait or impl block: a typeless
     * `self` receiver is legal only there (research/001 §12.1 FunctionParam;
     * `self` stays a plain identifier everywhere else, so `let self = 5`
     * keeps compiling). */
    bool          allow_self;
    /* True only inside a trait block: a method may be a signature without a
     * body (`fn show(self)`), the trait-item form of research/001 §12.1. */
    bool          allow_sig_only;
};

/* -----------------------------------------------------------
 * Utility
 * ----------------------------------------------------------- */

static void parser_error(Parser *p, const char *msg) {
    /* B3: a parse error ends the current `<...>` context; a truncated
     * `fn f<T` must not leave `>>` lexing as two `>` tokens for the rest
     * of the file. */
    p->lexer->gt_depth = 0;
    /* A TOKEN_ERROR carries the lexer's own diagnostic in its text (unterminated
     * string, integer literal out of range, bad escape…). Reporting the parser's
     * generic "unexpected token" instead threw that away and left the caller with
     * a position but no cause, so the lexer's message wins whenever the offending
     * token is one — this is the single place every lexer error reaches the user
     * through. */
    if (p->aborted) return;
    if (p->current.kind == TOKEN_ERROR) {
        srcloc_print(p->current.loc);
        fprintf(stderr, ": error: %.*s\n", (int)p->current.text.len, p->current.text.str);
        p->had_error = true;
        p->error_count++;
        return;
    }
    srcloc_print(p->current.loc);
    fprintf(stderr, ": error: %s\n", msg);
    p->had_error = true;
    p->error_count++;
}

/* Enter one level of recursion, or refuse and report once. Reporting only the
 * first breach keeps a 20k-deep input from printing 20k error lines while it
 * unwinds. */
static bool parser_enter(Parser *p) {
    if (p->aborted) return false;
    if (p->depth >= PARSER_MAX_DEPTH) {
        char msg[64];
        snprintf(msg, sizeof(msg), "nesting too deep (max %d)", PARSER_MAX_DEPTH);
        parser_error(p, msg);   /* must run before the seal: parser_error
                                 * is silent once aborted, and reporting the
                                 * first breach is its whole contract */
        p->aborted = true;      /* seal: the unwind prints nothing more */
        return false;
    }
    p->depth++;
    return true;
}

static void parser_leave(Parser *p) {
    if (p->depth > 0) p->depth--;
}

static void advance(Parser *p) {
    p->previous = p->current;
    p->current  = lexer_next(p->lexer);
}

static bool check(Parser *p, TokenKind kind) {
    return p->current.kind == kind;
}

static bool match(Parser *p, TokenKind kind) {
    if (check(p, kind)) {
        advance(p);
        return true;
    }
    return false;
}

static bool expect(Parser *p, TokenKind kind, const char *msg) {
    if (check(p, kind)) {
        advance(p);
        /* A `>` closed a `<...>` list: drop out of generic mode so a later
         * `>>` lexes as a shift again (paired with the increments in
         * parse_generic_params and parse_type). */
        if (kind == TOKEN_GT && p->lexer->gt_depth > 0)
            p->lexer->gt_depth--;
    } else {
        if (kind == TOKEN_GT && p->lexer->gt_depth > 0)
            p->lexer->gt_depth--;
        if (p->aborted) return false; /* the breach report already ended the diagnostics */
        srcloc_print(p->current.loc);
        fprintf(stderr, ": error: expected %s, got %s\n", msg, token_kind_name(p->current.kind));
        p->had_error = true;
        p->error_count++;
        return false;
    }
    return true;
}

/* Skip newlines */
static void skip_newlines(Parser *p) {
    while (check(p, TOKEN_NEWLINE)) advance(p);
}

/* Error recovery: skip tokens until a sync point */
static void synchronize(Parser *p) {
    while (!check(p, TOKEN_EOF)) {
        if (check(p, TOKEN_SEMICOLON) || check(p, TOKEN_RBRACE)) return;
        switch (p->current.kind) {
            case TOKEN_FN: case TOKEN_STRUCT: case TOKEN_ENUM:
            case TOKEN_TRAIT: case TOKEN_IMPL:
            case TOKEN_LET: case TOKEN_CONST: case TOKEN_USE:
            case TOKEN_IMPORT: case TOKEN_FROM: case TOKEN_PUB:
            case TOKEN_IF: case TOKEN_WHILE: case TOKEN_FOR:
            case TOKEN_RETURN: case TOKEN_BREAK: case TOKEN_CONTINUE:
                return;
            default:
                break;
        }
        advance(p);
    }
}

/* Consume optional semicolons and newlines, recording whether a real `;` was
 * seen: a statement terminated by one has no value (research/001 §4.2). */
static void optional_semi(Parser *p) {
    while (check(p, TOKEN_NEWLINE) || check(p, TOKEN_SEMICOLON)) {
        if (check(p, TOKEN_SEMICOLON)) p->last_stmt_semi = true;
        advance(p);
    }
}

/* -----------------------------------------------------------
 * Forward declarations
 * ----------------------------------------------------------- */

static Node *parse_statement(Parser *p);
static Node *parse_declaration(Parser *p);
static Node *parse_block(Parser *p);
static Node *parse_block_impl(Parser *p);
static Node *parse_type(Parser *p);
static Node *parse_type_impl(Parser *p);
static Node *parse_pattern(Parser *p);

/* -----------------------------------------------------------
 * Growable list helper (arena-backed)
 * ----------------------------------------------------------- */

static void node_list_push(Parser *p, Node ***data, size_t *len, size_t *cap, Node *n) {
    if (*len >= *cap) {
        size_t new_cap = *cap == 0 ? 8 : *cap * 2;
        Node **nd = arena_new_array(p->arena, Node *, new_cap);
        if (*data) memcpy(nd, *data, sizeof(Node *) * (*len));
        *data = nd;
        *cap  = new_cap;
    }
    (*data)[(*len)++] = n;
}

static void istring_list_push(Parser *p, InternedString **data, size_t *len,
                              size_t *cap, InternedString s) {
    if (*len >= *cap) {
        size_t new_cap = *cap == 0 ? 8 : *cap * 2;
        InternedString *nd = arena_new_array(p->arena, InternedString, new_cap);
        if (*data) memcpy(nd, *data, sizeof(InternedString) * (*len));
        *data = nd;
        *cap  = new_cap;
    }
    (*data)[(*len)++] = s;
}

/* -----------------------------------------------------------
 * Pratt parsing — expression precedence
 * ----------------------------------------------------------- */

typedef enum {
    PREC_NONE,
    PREC_ASSIGN,   /* = */
    PREC_COALESCE, /* ?? (right associative) */
    PREC_RANGE,    /* .. ..= */
    PREC_OR,       /* || */
    PREC_AND,      /* && */
    PREC_BIT_OR,   /* | */
    PREC_BIT_XOR,  /* ^ */
    PREC_BIT_AND,  /* & */
    PREC_EQ,       /* == != */
    PREC_COMP,     /* < > <= >= */
    PREC_SHIFT,    /* << >> */
    PREC_ADD,      /* + - */
    PREC_MUL,      /* * / % */
    PREC_UNARY,    /* - ! ~ & * */
    PREC_POSTFIX,  /* () [] . */
    PREC_PRIMARY,
} Precedence;

typedef Node *(*ParseFn)(Parser *p, Node *left, Precedence prec);

/* -----------------------------------------------------------
 * Forward declarations (after Precedence)
 * ----------------------------------------------------------- */

static Node *parse_expression(Parser *p);
static Node *parse_expression_with_prec(Parser *p, Precedence min_prec);
static Node *parse_expression_impl(Parser *p, Precedence min_prec);

/* -----------------------------------------------------------
 * Primary expressions
 * ----------------------------------------------------------- */

static Node *parse_int_lit(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    Node *n = node_new(p->arena, NODE_INT_LIT, p->previous.loc);
    n->as.int_lit.value = p->previous.literal.int_val;
    return n;
}

static Node *parse_float_lit(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    Node *n = node_new(p->arena, NODE_FLOAT_LIT, p->previous.loc);
    n->as.float_lit.value = p->previous.literal.float_val;
    return n;
}

static Node *parse_string_lit(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    Node *n = node_new(p->arena, NODE_STRING_LIT, p->previous.loc);
    n->as.string_lit.value = p->previous.text;
    return n;
}

static Node *parse_bool_lit(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    Node *n = node_new(p->arena, NODE_BOOL_LIT, p->previous.loc);
    n->as.bool_lit.value = (p->previous.kind == TOKEN_TRUE);
    return n;
}

static Node *parse_ident(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    Node *n = node_new(p->arena, NODE_IDENT, p->previous.loc);
    n->as.ident.name = p->previous.text;
    return n;
}

static Node *parse_paren(Parser *p, Node *left, Precedence prec) {
    (void)left; (void)prec;
    /* Parenthesised expressions may contain struct literals. */
    bool saved = p->no_struct_lit;
    p->no_struct_lit = false;
    Node *expr = parse_expression_with_prec(p, PREC_NONE);
    p->no_struct_lit = saved;
    expect(p, TOKEN_RPAREN, "')'");
    return expr;
}

/* -----------------------------------------------------------
 * Pratt — infix operators
 * ----------------------------------------------------------- */

static BinaryOp token_to_binary_op(TokenKind kind) {
    switch (kind) {
        case TOKEN_PLUS:    return OP_ADD;
        case TOKEN_MINUS:   return OP_SUB;
        case TOKEN_STAR:    return OP_MUL;
        case TOKEN_SLASH:   return OP_DIV;
        case TOKEN_PERCENT: return OP_MOD;
        case TOKEN_EQ_EQ:   return OP_EQ;
        case TOKEN_NEQ:     return OP_NEQ;
        case TOKEN_LT:      return OP_LT;
        case TOKEN_GT:      return OP_GT;
        case TOKEN_LE:      return OP_LE;
        case TOKEN_GE:      return OP_GE;
        case TOKEN_AND_AND: return OP_AND;
        case TOKEN_OR_OR:   return OP_OR;
        case TOKEN_AMP:     return OP_BIT_AND;
        case TOKEN_PIPE:    return OP_BIT_OR;
        case TOKEN_CARET:   return OP_BIT_XOR;
        case TOKEN_SHL:     return OP_SHL;
        case TOKEN_SHR:     return OP_SHR;
        default:            return OP_ADD; /* unreachable */
    }
}

static Precedence token_to_prec(TokenKind kind) {
    switch (kind) {
        case TOKEN_EQ:
            return PREC_ASSIGN;
        case TOKEN_COALESCE:
            return PREC_COALESCE;
        case TOKEN_OR_OR:
            return PREC_OR;
        case TOKEN_AND_AND:
            return PREC_AND;
        case TOKEN_PIPE:
            return PREC_BIT_OR;
        case TOKEN_CARET:
            return PREC_BIT_XOR;
        case TOKEN_AMP:
            return PREC_BIT_AND;
        case TOKEN_EQ_EQ: case TOKEN_NEQ:
            return PREC_EQ;
        case TOKEN_LT: case TOKEN_GT: case TOKEN_LE: case TOKEN_GE:
            return PREC_COMP;
        case TOKEN_SHL: case TOKEN_SHR:
            return PREC_SHIFT;
        case TOKEN_PLUS: case TOKEN_MINUS:
            return PREC_ADD;
        case TOKEN_STAR: case TOKEN_SLASH: case TOKEN_PERCENT:
            return PREC_MUL;
        case TOKEN_DOTDOT: case TOKEN_DOTDOT_EQ:
            return PREC_RANGE;
        case TOKEN_LPAREN: case TOKEN_LBRACKET: case TOKEN_DOT:
        case TOKEN_QUESTION:
            return PREC_POSTFIX;
        default:
            return PREC_NONE;
    }
}

static Node *coalesce_builtin_pattern(Parser *p, BuiltinVariantKind kind,
                                      Node *payload, SrcLoc loc) {
    Node *n = node_new(p->arena, NODE_PATTERN_BUILTIN_VARIANT, loc);
    n->as.pattern_builtin_variant.kind = kind;
    n->as.pattern_builtin_variant.payload = payload;
    return n;
}

static Node *coalesce_bind_pattern(Parser *p, SrcLoc loc, const char *name) {
    Node *n = node_new(p->arena, NODE_PATTERN_BIND, loc);
    n->as.pattern_bind.name = string_intern_cstr(p->strings, name);
    return n;
}

static Node *coalesce_ident(Parser *p, SrcLoc loc, const char *name) {
    Node *n = node_new(p->arena, NODE_IDENT, loc);
    n->as.ident.name = string_intern_cstr(p->strings, name);
    return n;
}

/* `lhs ?? rhs`: match lhs { some(v) => v, ok(v) => v, none => rhs, err(_) => rhs }.
 * Only one arm runs, so rhs is evaluated lazily once. */
static Node *build_coalesce(Parser *p, Node *left, Node *right, SrcLoc loc) {
    const char *bind = "__coalesce_payload";
    Node *m = node_new(p->arena, NODE_MATCH, loc);
    m->as.match_expr.target = left;
    m->as.match_expr.arms.data = arena_new_array(p->arena, MatchArm, 4);
    m->as.match_expr.arms.len = 4;
    m->as.match_expr.arms.cap = 4;

    m->as.match_expr.arms.data[0].pattern =
        coalesce_builtin_pattern(p, BUILTIN_VARIANT_SOME,
                                 coalesce_bind_pattern(p, loc, bind), loc);
    m->as.match_expr.arms.data[0].guard = NULL;
    m->as.match_expr.arms.data[0].body = coalesce_ident(p, loc, bind);

    m->as.match_expr.arms.data[1].pattern =
        coalesce_builtin_pattern(p, BUILTIN_VARIANT_OK,
                                 coalesce_bind_pattern(p, loc, bind), loc);
    m->as.match_expr.arms.data[1].guard = NULL;
    m->as.match_expr.arms.data[1].body = coalesce_ident(p, loc, bind);

    m->as.match_expr.arms.data[2].pattern =
        coalesce_builtin_pattern(p, BUILTIN_VARIANT_NONE, NULL, loc);
    m->as.match_expr.arms.data[2].guard = NULL;
    m->as.match_expr.arms.data[2].body = right;

    m->as.match_expr.arms.data[3].pattern =
        coalesce_builtin_pattern(p, BUILTIN_VARIANT_ERR,
                                 node_new(p->arena, NODE_PATTERN_WILDCARD, loc), loc);
    m->as.match_expr.arms.data[3].guard = NULL;
    m->as.match_expr.arms.data[3].body = right;
    return m;
}

static Node *parse_binary(Parser *p, Node *left, Precedence prec) {
    TokenKind op_kind = p->previous.kind;
    SrcLoc loc = p->previous.loc;
    if (op_kind == TOKEN_COALESCE) {
        /* Right-associative, like C# `??`: parse the rhs at this precedence. */
        Node *right = parse_expression_with_prec(p, prec);
        return build_coalesce(p, left, right, loc);
    }
    Precedence next = (Precedence)((int)prec + 1);
    Node *right = parse_expression_with_prec(p, next);
    Node *n = node_new(p->arena, NODE_BINARY_OP, loc);
    n->as.binary.op   = token_to_binary_op(op_kind);
    n->as.binary.left  = left;
    n->as.binary.right = right;
    return n;
}

/* `LValue ::= Identifier | LValue "." Identifier | LValue "[" Expression "]"`
 *
 * research/001 §12.1 writes `Assignment ::= LValue "=" Assignment` but never
 * defines LValue anywhere in the report. The shape above is the one the AST can
 * actually represent, and the typechecker enforces the mutability of the root
 * binding. See src/constructs/assign.c, which owns the Assignment production. */
static bool node_is_lvalue(Node *n) {
    while (n) {
        switch (n->kind) {
        case NODE_IDENT:
            return true;
        case NODE_FIELD_ACCESS:
            n = n->as.field_access.object;
            break;
        case NODE_INDEX:
            n = n->as.index.object;
            break;
        default:
            return false;
        }
    }
    return false;
}

static Node *parse_assignment(Parser *p, Node *left, Precedence prec) {
    if (!node_is_lvalue(left)) {
        parser_error(p, "invalid assignment target");
        return left;
    }
    SrcLoc loc = left->loc;
    Node *value = parse_expression_with_prec(p, prec);
    Node *n = node_new(p->arena, NODE_ASSIGN, loc);
    n->as.assign.target = left;
    if (left->kind == NODE_IDENT) {
        n->as.assign.name = left->as.ident.name;
    }
    n->as.assign.value = value;
    return n;
}

static Node *parse_call(Parser *p, Node *left, Precedence prec) {
    (void)prec;
    SrcLoc loc = left->loc;
    Node *n = node_new(p->arena, NODE_CALL, loc);
    n->as.call.callee = left;
    /* parse argument list */
    if (!check(p, TOKEN_RPAREN)) {
        do {
            Node *arg = parse_expression(p);
            /* da_push for args */
            if (n->as.call.args.len >= n->as.call.args.cap) {
                size_t new_cap = n->as.call.args.cap == 0 ? 8 : n->as.call.args.cap * 2;
                Node **new_data = arena_new_array(p->arena, Node *, new_cap);
                if (n->as.call.args.data) {
                    memcpy(new_data, n->as.call.args.data, sizeof(Node *) * n->as.call.args.len);
                }
                n->as.call.args.data = new_data;
                n->as.call.args.cap  = new_cap;
            }
            n->as.call.args.data[n->as.call.args.len++] = arg;
        } while (match(p, TOKEN_COMMA));
    }
    expect(p, TOKEN_RPAREN, "')'");
    return n;
}

static Node *parse_range(Parser *p, Node *left, TokenKind kind) {
    SrcLoc loc = left->loc;
    Precedence next = (Precedence)((int)token_to_prec(kind) + 1);
    Node *end = NULL;
    /* Open-ended ranges (`0..`) are allowed when the following token cannot
     * start an expression. */
    switch (p->current.kind) {
        case TOKEN_RBRACE: case TOKEN_RPAREN: case TOKEN_RBRACKET:
        case TOKEN_SEMICOLON: case TOKEN_NEWLINE: case TOKEN_EOF:
        case TOKEN_COMMA:
            break;
        default:
            end = parse_expression_with_prec(p, next);
            break;
    }
    Node *n = node_new(p->arena, NODE_RANGE, loc);
    n->as.range.start     = left;
    n->as.range.end       = end;
    n->as.range.inclusive = (kind == TOKEN_DOTDOT_EQ);
    return n;
}

static Node *parse_array_literal(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_ARRAY_LIT, loc);
    n->as.array_lit.elems.data = NULL;
    n->as.array_lit.elems.len  = 0;
    n->as.array_lit.elems.cap  = 0;

    skip_newlines(p);
    if (!check(p, TOKEN_RBRACKET)) {
        for (;;) {
            skip_newlines(p);
            Node *elem = parse_expression(p);
            node_list_push(p, &n->as.array_lit.elems.data,
                           &n->as.array_lit.elems.len,
                           &n->as.array_lit.elems.cap, elem);
            skip_newlines(p);
            if (!match(p, TOKEN_COMMA)) break;
            if (check(p, TOKEN_RBRACKET)) break; /* trailing comma */
        }
    }
    expect(p, TOKEN_RBRACKET, "']'");
    return n;
}

/* Parse `Name { field: value, ... }`. `p->current` is the `{`. */
static Node *parse_struct_literal(Parser *p, InternedString name, SrcLoc loc) {
    Node *n = node_new(p->arena, NODE_STRUCT_LIT, loc);
    n->as.struct_lit.name = name;
    n->as.struct_lit.field_names.data = NULL;
    n->as.struct_lit.field_names.len  = 0;
    n->as.struct_lit.field_names.cap  = 0;
    n->as.struct_lit.field_values.data = NULL;
    n->as.struct_lit.field_values.len  = 0;
    n->as.struct_lit.field_values.cap  = 0;

    expect(p, TOKEN_LBRACE, "'{'");
    skip_newlines(p);

    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) {
        expect(p, TOKEN_IDENT, "field name");
        InternedString fname = p->previous.text;
        expect(p, TOKEN_COLON, "':'");

        bool saved = p->no_struct_lit;
        p->no_struct_lit = false;
        Node *value = parse_expression(p);
        p->no_struct_lit = saved;

        istring_list_push(p, &n->as.struct_lit.field_names.data,
                          &n->as.struct_lit.field_names.len,
                          &n->as.struct_lit.field_names.cap, fname);
        node_list_push(p, &n->as.struct_lit.field_values.data,
                       &n->as.struct_lit.field_values.len,
                       &n->as.struct_lit.field_values.cap, value);

        skip_newlines(p);
        if (!match(p, TOKEN_COMMA)) break;
        skip_newlines(p);
    }
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

static Node *parse_index(Parser *p, Node *left, Precedence prec) {
    (void)prec;
    SrcLoc loc = left->loc;
    Node *index = parse_expression(p);
    expect(p, TOKEN_RBRACKET, "']'");
    Node *n = node_new(p->arena, NODE_INDEX, loc);
    n->as.index.object = left;
    n->as.index.index  = index;
    return n;
}

static Node *parse_field_access(Parser *p, Node *left, Precedence prec) {
    (void)prec;
    expect(p, TOKEN_IDENT, "field name");
    SrcLoc loc = left->loc;
    Node *n = node_new(p->arena, NODE_FIELD_ACCESS, loc);
    n->as.field_access.object = left;
    n->as.field_access.field  = p->previous.text;
    return n;
}

/* -----------------------------------------------------------
 * Prefix operators
 * ----------------------------------------------------------- */

static Node *parse_unary(Parser *p) {
    TokenKind kind = p->previous.kind;
    SrcLoc loc = p->previous.loc;
    /* Bind the operand tightly so `-5 + 8` is `(-5) + 8`, not `-(5 + 8)`. */
    Node *operand = parse_expression_with_prec(p, PREC_UNARY);
    Node *n = node_new(p->arena, NODE_UNARY_OP, loc);
    switch (kind) {
        case TOKEN_MINUS:  n->as.unary.op = UNOP_NEG; break;
        case TOKEN_BANG:   n->as.unary.op = UNOP_NOT; break;
        case TOKEN_TILDE:  n->as.unary.op = UNOP_BIT_NOT; break;
        case TOKEN_AMP:    n->as.unary.op = UNOP_REF; break;
        case TOKEN_STAR:   n->as.unary.op = UNOP_DEREF; break;
        default: break;
    }
    n->as.unary.operand = operand;
    return n;
}

/* -----------------------------------------------------------
 * Block expression
 * ----------------------------------------------------------- */

/* Guarded entry point for every block (see PARSER_MAX_DEPTH). Nested blocks
 * reach here from statement position, which the expression guard never sees. */
static Node *parse_block(Parser *p) {
    if (!parser_enter(p)) return NULL;
    Node *n = parse_block_impl(p);
    parser_leave(p);
    return n;
}

static Node *parse_block_impl(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_BLOCK, loc);
    n->as.block.stmts.data = NULL;
    n->as.block.stmts.len  = 0;
    n->as.block.stmts.cap  = 0;
    n->as.block.last_expr  = NULL;

    skip_newlines(p);
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF) && !p->aborted) {
        Node *stmt = parse_statement(p);
        if (stmt) {
            /* Newlines between the last statement and `}` do not discard its
             * value — only `;` does (research/001 §4.2: `Expression ";"` is a
             * statement, `Expression` is the tail). Compound statements
             * (`match`, `if`, a nested block) never run optional_semi, so the
             * newline was still in front of `}` here and they were never
             * promoted: a lambda/void fn silently returned nil and a typed fn
             * got the misleading "produces no value" error (audit §4.9). */
            skip_newlines(p);
            /* This is the block's tail expression only when it is the last item
             * in the block AND was not terminated by a `;`. A `;` discards the
             * value, which is what makes `{ 7; }` void and `{ 7 }` an i32. */
            if (!p->last_stmt_semi &&
                (check(p, TOKEN_RBRACE) || check(p, TOKEN_EOF))) {
                /* Declarations, returns and jumps close the block without a
                 * value. `while`/`for` join them: a value-less loop must never
                 * become the tail, or `fn main() { while false { print(1) } }`
                 * (closing braces on one line) would demand a value the
                 * emitter cannot produce ("stack imbalance in expression
                 * Block"). Audit §7.1. */
                if (stmt->kind != NODE_FN_DECL && stmt->kind != NODE_STRUCT_DECL &&
                    stmt->kind != NODE_ENUM_DECL && stmt->kind != NODE_CONST_DECL &&
                    stmt->kind != NODE_VAR_DECL && stmt->kind != NODE_RETURN &&
                    stmt->kind != NODE_BREAK && stmt->kind != NODE_CONTINUE &&
                    stmt->kind != NODE_WHILE && stmt->kind != NODE_FOR) {
                    n->as.block.last_expr = stmt;
                    break;
                }
            }
            /* da_push for stmts */
            if (n->as.block.stmts.len >= n->as.block.stmts.cap) {
                size_t new_cap = n->as.block.stmts.cap == 0 ? 16 : n->as.block.stmts.cap * 2;
                Node **new_data = arena_new_array(p->arena, Node *, new_cap);
                if (n->as.block.stmts.data) {
                    memcpy(new_data, n->as.block.stmts.data, sizeof(Node *) * n->as.block.stmts.len);
                }
                n->as.block.stmts.data = new_data;
                n->as.block.stmts.cap  = new_cap;
            }
            n->as.block.stmts.data[n->as.block.stmts.len++] = stmt;
        }
        skip_newlines(p);
    }
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * If expression
 * ----------------------------------------------------------- */

static Node *parse_if(Parser *p) {
    /* Guarded entry (PARSER_MAX_DEPTH): the `else if` chain recurses through
     * parse_if without any block or expression frame between links, so a
     * 30k-long chain used to blow the C stack (audit §2.2). */
    if (!parser_enter(p)) return NULL;
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_IF, loc);
    skip_newlines(p);
    bool saved_nsl = p->no_struct_lit;
    p->no_struct_lit = true;
    n->as.if_expr.cond = parse_expression(p);
    p->no_struct_lit = saved_nsl;
    skip_newlines(p);
    /* A failed expect must not fabricate a brace-less block that then
     * swallows the following declarations as its "body" (audit §2.13):
     * stop at the fault and let parse_declaration synchronize. */
    if (!expect(p, TOKEN_LBRACE, "'{' for if body")) {
        n->as.if_expr.then_block = NULL;
        n->as.if_expr.else_block = NULL;
        parser_leave(p);
        return n;
    }
    n->as.if_expr.then_block = parse_block(p);
    n->as.if_expr.else_block = NULL;
    if (match(p, TOKEN_ELSE)) {
        skip_newlines(p);
        if (check(p, TOKEN_IF)) {
            advance(p);
            /* Create an if node for else-if */
            Node *elif = parse_if(p);
            if (elif != NULL) {
                /* Wrap in a block */
                Node *blk = node_new(p->arena, NODE_BLOCK, elif->loc);
                blk->as.block.stmts.data = arena_new_array(p->arena, Node *, 1);
                blk->as.block.stmts.len = 1;
                blk->as.block.stmts.cap = 1;
                blk->as.block.stmts.data[0] = elif;
                blk->as.block.last_expr = NULL;
                n->as.if_expr.else_block = blk;
            }
            /* elif == NULL: depth breached and the parser is aborted; the
             * else branch stays unset, which the driver never typechecks
             * because the parse already failed. */
        } else if (!expect(p, TOKEN_LBRACE, "'{' for else body")) {
            n->as.if_expr.else_block = NULL;
            parser_leave(p);
            return n;
        } else {
            n->as.if_expr.else_block = parse_block(p);
        }
    }
    parser_leave(p);
    return n;
}

/* -----------------------------------------------------------
 * While expression
 * ----------------------------------------------------------- */

static Node *parse_while(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_WHILE, loc);
    skip_newlines(p);
    bool saved_nsl = p->no_struct_lit;
    p->no_struct_lit = true;
    n->as.while_expr.cond = parse_expression(p);
    p->no_struct_lit = saved_nsl;
    skip_newlines(p);
    if (!expect(p, TOKEN_LBRACE, "'{' for while body")) {
        n->as.while_expr.body = NULL;
        return n;
    }
    n->as.while_expr.body = parse_block(p);
    return n;
}

/* -----------------------------------------------------------
 * For expression
 * ----------------------------------------------------------- */

static Node *parse_for(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_FOR, loc);
    skip_newlines(p);
    expect(p, TOKEN_IDENT, "loop variable name");
    n->as.for_expr.var = p->previous.text;
    skip_newlines(p);
    expect(p, TOKEN_IN, "'in'");
    skip_newlines(p);
    bool saved_nsl = p->no_struct_lit;
    p->no_struct_lit = true;
    n->as.for_expr.iter = parse_expression(p);
    p->no_struct_lit = saved_nsl;
    skip_newlines(p);
    if (!expect(p, TOKEN_LBRACE, "'{' for for body")) {
        n->as.for_expr.body = NULL;
        return n;
    }
    n->as.for_expr.body = parse_block(p);
    return n;
}

/* -----------------------------------------------------------
 * Patterns (match arms)
 * -----------------------------------------------------------
 * Astra-0 supports: wildcard `_`, literals, enum variants `Enum.Variant`
 * and or-patterns `A | B`. Binding patterns are a later tier.
 */

static Node *parse_pattern_primary(Parser *p) {
    SrcLoc loc = p->current.loc;

    switch (p->current.kind) {
    case TOKEN_UNDERSCORE:
        advance(p);
        return node_new(p->arena, NODE_PATTERN_WILDCARD, loc);

    case TOKEN_INT_LIT:
        advance(p);
        return parse_int_lit(p, NULL, PREC_PRIMARY);

    case TOKEN_FLOAT_LIT:
        advance(p);
        return parse_float_lit(p, NULL, PREC_PRIMARY);

    case TOKEN_STRING_LIT:
        advance(p);
        return parse_string_lit(p, NULL, PREC_PRIMARY);

    case TOKEN_TRUE:
    case TOKEN_FALSE:
        advance(p);
        return parse_bool_lit(p, NULL, PREC_PRIMARY);

    case TOKEN_MINUS: {
        advance(p);
        if (p->current.kind != TOKEN_INT_LIT && p->current.kind != TOKEN_FLOAT_LIT) {
            parser_error(p, "expected a numeric literal after '-' in pattern");
            return node_new(p->arena, NODE_PATTERN_WILDCARD, loc);
        }
        return parse_unary(p);
    }

    case TOKEN_OK:
    case TOKEN_ERR:
    case TOKEN_SOME: {
        BuiltinVariantKind bvk;
        switch (p->current.kind) {
            case TOKEN_OK:   bvk = BUILTIN_VARIANT_OK;   break;
            case TOKEN_ERR:  bvk = BUILTIN_VARIANT_ERR;  break;
            default:         bvk = BUILTIN_VARIANT_SOME;  break;
        }
        advance(p);
        Token kw = p->previous;
        Node *n = node_new(p->arena, NODE_PATTERN_BUILTIN_VARIANT, kw.loc);
        n->as.pattern_builtin_variant.kind = bvk;
        n->as.pattern_builtin_variant.payload = NULL;
        if (match(p, TOKEN_LPAREN)) {
            Node *inner = parse_pattern(p);
            expect(p, TOKEN_RPAREN, "')' after pattern");
            n->as.pattern_builtin_variant.payload = inner;
        }
        return n;
    }

    case TOKEN_NONE: {
        advance(p);
        Node *n = node_new(p->arena, NODE_PATTERN_BUILTIN_VARIANT, p->previous.loc);
        n->as.pattern_builtin_variant.kind = BUILTIN_VARIANT_NONE;
        n->as.pattern_builtin_variant.payload = NULL;
        return n;
    }

    case TOKEN_IDENT: {
        advance(p);
        Token id = p->previous;
        if (match(p, TOKEN_DOT)) {
            expect(p, TOKEN_IDENT, "variant name");
            Node *obj = node_new(p->arena, NODE_IDENT, id.loc);
            obj->as.ident.name = id.text;
            Node *var_path = node_new(p->arena, NODE_FIELD_ACCESS, id.loc);
            var_path->as.field_access.object = obj;
            var_path->as.field_access.field  = p->previous.text;

            /* Check for variant payload bindings: Color.Rgb(r, g, b) */
            if (match(p, TOKEN_LPAREN)) {
                Node *n = node_new(p->arena, NODE_PATTERN_VARIANT_BIND, id.loc);
                n->as.pattern_variant_bind.variant = var_path;
                n->as.pattern_variant_bind.bindings.data = NULL;
                n->as.pattern_variant_bind.bindings.len  = 0;
                n->as.pattern_variant_bind.bindings.cap  = 0;
                skip_newlines(p);
                if (!check(p, TOKEN_RPAREN)) {
                    for (;;) {
                        expect(p, TOKEN_IDENT, "binding name");
                        InternedString bname = p->previous.text;
                        if (n->as.pattern_variant_bind.bindings.len >=
                            n->as.pattern_variant_bind.bindings.cap) {
                            size_t new_cap = n->as.pattern_variant_bind.bindings.cap == 0
                                ? 4 : n->as.pattern_variant_bind.bindings.cap * 2;
                            InternedString *nd = arena_new_array(p->arena, InternedString, new_cap);
                            if (n->as.pattern_variant_bind.bindings.data) {
                                memcpy(nd, n->as.pattern_variant_bind.bindings.data,
                                       sizeof(InternedString) * n->as.pattern_variant_bind.bindings.len);
                            }
                            n->as.pattern_variant_bind.bindings.data = nd;
                            n->as.pattern_variant_bind.bindings.cap  = new_cap;
                        }
                        n->as.pattern_variant_bind.bindings.data[
                            n->as.pattern_variant_bind.bindings.len++] = bname;
                        if (!match(p, TOKEN_COMMA)) break;
                        skip_newlines(p);
                    }
                }
                expect(p, TOKEN_RPAREN, "')' after variant bindings");
                return n;
            }
            return var_path;
        }
        /* Bare identifier: binding pattern (captures whole matched value) */
        Node *n = node_new(p->arena, NODE_PATTERN_BIND, id.loc);
        n->as.pattern_bind.name = id.text;
        return n;
    }

    default:
        parser_error(p, "expected a pattern ('_', literal or Enum.Variant)");
        advance(p);
        return node_new(p->arena, NODE_PATTERN_WILDCARD, loc);
    }
}

static Node *parse_pattern(Parser *p) {
    /* Guarded entry (PARSER_MAX_DEPTH): parse_pattern and
     * parse_pattern_primary call each other through builtin-variant payloads
     * (`some(some(...))`), a cycle the expression and block guards never see
     * (audit §2.3). */
    if (!parser_enter(p)) return NULL;
    Node *first = parse_pattern_primary(p);
    if (!check(p, TOKEN_PIPE)) {
        parser_leave(p);
        return first;
    }

    Node *n = node_new(p->arena, NODE_PATTERN_OR, first->loc);
    n->as.pattern_or.alts.data = NULL;
    n->as.pattern_or.alts.len  = 0;
    n->as.pattern_or.alts.cap  = 0;
    node_list_push(p, &n->as.pattern_or.alts.data,
                   &n->as.pattern_or.alts.len,
                   &n->as.pattern_or.alts.cap, first);

    while (match(p, TOKEN_PIPE)) {
        Node *alt = parse_pattern_primary(p);
        node_list_push(p, &n->as.pattern_or.alts.data,
                       &n->as.pattern_or.alts.len,
                       &n->as.pattern_or.alts.cap, alt);
    }
    parser_leave(p);
    return n;
}

static Node *parse_match(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_MATCH, loc);
    n->as.match_expr.arms.data = NULL;
    n->as.match_expr.arms.len  = 0;
    n->as.match_expr.arms.cap  = 0;

    bool saved_nsl = p->no_struct_lit;
    p->no_struct_lit = true;
    n->as.match_expr.target = parse_expression(p);
    p->no_struct_lit = saved_nsl;

    skip_newlines(p);
    expect(p, TOKEN_LBRACE, "'{' for match");
    skip_newlines(p);

    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) {
        Node *pattern = parse_pattern(p);

        Node *guard = NULL;
        if (match(p, TOKEN_IF)) {
            guard = parse_expression(p);
        }
        /* A missing `=>` must not fabricate an arm (audit §2.13): stop at
         * the fault and let parse_declaration synchronize. */
        if (!expect(p, TOKEN_FAT_ARROW, "'=>'"))
            return n;
        skip_newlines(p);

        Node *body;
        if (check(p, TOKEN_LBRACE)) {
            advance(p);
            body = parse_block(p);
        } else {
            body = parse_expression(p);
        }

        MatchArm *arm = arena_new(p->arena, MatchArm);
        arm->pattern = pattern;
        arm->guard   = guard;
        arm->body    = body;
        if (n->as.match_expr.arms.len >= n->as.match_expr.arms.cap) {
            size_t new_cap = n->as.match_expr.arms.cap == 0 ? 8 : n->as.match_expr.arms.cap * 2;
            MatchArm *nd = arena_new_array(p->arena, MatchArm, new_cap);
            if (n->as.match_expr.arms.data) {
                memcpy(nd, n->as.match_expr.arms.data, sizeof(MatchArm) * n->as.match_expr.arms.len);
            }
            n->as.match_expr.arms.data = nd;
            n->as.match_expr.arms.cap  = new_cap;
        }
        n->as.match_expr.arms.data[n->as.match_expr.arms.len++] = *arm;

        skip_newlines(p);
        if (!match(p, TOKEN_COMMA)) break;
        skip_newlines(p);
    }
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * Return statement
 * ----------------------------------------------------------- */

static Node *parse_return(Parser *p) {
    SrcLoc loc = p->previous.loc;
    Node *n = node_new(p->arena, NODE_RETURN, loc);
    n->as.return_expr.value = NULL;
    /* EOF counts as "no value": `return` as the last six bytes of a file
     * (no trailing newline) used to error in the seed while zig accepted
     * it (audit §2.x, sibling of the break guard below). */
    if (!check(p, TOKEN_SEMICOLON) && !check(p, TOKEN_NEWLINE) &&
        !check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) {
        n->as.return_expr.value = parse_expression(p);
    }
    optional_semi(p);
    return n;
}

/* -----------------------------------------------------------
 * Function declaration
 * ----------------------------------------------------------- */

/* `self` is an ordinary identifier everywhere except as the typeless
 * receiver parameter of a trait/impl method (fn.c FunctionParam grammar):
 * it must not become a keyword, or `let self = 5` would stop compiling. */
static bool is_self_name(InternedString s) {
    return s.len == 4 && memcmp(s.str, "self", 4) == 0;
}

/* Push one parameter onto a function, keeping `params` and `param_types`
 * perfectly parallel (a typeless `self` records a NULL type). */
static void fn_add_param(Parser *p, Node *fn, InternedString name, Node *type) {
    FnDecl *f = &fn->as.fn_decl;
    if (f->params.len >= f->params.cap) {
        size_t new_cap = f->params.cap == 0 ? 8 : f->params.cap * 2;
        InternedString *nd = arena_new_array(p->arena, InternedString, new_cap);
        Node **nt = arena_new_array(p->arena, Node *, new_cap);
        if (f->params.data) {
            memcpy(nd, f->params.data, sizeof(InternedString) * f->params.len);
            memcpy(nt, f->param_types.data, sizeof(Node *) * f->params.len);
        }
        f->params.data      = nd;
        f->params.cap       = new_cap;
        f->param_types.data = nt;
        f->param_types.cap  = new_cap;
    }
    f->params.data[f->params.len]      = name;
    f->param_types.data[f->params.len] = type;
    f->params.len++;
    f->param_types.len++;
}

/* Generic parameter list: `<T, U: Show + Debug>` (research/001 §12.1
 * GenericParams/GenericParam/TraitBounds). A declaration without `<` is the
 * overwhelming majority — the helper consumes nothing then. The list is
 * stored as NODE_TYPE_PARAM nodes in the declaration's `generics`; bounds
 * are NODE_TYPE_IDENT nodes. Phase 2.4 step 1 parses it inert (the checker
 * and the emitter skip declarations that carry one). No newlines are
 * skipped inside `<...>`, mirroring the parameter list's strictness. */
static void parse_generic_params(Parser *p, NodeList *out) {
    out->data = NULL;
    out->len  = 0;
    out->cap  = 0;
    if (!check(p, TOKEN_LT)) return;
    p->lexer->gt_depth++;
    advance(p);
    size_t count = 0;
    do {
        /* Matches the typechecker's generic-stack cap: the check side keeps
         * at most 32 bindings, so a longer list would be silently dropped
         * there and its parameters left unresolvable. */
        if (count >= 32) {
            parser_error(p, "too many type parameters (max 32)");
            break;
        }
        expect(p, TOKEN_IDENT, "type parameter name");
        SrcLoc ploc = p->previous.loc;
        Node *tp = node_new(p->arena, NODE_TYPE_PARAM, ploc);
        tp->as.type_param.name = p->previous.text;
        tp->as.type_param.bounds.data = NULL;
        tp->as.type_param.bounds.len  = 0;
        tp->as.type_param.bounds.cap  = 0;
        if (match(p, TOKEN_COLON)) {
            do {
                expect(p, TOKEN_IDENT, "trait name");
                Node *b = node_new(p->arena, NODE_TYPE_IDENT, p->previous.loc);
                b->as.type_ident.name = p->previous.text;
                if (tp->as.type_param.bounds.len >= tp->as.type_param.bounds.cap) {
                    size_t new_cap = tp->as.type_param.bounds.cap == 0 ? 4
                                                      : tp->as.type_param.bounds.cap * 2;
                    Node **nd = arena_new_array(p->arena, Node *, new_cap);
                    if (tp->as.type_param.bounds.data) {
                        memcpy(nd, tp->as.type_param.bounds.data,
                               sizeof(Node *) * tp->as.type_param.bounds.len);
                    }
                    tp->as.type_param.bounds.data = nd;
                    tp->as.type_param.bounds.cap  = new_cap;
                }
                tp->as.type_param.bounds.data[tp->as.type_param.bounds.len++] = b;
            } while (match(p, TOKEN_PLUS));
        }
        if (out->len >= out->cap) {
            size_t new_cap = out->cap == 0 ? 4 : out->cap * 2;
            Node **nd = arena_new_array(p->arena, Node *, new_cap);
            if (out->data) {
                memcpy(nd, out->data, sizeof(Node *) * out->len);
            }
            out->data = nd;
            out->cap  = new_cap;
        }
        out->data[out->len++] = tp;
        count++;
    } while (match(p, TOKEN_COMMA));
    expect(p, TOKEN_GT, "'>'");
}

static Node *parse_fn_decl(Parser *p, bool is_pub) {
    SrcLoc loc = p->previous.loc;
    expect(p, TOKEN_IDENT, "function name");
    Node *n = node_new(p->arena, NODE_FN_DECL, loc);
    n->as.fn_decl.name = p->previous.text;
    n->as.fn_decl.is_pub = is_pub;
    n->as.fn_decl.has_self = false;
    n->as.fn_decl.params.data    = NULL;
    n->as.fn_decl.params.len     = 0;
    n->as.fn_decl.params.cap     = 0;
    n->as.fn_decl.param_types.data = NULL;
    n->as.fn_decl.param_types.len  = 0;
    n->as.fn_decl.param_types.cap  = 0;
    n->as.fn_decl.return_type = NULL;
    parse_generic_params(p, &n->as.fn_decl.generics);

    /* Parameters */
    expect(p, TOKEN_LPAREN, "'('");
    bool self_err = false;
    if (!check(p, TOKEN_RPAREN)) {
        do {
            if (!expect(p, TOKEN_IDENT, "parameter name")) break;
            InternedString pname = p->previous.text;
            /* A typeless `self` receiver: the name stands alone (`,` or `)`
             * follows), so `self: Point` keeps meaning an ordinary parameter
             * literally named `self` (research/001 §12.1 FunctionParam). */
            if (is_self_name(pname) && !check(p, TOKEN_COLON)) {
                if (!p->allow_self) {
                    parser_error(p, "'self' parameter outside a trait or impl");
                    self_err = true;
                } else if (n->as.fn_decl.params.len > 0) {
                    parser_error(p, "'self' must be the first parameter");
                    self_err = true;
                }
                fn_add_param(p, n, pname, NULL);
                if (n->as.fn_decl.params.len == 1) n->as.fn_decl.has_self = true;
            } else {
                expect(p, TOKEN_COLON, "':'");
                Node *ptype = parse_type(p);
                fn_add_param(p, n, pname, ptype);
            }
        } while (match(p, TOKEN_COMMA));
    }
    expect(p, TOKEN_RPAREN, "')'");

    /* A trait/impl item is a method: the receiver is params[0]. One without
     * it would be a static function with no call syntax in the language, so
     * reject it at the source instead of leaving it uncallable. */
    if (p->allow_self) {
        if (n->as.fn_decl.params.len > 0 &&
            is_self_name(n->as.fn_decl.params.data[0])) {
            n->as.fn_decl.has_self = true;
        } else if (!self_err) {
            parser_error(p, "'self' is required as the first parameter of a method");
        }
    }

    /* Return type */
    if (match(p, TOKEN_ARROW)) {
        n->as.fn_decl.return_type = parse_type(p);
    }

    /* Body. Inside a trait a method may stop at its signature
     * (research/001 §12.1 TraitItem); an empty block stands in for the
     * missing body so every later phase sees a well-formed function. */
    skip_newlines(p);
    if (p->allow_sig_only && !check(p, TOKEN_LBRACE)) {
        match(p, TOKEN_SEMICOLON); /* optional terminator: `fn show(self);` */
        n->as.fn_decl.body = node_new(p->arena, NODE_BLOCK, loc);
        n->as.fn_decl.body->as.block.stmts.data = NULL;
        n->as.fn_decl.body->as.block.stmts.len  = 0;
        n->as.fn_decl.body->as.block.stmts.cap  = 0;
        n->as.fn_decl.body->as.block.last_expr  = NULL;
    } else {
        if (!expect(p, TOKEN_LBRACE, "'{' for function body")) {
            n->as.fn_decl.body = NULL;
            return n;
        }
        n->as.fn_decl.body = parse_block(p);
    }
    return n;
}

/* -----------------------------------------------------------
 * Type alias declaration: `type Name = Type`
 * ----------------------------------------------------------- */
static Node *parse_type_alias(Parser *p) {
    SrcLoc loc = p->previous.loc;
    expect(p, TOKEN_IDENT, "type alias name");
    Node *n = node_new(p->arena, NODE_TYPE_ALIAS, loc);
    n->as.type_alias.name = p->previous.text;
    n->as.type_alias.target = NULL;
    n->as.type_alias.resolving = false;
    if (!expect(p, TOKEN_EQ, "'=' in type alias")) return n;
    n->as.type_alias.target = parse_type(p);
    optional_semi(p);
    return n;
}

/* -----------------------------------------------------------
 * Struct declaration
 * ----------------------------------------------------------- */

static Node *parse_struct_decl(Parser *p, bool is_pub) {
    SrcLoc loc = p->previous.loc;
    expect(p, TOKEN_IDENT, "struct name");
    Node *n = node_new(p->arena, NODE_STRUCT_DECL, loc);
    n->as.struct_decl.name = p->previous.text;
    n->as.struct_decl.is_pub = is_pub;
    n->as.struct_decl.field_names.data = NULL;
    n->as.struct_decl.field_names.len  = 0;
    n->as.struct_decl.field_names.cap  = 0;
    n->as.struct_decl.field_types.data = NULL;
    n->as.struct_decl.field_types.len  = 0;
    n->as.struct_decl.field_types.cap  = 0;
    parse_generic_params(p, &n->as.struct_decl.generics);

    expect(p, TOKEN_LBRACE, "'{'");
    skip_newlines(p);
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF) && !p->aborted) {
        /* An iteration that consumes nothing would report the same error
         * forever; the guard at the bottom of the loop bails instead. */
        uint32_t iter_start = p->current.loc.offset;
        if (!expect(p, TOKEN_IDENT, "field name")) {
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting struct body after parse error\n");
            break;
        }
        /* field name */
        if (n->as.struct_decl.field_names.len >= n->as.struct_decl.field_names.cap) {
            size_t new_cap = n->as.struct_decl.field_names.cap == 0 ? 8 : n->as.struct_decl.field_names.cap * 2;
            InternedString *new_data = arena_new_array(p->arena, InternedString, new_cap);
            if (n->as.struct_decl.field_names.data) {
                memcpy(new_data, n->as.struct_decl.field_names.data,
                       sizeof(InternedString) * n->as.struct_decl.field_names.len);
            }
            n->as.struct_decl.field_names.data = new_data;
            n->as.struct_decl.field_names.cap  = new_cap;
        }
        n->as.struct_decl.field_names.data[n->as.struct_decl.field_names.len++] = p->previous.text;

        expect(p, TOKEN_COLON, "':'");
        Node *ftype = parse_type(p);
        if (n->as.struct_decl.field_types.len >= n->as.struct_decl.field_types.cap) {
            size_t new_cap = n->as.struct_decl.field_types.cap == 0 ? 8 : n->as.struct_decl.field_types.cap * 2;
            Node **new_data = arena_new_array(p->arena, Node *, new_cap);
            if (n->as.struct_decl.field_types.data) {
                memcpy(new_data, n->as.struct_decl.field_types.data,
                       sizeof(Node *) * n->as.struct_decl.field_types.len);
            }
            n->as.struct_decl.field_types.data = new_data;
            n->as.struct_decl.field_types.cap  = new_cap;
        }
        n->as.struct_decl.field_types.data[n->as.struct_decl.field_types.len++] = ftype;

        optional_semi(p);
        skip_newlines(p);
        if (p->current.loc.offset == iter_start) {
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting struct body after parse error\n");
            break;
        }
    }
    /* A malformed body is swallowed up to its closing brace (the expect
     * below consumes it) so the stray '}' is not re-reported at module
     * level. */
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) advance(p);
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * Enum declaration
 * ----------------------------------------------------------- */

static Node *parse_enum_decl(Parser *p, bool is_pub) {
    SrcLoc loc = p->previous.loc;
    expect(p, TOKEN_IDENT, "enum name");
    Node *n = node_new(p->arena, NODE_ENUM_DECL, loc);
    n->as.enum_decl.name = p->previous.text;
    n->as.enum_decl.is_pub = is_pub;
    n->as.enum_decl.variants.data = NULL;
    n->as.enum_decl.variants.len  = 0;
    n->as.enum_decl.variants.cap  = 0;
    parse_generic_params(p, &n->as.enum_decl.generics);

    expect(p, TOKEN_LBRACE, "'{'");
    skip_newlines(p);
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF) && !p->aborted) {
        uint32_t iter_start = p->current.loc.offset;
        expect(p, TOKEN_IDENT, "variant name");
        /* Capture the variant name BEFORE the payload parser consumes more
         * tokens: `previous` no longer points at the name afterwards. */
        InternedString vname = p->previous.text;
        if (p->had_error) {
            /* The body loop guard: without progress one bad token would
             * report the same error forever. */
            if (p->current.loc.offset == iter_start) {
                srcloc_print(p->current.loc);
                fprintf(stderr, ": error: aborting enum body after parse error\n");
                break;
            }
        }
        /* Variant payload: `Paso(i32)` / `PasoDoble(x: i32, y: i32)`
         * (research/004 §9.2; owned by constructs/enum_variant.c). */
        Node *payload = NULL;
        if (match(p, TOKEN_LPAREN)) {
            payload = node_new(p->arena, NODE_PAYLOAD, p->previous.loc);
            payload->as.payload.fields.data = NULL;
            payload->as.payload.fields.len  = 0;
            payload->as.payload.fields.cap  = 0;
            skip_newlines(p);
            if (!check(p, TOKEN_RPAREN)) {
                for (;;) {
                    PayloadField pf = {0};
                    if (check(p, TOKEN_IDENT)) {
                        advance(p);
                        InternedString fname = p->previous.text;
                        if (match(p, TOKEN_COLON)) {
                            /* named field: capture the IDENT *before* ':' —
                             * match() moves `previous` onto the colon, which
                             * used to make every named payload field print as
                             * `Field(::)` in --dump-ast. */
                            pf.name = fname;
                            pf.type = parse_type(p);
                        } else {
                            /* unnamed field: the IDENT *was* the type */
                            Node *tn = node_new(p->arena, NODE_TYPE_IDENT, p->previous.loc);
                            tn->as.type_ident.name = fname;
                            pf.type = tn;
                        }
                    } else {
                        pf.type = parse_type(p);
                    }
                    if (payload->as.payload.fields.len >= payload->as.payload.fields.cap) {
                        size_t new_cap = payload->as.payload.fields.cap == 0
                            ? 4 : payload->as.payload.fields.cap * 2;
                        PayloadField *nd = arena_new_array(p->arena, PayloadField, new_cap);
                        if (payload->as.payload.fields.data) {
                            memcpy(nd, payload->as.payload.fields.data,
                                   sizeof(PayloadField) * payload->as.payload.fields.len);
                        }
                        payload->as.payload.fields.data = nd;
                        payload->as.payload.fields.cap  = new_cap;
                    }
                    payload->as.payload.fields.data[payload->as.payload.fields.len++] = pf;
                    if (!match(p, TOKEN_COMMA)) break;
                    skip_newlines(p);
                }
            }
            expect(p, TOKEN_RPAREN, "')' after variant payload");
        }

        /* Keep variants and payloads perfectly parallel: a unit variant is
         * recorded with a NULL payload. */
        if (n->as.enum_decl.variants.len >= n->as.enum_decl.variants.cap) {
            size_t new_cap = n->as.enum_decl.variants.cap == 0 ? 8 : n->as.enum_decl.variants.cap * 2;
            InternedString *new_data = arena_new_array(p->arena, InternedString, new_cap);
            Node **new_pl = arena_new_array(p->arena, Node *, new_cap);
            if (n->as.enum_decl.variants.data) {
                memcpy(new_data, n->as.enum_decl.variants.data,
                       sizeof(InternedString) * n->as.enum_decl.variants.len);
            }
            if (n->as.enum_decl.variant_payloads.data) {
                memcpy(new_pl, n->as.enum_decl.variant_payloads.data,
                       sizeof(Node *) * n->as.enum_decl.variant_payloads.len);
            }
            n->as.enum_decl.variants.data       = new_data;
            n->as.enum_decl.variants.cap        = new_cap;
            n->as.enum_decl.variant_payloads.data = new_pl;
            n->as.enum_decl.variant_payloads.cap  = new_cap;
        } else if (n->as.enum_decl.variant_payloads.data == NULL) {
            n->as.enum_decl.variant_payloads.data =
                arena_new_array(p->arena, Node *, n->as.enum_decl.variants.cap > 0
                    ? n->as.enum_decl.variants.cap : 8);
            n->as.enum_decl.variant_payloads.cap = n->as.enum_decl.variants.cap > 0
                ? n->as.enum_decl.variants.cap : 8;
        }
        n->as.enum_decl.variants.data[n->as.enum_decl.variants.len++] = vname;
        n->as.enum_decl.variant_payloads.data[n->as.enum_decl.variant_payloads.len++] = payload;
        optional_semi(p);
        skip_newlines(p);
        if (p->current.loc.offset == iter_start && !p->had_error) {
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting enum body after parse error\n");
            break;
        }
    }
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) advance(p);
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * Trait declaration (research/001 §12.1 TraitDef)
 * ----------------------------------------------------------- */

static Node *parse_trait_decl(Parser *p, bool is_pub) {
    SrcLoc loc = p->previous.loc;
    expect(p, TOKEN_IDENT, "trait name");
    Node *n = node_new(p->arena, NODE_TRAIT, loc);
    n->as.trait_decl.name = p->previous.text;
    n->as.trait_decl.is_pub = is_pub;
    n->as.trait_decl.items.data = NULL;
    n->as.trait_decl.items.len  = 0;
    n->as.trait_decl.items.cap  = 0;
    parse_generic_params(p, &n->as.trait_decl.generics);

    expect(p, TOKEN_LBRACE, "'{'");
    bool saved_self = p->allow_self;
    bool saved_sig  = p->allow_sig_only;
    p->allow_self    = true;
    p->allow_sig_only = true;
    skip_newlines(p);
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF) && !p->aborted) {
        /* An iteration that consumes nothing would report the same error
         * forever; the guards below bail instead (as struct/enum do). */
        uint32_t iter_start = p->current.loc.offset;
        if (!check(p, TOKEN_FN)) {
            parser_error(p, "only 'fn' items are supported in a trait");
            break;
        }
        advance(p);
        Node *fn = parse_fn_decl(p, false);
        if (n->as.trait_decl.items.len >= n->as.trait_decl.items.cap) {
            size_t new_cap = n->as.trait_decl.items.cap == 0 ? 8 : n->as.trait_decl.items.cap * 2;
            Node **nd = arena_new_array(p->arena, Node *, new_cap);
            if (n->as.trait_decl.items.data) {
                memcpy(nd, n->as.trait_decl.items.data,
                       sizeof(Node *) * n->as.trait_decl.items.len);
            }
            n->as.trait_decl.items.data = nd;
            n->as.trait_decl.items.cap  = new_cap;
        }
        n->as.trait_decl.items.data[n->as.trait_decl.items.len++] = fn;
        skip_newlines(p);
        if (p->current.loc.offset == iter_start && !p->had_error) {
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting trait body after parse error\n");
            break;
        }
    }
    p->allow_self    = saved_self;
    p->allow_sig_only = saved_sig;
    /* A malformed body is swallowed up to its closing brace so the stray '}'
     * is not re-reported at module level (as in struct/enum bodies). */
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) advance(p);
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * Impl block (research/001 §12.1 ImplBlock)
 * ----------------------------------------------------------- */

static Node *parse_impl_block(Parser *p) {
    SrcLoc loc = p->previous.loc; /* the `impl` keyword */
    Node *n = node_new(p->arena, NODE_IMPL, loc);
    n->as.impl_decl.trait_name = (InternedString){0}; /* NULL when inherent */
    n->as.impl_decl.type_name  = (InternedString){0};
    n->as.impl_decl.items.data = NULL;
    n->as.impl_decl.items.len  = 0;
    n->as.impl_decl.items.cap  = 0;
    /* The type parameter list comes before the receiver type in the grammar
     * (`impl<T> Show for Pair<T>`), so it is parsed before the first name. */
    parse_generic_params(p, &n->as.impl_decl.generics);

    expect(p, TOKEN_IDENT, "type name");
    InternedString first = p->previous.text;

    if (match(p, TOKEN_FOR)) {
        n->as.impl_decl.trait_name = first;
        expect(p, TOKEN_IDENT, "type name");
        n->as.impl_decl.type_name = p->previous.text;
    } else {
        n->as.impl_decl.type_name = first;
    }

    expect(p, TOKEN_LBRACE, "'{'");
    bool saved_self = p->allow_self;
    bool saved_sig  = p->allow_sig_only;
    p->allow_self    = true;
    p->allow_sig_only = false; /* an impl method always has a body */
    skip_newlines(p);
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF) && !p->aborted) {
        uint32_t iter_start = p->current.loc.offset;
        if (!check(p, TOKEN_FN)) {
            parser_error(p, "only 'fn' items are supported in an impl block");
            break;
        }
        advance(p);
        Node *fn = parse_fn_decl(p, false);
        if (n->as.impl_decl.items.len >= n->as.impl_decl.items.cap) {
            size_t new_cap = n->as.impl_decl.items.cap == 0 ? 8 : n->as.impl_decl.items.cap * 2;
            Node **nd = arena_new_array(p->arena, Node *, new_cap);
            if (n->as.impl_decl.items.data) {
                memcpy(nd, n->as.impl_decl.items.data,
                       sizeof(Node *) * n->as.impl_decl.items.len);
            }
            n->as.impl_decl.items.data = nd;
            n->as.impl_decl.items.cap  = new_cap;
        }
        n->as.impl_decl.items.data[n->as.impl_decl.items.len++] = fn;
        skip_newlines(p);
        if (p->current.loc.offset == iter_start && !p->had_error) {
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting impl body after parse error\n");
            break;
        }
    }
    p->allow_self    = saved_self;
    p->allow_sig_only = saved_sig;
    while (!check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) advance(p);
    expect(p, TOKEN_RBRACE, "'}'");
    return n;
}

/* -----------------------------------------------------------
 * Let/Var declaration
 * ----------------------------------------------------------- */

static Node *parse_var_decl(Parser *p, bool is_const, bool is_pub) {
    SrcLoc loc = p->previous.loc;
    bool is_mut = false;
    if (!is_const && match(p, TOKEN_MUT)) {
        is_mut = true;
    }
    expect(p, TOKEN_IDENT, "variable name");
    InternedString name = p->previous.text;

    Node *type_annot = NULL;
    if (match(p, TOKEN_COLON)) {
        type_annot = parse_type(p);
    }

    Node *value = NULL;
    if (match(p, TOKEN_EQ)) {
        value = parse_expression(p);
    }

    optional_semi(p);

    if (is_const) {
        Node *n = node_new(p->arena, NODE_CONST_DECL, loc);
        n->as.const_decl.name  = name;
        n->as.const_decl.type  = type_annot;
        n->as.const_decl.value = value;
        n->as.const_decl.is_pub = is_pub;
        return n;
    } else {
        Node *n = node_new(p->arena, NODE_VAR_DECL, loc);
        n->as.var_decl.name   = name;
        n->as.var_decl.type   = type_annot;
        n->as.var_decl.value  = value;
        n->as.var_decl.is_mut = is_mut;
        return n;
    }
}

/* -----------------------------------------------------------
 * Use declaration
 * ----------------------------------------------------------- */

/* Forwards: `parse_use` delegates its path to the shared parser below so the
 * three path consumers (`use`, `import`, `from`) can never drift apart. */
static InternedString parse_module_path(Parser *p);

static Node *parse_use(Parser *p) {
    SrcLoc loc = p->previous.loc;
    /* Path: ImportPath, the shared form of the construct grammar
     * (constructs/use.c, research/001 §12.1). This used to parse the shape on
     * its own and matched TOKEN_COLON_COLON, so `use a::b` was accepted here
     * and nowhere else in the language — `::` is not a path separator anywhere
     * else (variant paths are `Color.Rojo`, field access is `s.field`). The
     * grammar was the spec and the parser had drifted from it; Phase 2.2
     * resolved the drift, and the path is now parsed in exactly one place. */
    (void)parse_module_path(p);
    optional_semi(p);
    /* Parsed and discarded: the driver compiles a single file, so module
     * resolution is deliberately not the seed's job (research/002 §5.2). */
    Node *n = node_new(p->arena, NODE_USE, loc);
    return n;
}

/* -----------------------------------------------------------
 * Import / from declarations (research/001 §12.1)
 * ----------------------------------------------------------- */

/* ImportPath ::= ("@" "/")? Identifier (("." | "/") Identifier)* — the form
 * declared by the construct grammar (constructs/use.c, constructs/import.c,
 * constructs/from.c; ARCHITECTURE §10.4 rules 3-4). Shared by `use`, `import`
 * and `from` so the three cannot drift. The path is returned as written in the
 * source (prefix, separators and spacing included), e.g. "@/geometry/mesh" or
 * "geometry.mesh": both compilers report exactly that text in --dump-ast, so
 * re-joining the segments would lose the `@/` and `/` spellings. The seed then
 * discards it; the Zig compiler resolves it. */
static InternedString parse_module_path(Parser *p) {
    size_t start = p->current.loc.offset;

    if (match(p, TOKEN_AT)) {
        expect(p, TOKEN_SLASH, "/ after @");
    }
    expect(p, TOKEN_IDENT, "module path");
    while (match(p, TOKEN_DOT) || match(p, TOKEN_SLASH)) {
        expect(p, TOKEN_IDENT, "module path segment");
    }

    /* A failed expect() consumed nothing, so `previous` may still sit before
     * `start` (e.g. the statement keyword); clamp instead of computing a
     * slice that points backwards. */
    size_t end = p->previous.loc.offset + p->previous.text.len;
    if (end < start) end = start;
    return string_intern(p->strings, p->lexer->source + start, end - start);
}

/* `import a.b as c` — binds a whole module under an optional alias
 * (research/001 §12.1). */
static Node *parse_import(Parser *p) {
    SrcLoc loc = p->previous.loc; /* the `import` keyword */
    InternedString path = parse_module_path(p);
    skip_newlines(p);

    InternedString alias = {0}; /* NULL when there is no `as` */
    if (match(p, TOKEN_AS)) {
        expect(p, TOKEN_IDENT, "alias");
        alias = p->previous.text;
    }
    optional_semi(p);

    Node *n = node_new(p->arena, NODE_IMPORT, loc);
    n->as.import.path  = path;
    n->as.import.alias = alias;
    return n;
}

/* `from a.b import x, y as z` — brings selected names into scope
 * (research/001 §12.1). */
static Node *parse_from(Parser *p) {
    SrcLoc loc = p->previous.loc; /* the `from` keyword */
    InternedString path = parse_module_path(p);
    skip_newlines(p);

    expect(p, TOKEN_IMPORT, "import");
    skip_newlines(p);

    DYNARRAY(Node *) items;
    items.data = NULL;
    items.len  = 0;
    items.cap  = 0;

    while (!check(p, TOKEN_EOF) && !p->aborted) {
        uint32_t iter_start = p->current.loc.offset;
        expect(p, TOKEN_IDENT, "import item");
        if (p->had_error && p->current.loc.offset == iter_start) {
            /* No progress: without this the loop would report the same bad
             * token forever (same guard as the enum body loop). */
            srcloc_print(p->current.loc);
            fprintf(stderr, ": error: aborting import list after parse error\n");
            break;
        }
        SrcLoc         item_loc   = p->previous.loc;
        InternedString item_name  = p->previous.text;
        InternedString item_alias = {0}; /* NULL when there is no `as` */

        if (match(p, TOKEN_AS)) {
            expect(p, TOKEN_IDENT, "alias");
            item_alias = p->previous.text;
        }

        Node *item = node_new(p->arena, NODE_IMPORT_ITEM, item_loc);
        item->as.import_item.name  = item_name;
        item->as.import_item.alias = item_alias;

        if (items.len >= items.cap) {
            size_t new_cap = items.cap == 0 ? 4 : items.cap * 2;
            Node **nd = arena_new_array(p->arena, Node *, new_cap);
            if (items.data) {
                memcpy(nd, items.data, sizeof(Node *) * items.len);
            }
            items.data = nd;
            items.cap  = new_cap;
        }
        items.data[items.len++] = item;

        skip_newlines(p);
        if (!match(p, TOKEN_COMMA)) break;
        skip_newlines(p);
    }

    /* The production requires at least one item: `from a.b import` alone
     * would otherwise parse as an empty list that silently imports nothing. */
    if (items.len == 0 && !p->had_error) {
        parser_error(p, "expected at least one import item");
    }
    optional_semi(p);

    Node *n = node_new(p->arena, NODE_FROM, loc);
    n->as.from.path = path;
    /* DYNARRAY(T) is an anonymous struct, so the three fields are copied
     * individually: two DYNARRAY(Node *) declarations are distinct types. */
    n->as.from.items.data = items.data;
    n->as.from.items.len  = items.len;
    n->as.from.items.cap  = items.cap;
    return n;
}

/* -----------------------------------------------------------
 * Type parsing
 * ----------------------------------------------------------- */

/* Guarded entry point for types (see PARSER_MAX_DEPTH): with real type
 * arguments, `Vec<Vec<Vec<...>>>` recurses once per nesting level, where the
 * old skip loop was iterative. */
static Node *parse_type(Parser *p) {
    if (!parser_enter(p)) return NULL;
    Node *n = parse_type_impl(p);
    parser_leave(p);
    return n;
}

static Node *parse_type_impl(Parser *p) {
    Node *n = NULL;
    if (check(p, TOKEN_IDENT)) {
        advance(p);
        n = node_new(p->arena, NODE_TYPE_IDENT, p->previous.loc);
        n->as.type_ident.name = p->previous.text;
        n->as.type_ident.generics.data = NULL;
        n->as.type_ident.generics.len  = 0;
        n->as.type_ident.generics.cap  = 0;
        /* Type arguments: `Result<T, E>`, `Box<Vec<i32>>`. The checker still
         * resolves only the base name until step 3b, but the arguments are
         * real nodes now — they reach the AST dump and survive `>>`. */
        if (check(p, TOKEN_LT)) {
            p->lexer->gt_depth++;
            advance(p);
            size_t count = 0;
            do {
                if (count >= 32) {
                    parser_error(p, "too many type arguments (max 32)");
                    break;
                }
                Node *arg = parse_type(p);
                if (arg) {
                    node_list_push(p, &n->as.type_ident.generics.data,
                                   &n->as.type_ident.generics.len,
                                   &n->as.type_ident.generics.cap, arg);
                }
                count++;
            } while (match(p, TOKEN_COMMA));
            expect(p, TOKEN_GT, "'>'");
        }
    } else if (match(p, TOKEN_LBRACKET)) {
        SrcLoc loc = p->previous.loc;
        Node *elem = parse_type(p);
        Node *size = NULL;
        if (match(p, TOKEN_SEMICOLON)) {
            size = parse_expression(p);
        }
        expect(p, TOKEN_RBRACKET, "']'");
        n = node_new(p->arena, NODE_TYPE_ARRAY, loc);
        n->as.type_array.elem_type = elem;
        n->as.type_array.size      = size;
    } else if (match(p, TOKEN_FN)) {
        SrcLoc loc = p->previous.loc;
        Node *n_fn = node_new(p->arena, NODE_TYPE_FN, loc);
        n_fn->as.type_fn.param_types.data = NULL;
        n_fn->as.type_fn.param_types.len  = 0;
        n_fn->as.type_fn.param_types.cap  = 0;
        n_fn->as.type_fn.return_type = NULL;
        expect(p, TOKEN_LPAREN, "'('");
        if (!check(p, TOKEN_RPAREN)) {
            do {
                Node *pt = parse_type(p);
                if (n_fn->as.type_fn.param_types.len >= n_fn->as.type_fn.param_types.cap) {
                    size_t new_cap = n_fn->as.type_fn.param_types.cap == 0 ? 8 : n_fn->as.type_fn.param_types.cap * 2;
                    Node **new_data = arena_new_array(p->arena, Node *, new_cap);
                    if (n_fn->as.type_fn.param_types.data) {
                        memcpy(new_data, n_fn->as.type_fn.param_types.data,
                               sizeof(Node *) * n_fn->as.type_fn.param_types.len);
                    }
                    n_fn->as.type_fn.param_types.data = new_data;
                    n_fn->as.type_fn.param_types.cap  = new_cap;
                }
                n_fn->as.type_fn.param_types.data[n_fn->as.type_fn.param_types.len++] = pt;
            } while (match(p, TOKEN_COMMA));
        }
        expect(p, TOKEN_RPAREN, "')'");
        if (match(p, TOKEN_ARROW)) {
            n_fn->as.type_fn.return_type = parse_type(p);
        }
        return n_fn;  /* function types are NOT optionalizable */
    } else {
        parser_error(p, "expected type");
        /* Return a void type as fallback */
        n = node_new(p->arena, NODE_TYPE_IDENT, p->current.loc);
        n->as.type_ident.name = string_intern_cstr(p->strings, "void");
        return n;
    }

    /* Postfix `?` for optional types: OptionalType ::= PrimaryType "?" */
    if (match(p, TOKEN_QUESTION)) {
        Node *opt = node_new(p->arena, NODE_TYPE_OPTIONAL, p->previous.loc);
        opt->as.type_optional.inner = n;
        n = opt;
    }

    return n;
}

/* -----------------------------------------------------------
 * Statements
 * ----------------------------------------------------------- */

static Node *parse_statement(Parser *p) {
    skip_newlines(p);

    p->last_stmt_semi = false;

    if (check(p, TOKEN_EOF) || p->aborted) return NULL;

    /* `pub` marks a declaration as exported (ARCHITECTURE §10.2). Recorded on
     * the AST node; per-module visibility kicks in with the module system.
     * research/001 §12.1 allows repeated qualifiers (`pub*`); only the
     * exportable kinds take it (`impl` never is — it attaches to a type). */
    bool is_pub = false;
    if (check(p, TOKEN_PUB)) {
        while (match(p, TOKEN_PUB)) is_pub = true;
        if (!check(p, TOKEN_FN) && !check(p, TOKEN_STRUCT) &&
            !check(p, TOKEN_ENUM) && !check(p, TOKEN_TRAIT) &&
            !check(p, TOKEN_CONST)) {
            parser_error(p, "'pub' can only precede fn, struct, enum, trait or const");
            return NULL;
        }
    }

    /* Declaration keywords */
    if (check(p, TOKEN_FN))     { advance(p); return parse_fn_decl(p, is_pub); }
    if (check(p, TOKEN_STRUCT)) { advance(p); return parse_struct_decl(p, is_pub); }
    if (check(p, TOKEN_ENUM))   { advance(p); return parse_enum_decl(p, is_pub); }
    if (check(p, TOKEN_TRAIT))  { advance(p); return parse_trait_decl(p, is_pub); }
    if (check(p, TOKEN_TYPE))   { advance(p); return parse_type_alias(p); }
    if (check(p, TOKEN_IMPL))   { advance(p); return parse_impl_block(p); }
    if (check(p, TOKEN_CONST))  { advance(p); return parse_var_decl(p, true, is_pub); }
    if (check(p, TOKEN_USE))    { advance(p); return parse_use(p); }
    if (check(p, TOKEN_IMPORT)) { advance(p); return parse_import(p); }
    if (check(p, TOKEN_FROM))   { advance(p); return parse_from(p); }

    /* Let/Var declaration (uses 'let' keyword) */
    if (check(p, TOKEN_LET)) {
        advance(p);
        return parse_var_decl(p, false, false);
    }

    /* Statements */
    if (check(p, TOKEN_IF))    { advance(p); return parse_if(p); }
    if (check(p, TOKEN_WHILE)) { advance(p); return parse_while(p); }
    if (check(p, TOKEN_FOR))   { advance(p); return parse_for(p); }
    if (check(p, TOKEN_RETURN)) { advance(p); return parse_return(p); }
    if (check(p, TOKEN_MATCH))  { advance(p); return parse_match(p); }

    if (check(p, TOKEN_BREAK)) {
        advance(p);
        /* The node's position is the keyword itself: capturing
         * p->previous.loc after optional_semi would point at the trailing
         * newline/semicolon instead (parser.zig has always captured it
         * here — audit §1.2). */
        SrcLoc break_loc = p->previous.loc;
        /* A bare `break` ends at a statement boundary; anything else right
         * after it can only be a break-with-value, which Astra-0 does not
         * support (no `loop` construct to receive it — see constructs/break.c).
         * Newlines are tokens, so the next statement on its own line is not
         * mistaken for a value. */
        if (!check(p, TOKEN_SEMICOLON) && !check(p, TOKEN_NEWLINE) &&
            !check(p, TOKEN_RBRACE) && !check(p, TOKEN_EOF)) {
            parser_error(p, "break with a value is not supported in Astra-0");
        }
        optional_semi(p);
        return node_new(p->arena, NODE_BREAK, break_loc);
    }
    if (check(p, TOKEN_CONTINUE)) {
        advance(p);
        /* Keyword position, same as `break` above (audit §1.2). */
        SrcLoc cont_loc = p->previous.loc;
        optional_semi(p);
        return node_new(p->arena, NODE_CONTINUE, cont_loc);
    }

    /* Block */
    if (check(p, TOKEN_LBRACE)) {
        advance(p);
        return parse_block(p);
    }

    /* Expression statement */
    Node *expr = parse_expression(p);
    optional_semi(p);
    return expr;
}

/* -----------------------------------------------------------
 * Pratt parser — main expression entry
 * ----------------------------------------------------------- */

/* Guarded entry point for expressions (see PARSER_MAX_DEPTH): parentheses,
 * call chains, array literals, `if`/`match` nesting and unary chains all
 * recurse through here. */
static Node *parse_expression_with_prec(Parser *p, Precedence min_prec) {
    if (!parser_enter(p)) return NULL;
    Node *node = parse_expression_impl(p, min_prec);
    parser_leave(p);
    return node;
}

static Node *parse_expression_impl(Parser *p, Precedence min_prec) {
    /* nud: prefix tokens */
    Node *left = NULL;
    switch (p->current.kind) {
        case TOKEN_INT_LIT:
            advance(p);
            left = parse_int_lit(p, NULL, PREC_PRIMARY);
            break;
        case TOKEN_FLOAT_LIT:
            advance(p);
            left = parse_float_lit(p, NULL, PREC_PRIMARY);
            break;
        case TOKEN_STRING_LIT:
            advance(p);
            left = parse_string_lit(p, NULL, PREC_PRIMARY);
            break;
        case TOKEN_TRUE: case TOKEN_FALSE:
            advance(p);
            left = parse_bool_lit(p, NULL, PREC_PRIMARY);
            break;
    case TOKEN_IDENT: {
            advance(p);
            Token id = p->previous;
            if (!p->no_struct_lit && check(p, TOKEN_LBRACE)) {
                left = parse_struct_literal(p, id.text, id.loc);
            } else {
                left = parse_ident(p, NULL, PREC_PRIMARY);
            }
        } break;
        case TOKEN_LPAREN:
            advance(p);
            left = parse_paren(p, NULL, PREC_PRIMARY);
            break;
        case TOKEN_LBRACE:
            advance(p);
            left = parse_block(p);
            break;
        case TOKEN_LBRACKET:
            advance(p);
            left = parse_array_literal(p);
            break;
        case TOKEN_IF:
            advance(p);
            left = parse_if(p);
            break;
        case TOKEN_MATCH:
            advance(p);
            left = parse_match(p);
            break;
        case TOKEN_MINUS: case TOKEN_BANG: case TOKEN_TILDE:
        case TOKEN_AMP: case TOKEN_STAR:
            advance(p);
            left = parse_unary(p);
            break;
        case TOKEN_SOME: {
            advance(p);
            SrcLoc loc = p->previous.loc;
            expect(p, TOKEN_LPAREN, "'(' after some");
            Node *value = parse_expression(p);
            expect(p, TOKEN_RPAREN, "')'");
            Node *n = node_new(p->arena, NODE_SOME_EXPR, loc);
            n->as.some_expr.value = value;
            left = n;
        } break;
        case TOKEN_NONE:
            advance(p);
            left = node_new(p->arena, NODE_NONE_EXPR, p->previous.loc);
            break;
        case TOKEN_OK: {
            advance(p);
            SrcLoc loc = p->previous.loc;
            expect(p, TOKEN_LPAREN, "'(' after ok");
            Node *value = parse_expression(p);
            expect(p, TOKEN_RPAREN, "')'");
            Node *n = node_new(p->arena, NODE_OK_EXPR, loc);
            n->as.ok_expr.value = value;
            left = n;
        } break;
        case TOKEN_ERR: {
            advance(p);
            SrcLoc loc = p->previous.loc;
            expect(p, TOKEN_LPAREN, "'(' after err");
            Node *value = parse_expression(p);
            expect(p, TOKEN_RPAREN, "')'");
            Node *n = node_new(p->arena, NODE_ERR_EXPR, loc);
            n->as.err_expr.value = value;
            left = n;
        } break;
        case TOKEN_PIPE: {
            /* Lambda expression: |params| body */
            advance(p);
            SrcLoc loc = p->previous.loc;
            Node *n = node_new(p->arena, NODE_LAMBDA, loc);
            n->as.lambda.params.data    = NULL;
            n->as.lambda.params.len     = 0;
            n->as.lambda.params.cap     = 0;
            n->as.lambda.param_types.data = NULL;
            n->as.lambda.param_types.len  = 0;
            n->as.lambda.param_types.cap  = 0;
            n->as.lambda.return_type = NULL;
            n->as.lambda.body = NULL;

            /* Parse parameters: |x, y: i32, z| */
            if (!check(p, TOKEN_PIPE)) {
                do {
                    expect(p, TOKEN_IDENT, "parameter name");
                    if (n->as.lambda.params.len >= n->as.lambda.params.cap) {
                        size_t new_cap = n->as.lambda.params.cap == 0 ? 8 : n->as.lambda.params.cap * 2;
                        InternedString *new_data = arena_new_array(p->arena, InternedString, new_cap);
                        if (n->as.lambda.params.data) {
                            memcpy(new_data, n->as.lambda.params.data, sizeof(InternedString) * n->as.lambda.params.len);
                        }
                        n->as.lambda.params.data = new_data;
                        n->as.lambda.params.cap  = new_cap;
                    }
                    n->as.lambda.params.data[n->as.lambda.params.len++] = p->previous.text;

                    /* Optional type annotation */
                    Node *ptype = NULL;
                    if (match(p, TOKEN_COLON)) {
                        ptype = parse_type(p);
                    }
                    if (n->as.lambda.param_types.len >= n->as.lambda.param_types.cap) {
                        size_t new_cap = n->as.lambda.param_types.cap == 0 ? 8 : n->as.lambda.param_types.cap * 2;
                        Node **new_data = arena_new_array(p->arena, Node *, new_cap);
                        if (n->as.lambda.param_types.data) {
                            memcpy(new_data, n->as.lambda.param_types.data, sizeof(Node *) * n->as.lambda.param_types.len);
                        }
                        n->as.lambda.param_types.data = new_data;
                        n->as.lambda.param_types.cap  = new_cap;
                    }
                    n->as.lambda.param_types.data[n->as.lambda.param_types.len++] = ptype;
                } while (match(p, TOKEN_COMMA));
            }
            expect(p, TOKEN_PIPE, "'|' after lambda parameters");

            /* Optional return type: -> Type */
            if (match(p, TOKEN_ARROW)) {
                n->as.lambda.return_type = parse_type(p);
            }

            /* Parse body: must be a block */
            skip_newlines(p);
            if (!expect(p, TOKEN_LBRACE, "'{' for lambda body")) {
                n->as.lambda.body = NULL;
                left = n;
                return left;
            }
            n->as.lambda.body = parse_block(p);
            left = n;
        } break;
        default:
            parser_error(p, "unexpected token in expression");
            advance(p);
            /* Return a dummy ident node */
            left = node_new(p->arena, NODE_IDENT, p->previous.loc);
            left->as.ident.name = string_intern_cstr(p->strings, "<?>");
            return left;
    }

    /* A failed (or depth-limited) parse returns NULL, and NULL must never
     * reach a postfix handler: parse_call reads left->loc, which crashed the
     * compiler with a null dereference on a 20k-deep parenthesised input. */
    if (!left || p->aborted) return NULL;

    /* led: infix/postfix operators — consume while precedence >= min_prec.
     * Each iteration wraps `left` one level deeper; a flat chain is
     * iterative for the parser but recursive for the typechecker
     * (typecheck_binary) and the emitter (emit_expr), which overflowed
     * their C stacks at ~300 terms in the debug build (audit §4.6). Cap
     * the chain the way PARSER_MAX_DEPTH caps nesting. */
    size_t chain_len = 0;
    for (;;) {
        if (p->aborted) return NULL;
        Precedence prec = token_to_prec(p->current.kind);
        if (prec == PREC_NONE) break;
        if ((int)prec < (int)min_prec) break;
        if (++chain_len > PARSER_MAX_DEPTH) {
            parser_error(p, "expression chain too deep (max 256)");
            return NULL;
        }

        TokenKind kind = p->current.kind;
        advance(p);

        switch (kind) {
            case TOKEN_EQ:
                left = parse_assignment(p, left, prec);
                break;
            case TOKEN_LPAREN:
                /* `Paso(x)` parses as a call; the checker decides whether the
                 * callee is a function or a data-carrying enum variant. */
                left = parse_call(p, left, prec);
                break;
            case TOKEN_LBRACKET:
                left = parse_index(p, left, prec);
                break;
            case TOKEN_DOT:
                left = parse_field_access(p, left, prec);
                break;
            case TOKEN_DOTDOT:
            case TOKEN_DOTDOT_EQ:
                left = parse_range(p, left, kind);
                break;
            case TOKEN_QUESTION: {
                Node *n = node_new(p->arena, NODE_TRY_EXPR, p->previous.loc);
                n->as.try_expr.inner = left;
                left = n;
            } break;
            default:
                left = parse_binary(p, left, prec);
                break;
        }
    }

    return left;
}

static Node *parse_expression(Parser *p) {
    return parse_expression_with_prec(p, PREC_NONE);
}

/* -----------------------------------------------------------
 * Module (top-level)
 * ----------------------------------------------------------- */

static Node *parse_declaration(Parser *p) {
    skip_newlines(p);
    if (check(p, TOKEN_EOF)) return NULL;
    /* had_error is sticky for the whole file, so `!err_before` made the
     * synchronize+drop recovery run at most ONCE per file: every later
     * broken declaration returned its partial node into the module item
     * list (audit §2.11). Count the errors this statement produced and
     * always synchronize on a new one — mirror of zig's per-declaration
     * catch. */
    size_t errs_before = p->error_count;
    Node *decl = parse_statement(p);
    if (p->error_count != errs_before) {
        synchronize(p);
        return NULL;
    }
    return decl;
}

/* -----------------------------------------------------------
 * Public API
 * ----------------------------------------------------------- */

Parser *parser_create(Lexer *lexer, Arena *arena, StringTable *strings) {
    Parser *p = arena_new(arena, Parser);
    p->lexer   = lexer;
    p->arena   = arena;
    p->strings = strings;
    p->had_error = false;
    p->error_count = 0;
    p->no_struct_lit = false;
    p->allow_self = false;
    p->allow_sig_only = false;
    /* Load first token */
    advance(p);
    return p;
}

Node *parser_parse_module(Parser *p) {
    SrcLoc loc = p->current.loc;
    Node *mod = node_new(p->arena, NODE_MODULE, loc);
    mod->as.module.items.data = NULL;
    mod->as.module.items.len  = 0;
    mod->as.module.items.cap  = 0;

    while (!check(p, TOKEN_EOF) && !p->aborted) {
        Node *decl = parse_declaration(p);
        if (decl) {
            if (mod->as.module.items.len >= mod->as.module.items.cap) {
                size_t new_cap = mod->as.module.items.cap == 0 ? 16 : mod->as.module.items.cap * 2;
                Node **new_data = arena_new_array(p->arena, Node *, new_cap);
                if (mod->as.module.items.data) {
                    memcpy(new_data, mod->as.module.items.data, sizeof(Node *) * mod->as.module.items.len);
                }
                mod->as.module.items.data = new_data;
                mod->as.module.items.cap  = new_cap;
            }
            mod->as.module.items.data[mod->as.module.items.len++] = decl;
        }
        skip_newlines(p);
    }

    return mod;
}

bool parser_had_error(Parser *p) {
    return p ? p->had_error : true;
}

void parser_destroy(Parser *p) {
    (void)p; /* arena handles cleanup */
}

/* -----------------------------------------------------------
 * Exposed for the construct registry self-check, so that the
 * operator table in src/constructs/operator_table.c and this
 * parser cannot drift apart (see ConstructSpec up in
 * src/constructs/construct.h).
 * ----------------------------------------------------------- */

uint8_t parser_precedence_of(TokenKind kind) {
    return (uint8_t)token_to_prec(kind);
}

BinaryOp parser_binary_op_of(TokenKind kind) {
    return token_to_binary_op(kind);
}
