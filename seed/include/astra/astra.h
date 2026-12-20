#ifndef ASTRA_H
#define ASTRA_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* ============================================================
 * Astra Seed Compiler — Public API
 * ============================================================
 * This header defines the interfaces between all compiler phases.
 * Each component (lexer, parser, typechecker, codegen, vm)
 * implements these interfaces.
 * ============================================================ */

/* -----------------------------------------------------------
 * §1: Source Location
 * ----------------------------------------------------------- */

typedef struct {
    const char *filename;
    uint32_t line;
    uint32_t column;
    uint32_t offset;
} SrcLoc;

SrcLoc srcloc_make(const char *filename, uint32_t line, uint32_t column, uint32_t offset);
void   srcloc_print(SrcLoc loc);

/* -----------------------------------------------------------
 * §2: Memory Arena
 * -----------------------------------------------------------
 * Arena allocator for compiler data structures.
 * All allocations are freed at once when arena_destroy() is called.
 * This is the recommended pattern for compiler internals.
 * ----------------------------------------------------------- */

typedef struct Arena Arena;

Arena  *arena_create(size_t initial_size);
void   *arena_alloc(Arena *a, size_t size, size_t align);
void   *arena_alloc_zero(Arena *a, size_t size, size_t align);
char   *arena_strdup(Arena *a, const char *s, size_t len);
void    arena_destroy(Arena *a);
/* Fatal clean OOM (A8): prints `error: out of memory` and exits 1. */
void    astra_oom_fatal(void);

#define arena_new(a, T) ((T *)arena_alloc_zero((a), sizeof(T), _Alignof(T)))
#define arena_new_array(a, T, n) ((T *)arena_alloc_zero((a), sizeof(T) * (n), _Alignof(T)))

/* -----------------------------------------------------------
 * §3: String Interning
 * -----------------------------------------------------------
 * All strings are interned for fast equality comparison.
 * Two interned strings can be compared with == (pointer comparison).
 * ----------------------------------------------------------- */

typedef struct {
    const char *str;
    size_t      len;
    uint32_t    hash;
} InternedString;

typedef struct StringTable StringTable;

StringTable  *string_table_create(Arena *a);
InternedString string_intern(StringTable *st, const char *str, size_t len);
InternedString string_intern_cstr(StringTable *st, const char *str);
bool           string_eq(InternedString a, InternedString b);

/* -----------------------------------------------------------
 * §4: Dynamic Arrays
 * ----------------------------------------------------------- */

#define DYNARRAY(T) \
    struct {        \
        T *data;    \
        size_t len; \
        size_t cap; \
    }

#define da_init(T) ((DYNARRAY(T)){0})

void da_grow_impl(void **data, size_t *len, size_t *cap, size_t elem_size, size_t new_cap);

#define da_push(T, arr, val, arena) do {                  \
    if ((arr).len >= (arr).cap) {                         \
        size_t new_cap = (arr).cap == 0 ? 16 : (arr).cap * 2; \
        da_grow_impl((void **)&(arr).data, &(arr).len,    \
                     &(arr).cap, sizeof(T), new_cap);     \
        if (arena) {                                      \
            (arr).data = arena_alloc(arena,               \
                sizeof(T) * new_cap, _Alignof(T));       \
            memset((arr).data, 0, sizeof(T) * new_cap);  \
        }                                                 \
    }                                                     \
    (arr).data[(arr).len++] = (val);                      \
} while(0)

/* -----------------------------------------------------------
 * §5: Lexer (Token Types)
 * ----------------------------------------------------------- */

typedef enum {
    /* Literals */
    TOKEN_INT_LIT,
    TOKEN_FLOAT_LIT,
    TOKEN_STRING_LIT,
    TOKEN_IDENT,

    /* Keywords */
    TOKEN_FN,
    TOKEN_LET,
    TOKEN_VAR,
    TOKEN_IF,
    TOKEN_ELSE,
    TOKEN_WHILE,
    TOKEN_FOR,
    TOKEN_MATCH,
    TOKEN_RETURN,
    TOKEN_BREAK,
    TOKEN_CONTINUE,
    TOKEN_STRUCT,
    TOKEN_ENUM,
    TOKEN_TRAIT,
    TOKEN_TYPE,
    TOKEN_IMPL,
    TOKEN_USE,
    TOKEN_MOD,
    TOKEN_PUB,
    TOKEN_MUT,
    TOKEN_TRUE,
    TOKEN_FALSE,
    TOKEN_OK,
    TOKEN_ERR,
    TOKEN_AND,
    TOKEN_OR,
    TOKEN_NOT,
    TOKEN_COMPTIME,
    TOKEN_CONST,
    TOKEN_IN,
    TOKEN_AS,
    TOKEN_SOME,    // some
    TOKEN_NONE,    // none
    TOKEN_OPTION,  // option
    TOKEN_IMPORT,
    TOKEN_FROM,
    TOKEN_RESULT,  // result

    /* Operators */
    TOKEN_PLUS,        /* + */
    TOKEN_MINUS,       /* - */
    TOKEN_STAR,        /* * */
    TOKEN_SLASH,       /* / */
    TOKEN_PERCENT,     /* % */
    TOKEN_EQ,          /* = */
    TOKEN_EQ_EQ,       /* == */
    TOKEN_NEQ,         /* != */
    TOKEN_LT,          /* < */
    TOKEN_GT,          /* > */
    TOKEN_LE,          /* <= */
    TOKEN_GE,          /* >= */
    TOKEN_AND_AND,     /* && */
    TOKEN_OR_OR,       /* || */
    TOKEN_BANG,        /* ! (operator) */
    TOKEN_AMP,         /* & */
    TOKEN_PIPE,        /* | */
    TOKEN_CARET,       /* ^ */
    TOKEN_TILDE,       /* ~ */
    TOKEN_SHL,         /* << */
    TOKEN_SHR,         /* >> */
    TOKEN_ARROW,       /* -> */
    TOKEN_FAT_ARROW,   /* => */
    TOKEN_DOT,         /* . */
    TOKEN_COMMA,       /* , */
    TOKEN_SEMICOLON,   /* ; */
    TOKEN_COLON,       /* : */
    TOKEN_COLON_COLON, /* :: */
    TOKEN_LPAREN,      /* ( */
    TOKEN_RPAREN,      /* ) */
    TOKEN_LBRACKET,    /* [ */
    TOKEN_RBRACKET,    /* ] */
    TOKEN_DOTDOT,      /* ..  (exclusive range) */
    TOKEN_DOTDOT_EQ,   /* ..= (inclusive range) */
    TOKEN_LBRACE,      /* { */
    TOKEN_RBRACE,      /* } */
    TOKEN_QUESTION,    /* ? */
    TOKEN_COALESCE,    /* ?? (nil/error coalescing) */
    TOKEN_AT,          /* @ (module root prefix: "@/") */
    TOKEN_UNDERSCORE,  /* _ */

    /* Special */
    TOKEN_NEWLINE,
    TOKEN_EOF,
    TOKEN_ERROR,
} TokenKind;

typedef struct {
    TokenKind      kind;
    InternedString text;
    SrcLoc         loc;
    union {
        int64_t   int_val;
        double    float_val;
        /* string_val is stored in text */
    } literal;
} Token;

/* -----------------------------------------------------------
 * §6: Lexer API
 * ----------------------------------------------------------- */

typedef struct Lexer Lexer;

Lexer  *lexer_create(const char *filename, const char *source, size_t source_len,
                     StringTable *strings, Arena *arena);
Token   lexer_next(Lexer *l);
Token   lexer_peek(Lexer *l);
void    lexer_destroy(Lexer *l);

/* Token a keyword lexes to, or TOKEN_IDENT when `text` is not a keyword.
 * Used by the construct registry self-check (src/constructs/construct.c). */
TokenKind lexer_keyword_token(const char *text, size_t len);

/* -----------------------------------------------------------
 * §7: AST Node Types
 * ----------------------------------------------------------- */

typedef enum {
    /* Expressions */
    NODE_INT_LIT,
    NODE_FLOAT_LIT,
    NODE_STRING_LIT,
    NODE_BOOL_LIT,
    NODE_IDENT,
    NODE_BINARY_OP,
    NODE_UNARY_OP,
    NODE_CALL,
    NODE_INDEX,
    NODE_ARRAY_LIT,
    NODE_RANGE,
    NODE_STRUCT_LIT,
    NODE_FIELD_ACCESS,
    NODE_SOME_EXPR,   /* some(value) — Option constructor */
    NODE_NONE_EXPR,   /* none — None literal */
    NODE_OK_EXPR,     /* ok(value) — Result::Ok constructor */
    NODE_ERR_EXPR,    /* err(value) — Result::Err constructor */
    NODE_TRY_EXPR,    /* expr? — try-propagation operator */

    /* Enum variant payload declaration (only inside NODE_ENUM_DECL) */
    NODE_PAYLOAD,

    /* Patterns (only valid inside a match arm) */
    NODE_PATTERN_WILDCARD,
    NODE_PATTERN_BIND,   /* binding pattern: captures matched value */
    NODE_PATTERN_VARIANT_BIND, /* Enum.Variant(bind1, bind2, ...) */
    NODE_PATTERN_BUILTIN_VARIANT, /* ok(v), err(e), some(x), none */
    NODE_PATTERN_OR,
    NODE_OPTIONAL_CHAIN,
    NODE_BLOCK,
    NODE_IF,
    NODE_WHILE,
    NODE_FOR,
    NODE_MATCH,
    NODE_RETURN,
    NODE_BREAK,
    NODE_CONTINUE,
    NODE_ASSIGN,
    NODE_COMPOUND_ASSIGN,

    /* Declarations */
    NODE_FN_DECL,
    NODE_LAMBDA,       /* |params| body */
    NODE_STRUCT_DECL,
    NODE_ENUM_DECL,
    NODE_CONST_DECL,
    NODE_VAR_DECL,

    /* Types */
    NODE_TYPE_IDENT,
    NODE_TYPE_OPTIONAL,
    NODE_TYPE_ARRAY,
    NODE_TYPE_FN,

    /* Top-level */
    NODE_MODULE,
    NODE_USE,
    NODE_IMPORT,
    NODE_FROM,
    NODE_TRAIT,
    NODE_TYPE_ALIAS,
    NODE_IMPL,

    /* Import item (sub-production of ImportStmt) */
    NODE_IMPORT_ITEM,

    /* Generic parameter (`<T: Show>`, research/001 §12.1 GenericParam) —
     * one node per parameter, carried as `generics` on the declaration */
    NODE_TYPE_PARAM,
} NodeKind;

/* Forward declaration */
typedef struct Node Node;

/* A growable array of AST node pointers. Named — not a DYNARRAY expansion —
 * so a declaration's `generics` field and the helpers taking it by pointer
 * agree on one struct type across translation units (each DYNARRAY(T)
 * expansion is a distinct anonymous struct; passing one across TUs warned
 * under -Wincompatible-pointer-types). */
typedef struct { Node **data; size_t len; size_t cap; } NodeList;

/* -----------------------------------------------------------
 * §8: AST Nodes
 * ----------------------------------------------------------- */

/* Expression nodes */
typedef struct {
    int64_t value;
} IntLitExpr;

typedef struct {
    double value;
} FloatLitExpr;

typedef struct {
    InternedString value;
} StringLitExpr;

typedef struct {
    bool value;
} BoolLitExpr;

typedef struct {
    InternedString name;
} IdentExpr;

typedef enum {
    OP_ADD, OP_SUB, OP_MUL, OP_DIV, OP_MOD,
    OP_EQ, OP_NEQ, OP_LT, OP_GT, OP_LE, OP_GE,
    OP_AND, OP_OR,
    OP_BIT_AND, OP_BIT_OR, OP_BIT_XOR,
    OP_SHL, OP_SHR,
} BinaryOp;

typedef struct {
    BinaryOp op;
    Node    *left;
    Node    *right;
} BinaryExpr;

typedef enum {
    UNOP_NEG, UNOP_NOT, UNOP_BIT_NOT, UNOP_REF, UNOP_DEREF,
} UnaryOp;

typedef struct {
    UnaryOp op;
    Node   *operand;
} UnaryExpr;typedef struct {
    Node *callee;
    DYNARRAY(Node *) args;
} CallExpr;

/* Construction of a data-carrying enum variant: `Paso(x)` / `PasoDoble(x: 1, y: 2)`.
 * Construction syntax is CallExpr with an Ident callee when the name resolves
 * to a variant; the checker resolves it and the emitter lowers it. */

typedef struct {
    Node   *object;
    Node   *index;
} IndexExpr;

typedef struct {
    DYNARRAY(Node *) elems;
} ArrayLitExpr;

typedef struct {
    Node *start;     /* may be NULL for open-start ranges (future) */
    Node *end;       /* may be NULL for open-end ranges (future) */
    bool  inclusive; /* true for `..=`, false for `..` */
} RangeExpr;

typedef struct {
    InternedString       name; /* struct name */
    DYNARRAY(InternedString) field_names;
    DYNARRAY(Node *)     field_values;
} StructLitExpr;
/* Or-pattern: `A | B | C`. Each alternative is itself a pattern node. */
typedef struct {
    DYNARRAY(Node *) alts;
} PatternOrExpr;

typedef struct {
    InternedString name;  /* variable name to bind */
} PatternBindExpr;

typedef struct {
    Node   *variant; /* NODE_FIELD_ACCESS for Enum.Variant */
    DYNARRAY(InternedString) bindings; /* binding names for each payload field */
} PatternVariantBindExpr;

typedef enum {
    BUILTIN_VARIANT_OK,
    BUILTIN_VARIANT_ERR,
    BUILTIN_VARIANT_SOME,
    BUILTIN_VARIANT_NONE,
} BuiltinVariantKind;

typedef struct {
    BuiltinVariantKind kind;
    Node *payload; /* inner pattern (NODE_PATTERN_BIND etc.), NULL for none */
} PatternBuiltinVariantExpr;

typedef struct {
    Node   *object;
    InternedString field;
    /* Non-empty when the type checker resolved this access as a method call
     * (`x.m()`): the mangled global to dispatch to (`Type.method`, research/001
     * §12 static dispatch). The emitter lowers such a call to
     * GET_GLOBAL(method) + receiver + args + CALL instead of a field read. */
    InternedString method;
} FieldAccessExpr;

typedef struct {
    Node *value;
} SomeExpr;

typedef struct {
    Node *value;
} OkExpr;

typedef struct {
    Node *value;
} ErrExpr;

typedef struct {
    DYNARRAY(Node *) stmts;
    Node *last_expr; /* may be NULL */
} BlockExpr;

typedef struct {
    Node *cond;
    Node *then_block;
    Node *else_block; /* may be NULL (if-let, or if without else) */
} IfExpr;

typedef struct {
    Node *cond;
    Node *body;
} WhileExpr;

typedef struct {
    InternedString var;
    Node          *iter;
    Node          *body;
} ForExpr;

typedef struct {
    Node *pattern;
    Node *guard;    /* optional guard expression (NULL if no guard) */
    Node *body;
} MatchArm;

typedef struct {
    Node *target; /* expression to match */
    DYNARRAY(MatchArm) arms;
} MatchExpr;

typedef struct {
    Node *value; /* may be NULL for bare return */
} ReturnExpr;

typedef struct {
    /* The assignment target. `Assignment ::= LValue "=" Assignment`
     * (research/001 §12.1) where
     * `LValue ::= Identifier | LValue "." Identifier | LValue "[" Expression "]"`.
     * The report names LValue but never defines it; see constructs/assign.c,
     * which owns the Assignment production. */
    Node          *target;  /* NODE_IDENT | NODE_FIELD_ACCESS | NODE_INDEX */
    InternedString name;    /* mirror of target->as.ident.name when target is an ident */
    Node          *value;
    BinaryOp       op;  /* used by NODE_COMPOUND_ASSIGN */
} AssignExpr;

/* Declaration nodes */
typedef struct {
    InternedString        name;
    DYNARRAY(InternedString) params; /* param names; params[0] == "self" when has_self */
    DYNARRAY(Node *)      param_types; /* NULL entry for a typeless `self` receiver */
    NodeList            generics;  /* NODE_TYPE_PARAM, empty when no `<...>` */
    Node                 *return_type; /* may be NULL */
    Node                 *body;        /* BlockExpr */
    bool                 is_pub;       /* `pub fn` — exported (ARCHITECTURE §10.2) */
    bool                 has_self;      /* receiver method (params[0] is the receiver) */
} FnDecl;

typedef struct {
    DYNARRAY(InternedString) params; /* param names */
    DYNARRAY(Node *)      param_types;
    Node                 *return_type; /* may be NULL */
    Node                 *body;        /* BlockExpr */
} LambdaExpr;

typedef struct {
    InternedString        name;
    DYNARRAY(InternedString) field_names;
    DYNARRAY(Node *)      field_types;
    NodeList            generics;  /* NODE_TYPE_PARAM, empty when no `<...>` */
    bool                  is_pub; /* `pub struct` — exported */
} StructDecl;

typedef struct {
    InternedString        name;
    DYNARRAY(InternedString) variants;       /* unit variant names */
    DYNARRAY(Node *)      variant_payloads;  /* NODE_PAYLOAD, parallel to variants */
    NodeList generics;          /* NODE_TYPE_PARAM, empty when no `<...>` */
    bool                  is_pub;            /* `pub enum` — exported */
} EnumDecl;

/* Trait declaration: `trait Name { fn ... }` (research/001 §12.1 TraitDef).
 * Items are NODE_FN_DECL nodes; a signature-only method (no block) carries an
 * empty body block, so every consumer sees a well-formed function. */
typedef struct {
    InternedString   name;
    DYNARRAY(Node *) items;
    NodeList generics;  /* NODE_TYPE_PARAM, empty when no `<...>` */
    bool             is_pub; /* `pub trait` — exported (ARCHITECTURE §10.2) */
} TraitDecl;

/* Impl block: `impl [TraitName for] Type { fn methods }` (research/001 §12.1
 * ImplBlock). `trait_name` is NULL for an inherent impl. Items are NODE_FN_DECL
 * with has_self; where-clauses are still deferred. */
/* `type Name = Type` (ARCHITECTURE §8): an erased alias; every use resolves
 * to the target type. The checker caches the resolved type on the symbol and
 * tracks `resolving` to reject alias cycles. */
typedef struct {
    InternedString   name;
    Node            *target;     /* NODE_TYPE_* */
    bool             resolving;  /* cycle guard during resolution */
} TypeAliasDecl;

typedef struct {
    InternedString   trait_name; /* NULL when inherent */
    InternedString   type_name;
    DYNARRAY(Node *) items;
    NodeList generics;  /* NODE_TYPE_PARAM, empty when no `<...>` */
} ImplDecl;

/* Payload of a data-carrying enum variant:
 * `enum Mover { Paso(i32) PasoDoble(x: i32, y: i32) }`.
 * Unnamed fields (`Paso(i32)`) keep name == NULL. Cites research/004 §9.2;
 * owned by constructs/enum_variant.c. */
typedef struct {
    InternedString name;                     /* may be NULL for unnamed fields */
    Node          *type;                     /* NODE_TYPE_* */
} PayloadField;

typedef struct {
    DYNARRAY(PayloadField) fields;
} PayloadExpr;

typedef struct {
    InternedString name;
    Node          *type;
    Node          *value; /* may be NULL */
    bool           is_pub; /* `pub const` — exported; `val` never is */
} ConstDecl;

typedef struct {
    InternedString name;
    Node          *type;
    Node          *value; /* may be NULL */
    bool           is_mut;
} VarDecl;

/* Type nodes */
typedef struct {
    InternedString name;
    NodeList        generics; /* type arguments of `Box<i32>`, empty without `<...>` */
} TypeIdent;

typedef struct {
    Node *inner;
} TypeOptional;

typedef struct {
    Node *elem_type;
    Node *size; /* may be NULL for dynamic arrays */
} TypeArray;

typedef struct {
    DYNARRAY(Node *) param_types;
    Node            *return_type;
} TypeFn;

/* Module */
typedef struct {
    DYNARRAY(Node *) items;
} ModuleNode;

/* Import / from declarations (research/001 §12.1) */
typedef struct {
    InternedString path;   /* source text of the whole path, e.g. "geometry.mesh" */
    InternedString alias;  /* NULL when no "as" */
} ImportDecl;

typedef struct {
    InternedString path;          /* source text of the whole path */
    DYNARRAY(Node *) items;       /* NODE_IMPORT_ITEM nodes */
} FromDecl;

typedef struct {
    InternedString name;
    InternedString alias;         /* NULL when no `as` */
} ImportItem;

/* One generic parameter: `T` or `T: Show + Debug` (research/001 §12.1
 * GenericParam / TraitBounds). Bounds are NODE_TYPE_IDENT nodes, empty when
 * the parameter carries no bound. Owned by constructs/generic_params.c. */
typedef struct {
    InternedString   name;
    DYNARRAY(Node *) bounds; /* NODE_TYPE_IDENT, empty when unbounded */
} TypeParam;

/* -----------------------------------------------------------
 * §9: AST Node (union)
 * ----------------------------------------------------------- */

struct Node {
    NodeKind kind;
    SrcLoc   loc;
    union {
        IntLitExpr      int_lit;
        FloatLitExpr    float_lit;
        StringLitExpr   string_lit;
        BoolLitExpr     bool_lit;
        IdentExpr       ident;
        BinaryExpr      binary;
        UnaryExpr       unary;
        CallExpr        call;
        IndexExpr       index;
        ArrayLitExpr    array_lit;
        RangeExpr       range;
        StructLitExpr   struct_lit;
        PayloadExpr     payload;
        FieldAccessExpr field_access;
        SomeExpr        some_expr;
        OkExpr          ok_expr;
        ErrExpr         err_expr;
        struct { Node *inner; } try_expr;
        PatternOrExpr   pattern_or;
        PatternBindExpr pattern_bind;
        PatternVariantBindExpr pattern_variant_bind;
        PatternBuiltinVariantExpr pattern_builtin_variant;
        BlockExpr       block;
        IfExpr          if_expr;
        WhileExpr       while_expr;
        ForExpr         for_expr;
        MatchExpr       match_expr;
        ReturnExpr      return_expr;
        AssignExpr      assign;
        FnDecl          fn_decl;
        LambdaExpr      lambda;
        StructDecl      struct_decl;
        EnumDecl        enum_decl;
        TraitDecl       trait_decl;
        TypeAliasDecl   type_alias;
        ImplDecl        impl_decl;
        ConstDecl       const_decl;
        VarDecl         var_decl;
        TypeIdent       type_ident;
        TypeOptional    type_optional;
        TypeArray       type_array;
        TypeFn          type_fn;
        ModuleNode      module;
        ImportDecl       import;
        FromDecl         from;
        ImportItem       import_item;
        TypeParam        type_param;
    } as;
};

Node *node_new(Arena *a, NodeKind kind, SrcLoc loc);

/* -----------------------------------------------------------
 * §10: Parser API
 * ----------------------------------------------------------- */

typedef struct Parser Parser;

Parser *parser_create(Lexer *lexer, Arena *arena, StringTable *strings);
Node   *parser_parse_module(Parser *p);
void    parser_destroy(Parser *p);

/* True if any syntax error was reported (0 = clean parse) */
bool    parser_had_error(Parser *p);

/* -----------------------------------------------------------
 * §11: Type System
 * ----------------------------------------------------------- */

typedef enum {
    TYPE_VOID,
    TYPE_BOOL,
    TYPE_INT,
    TYPE_INT64,
    TYPE_UINT32,
    TYPE_UINT64,
    /* DEC-040: i8/i16/u8/u16 son CONTRATOS de tipo (surface + chequeo), no
     * representaciones: el runtime sigue siendo i64 con wrap de dos
     * complementos en las cuatro rutas (igual que i32 hoy, que tampoco
     * envuelve a 32 bits — research/035 §13.2). */
    TYPE_INT8,
    TYPE_INT16,
    TYPE_UINT8,
    TYPE_UINT16,
    /* An integer literal that has not been given a type yet.
     *
     * Integer literals are polymorphic (ARCHITECTURE.md §5.1): `5` has no type
     * of its own, it adopts the integer type the surrounding context requires
     * (`let x: i64 = 5`, `f(5)` with `f(x: i64)`), like Rust's literal model.
     * Without this kind every literal was i32, so `i64`/`u32`/`u64` resolved as
     * type names but no value could ever have one of those types
     * (COHERENCE_AUDIT.md Hallazgo E). Where nothing else decides, a binding
     * takes the default integer type — see typecheck_var_decl. */
    TYPE_INT_LITERAL,
    TYPE_FLOAT,
    TYPE_STRING,
    TYPE_OPTIONAL,
    TYPE_RESULT,    /* Result<T, E>: static ok/err payloads (DEC-056) */
    TYPE_ARRAY,
    TYPE_FN,
    TYPE_STRUCT,
    TYPE_ENUM,
    TYPE_NIL,       /* nil literal type — unifies with any optional */
    TYPE_PARAM,     /* one `<T>` placeholder of the generic fn being checked
                     * (Phase 2.4 step 2a); equal only to the same T of the
                     * same owner function */
    TYPE_UNKNOWN,
    TYPE_ERROR,
} TypeKind;

typedef struct Type Type;

/* Compile-time payload layout of one data-carrying enum variant, parallel to
 * the variant list in `Type::enumeration`. Unnamed fields keep name NULL.
 * Cites research/004 §6.2/§9.2; owned by the checker's enum declaration pass. */
typedef struct {
    InternedString *names;   /* may be NULL when all fields are unnamed */
    Type          **types;
    size_t          field_count;
} VariantLayout;
typedef struct {
    InternedString name;
    Type          *type;
} StructField;

struct Type {
    TypeKind kind;
    union {
        struct { Type *inner; } optional;
        struct { Type *ok; Type *err; } result;
        struct { Type *elem; Node *size; } array;
        struct { Type **params; size_t param_count; Type *ret; } fn;
        struct {
            InternedString  name;
            InternedString *variants;
            /* Payload layouts, parallel to `variants`. NULL when the enum has
             * no data-carrying variant; unit variants carry field_count == 0. */
            VariantLayout  *payloads;
            size_t          variant_count;
        } enumeration;
        struct {
            InternedString  name;
            StructField    *fields;
            size_t          field_count;
        } struc;
        struct {
            InternedString name;
            /* The owning fn/struct declaration: two `<T>` placeholders are
             * equal only when they come from the same declaration. */
            Node           *owner;
        } type_param;
    } as;
};

Type *type_new(Arena *a, TypeKind kind);
bool  type_eq(Type *a, Type *b);
void  type_print(Type *t);

/* -----------------------------------------------------------
 * §12: Symbol Table
 * ----------------------------------------------------------- */

typedef struct Symbol Symbol;

struct Symbol {
    InternedString name;
    Type          *type;
    bool           is_mut;
    bool           is_fn;
    /* A generic function: registered with TYPE_PARAM placeholders; calls
     * need call-site inference (Phase 2.4 step 2b) and the name can never
     * be used as a value. */
    bool           is_generic;
    /* The NODE_FN_DECL this symbol was registered from; call-site inference
     * needs the AST to read the `<...>` list and clone an instance wrapper
     * (Phase 2.4 step 2b). NULL for non-function symbols. */
    Node          *fn_ast;
    /* The NODE_STRUCT_DECL (later NODE_ENUM_DECL) this symbol was registered
     * from; instantiating `Box<i32>` re-resolves the declaration's field
     * types with the parameters bound to the arguments (Phase 2.4 step 3b).
     * NULL for non-type symbols. */
    Node          *type_ast;
    SrcLoc         def_loc;
    uint32_t       seq;  /* monotonic insertion order (for scoped removal) */
    Symbol        *next; /* for hash chain */
};

typedef struct SymbolTable SymbolTable;

SymbolTable *symbol_table_create(Arena *a, size_t size);
void         symbol_table_insert(SymbolTable *st, Symbol sym);
Symbol      *symbol_table_lookup(SymbolTable *st, InternedString name);
void         symbol_table_push_scope(SymbolTable *st);
void         symbol_table_pop_scope(SymbolTable *st);

/* -----------------------------------------------------------
 * §13: Type Checker API
 * ----------------------------------------------------------- */

typedef struct TypeChecker TypeChecker;

TypeChecker *typechecker_create(Arena *arena, StringTable *strings);
Type        *typecheck(TypeChecker *tc, Node *node);
void         typechecker_destroy(TypeChecker *tc);

/* Number of type errors recorded (0 = success) */
int          typechecker_error_count(TypeChecker *tc);

/* One materialized instantiation of a generic function (Phase 2.4 step 2b).
 * `wrapper` is a NODE_FN_DECL sharing the source body but named with the
 * mangled `fn<T1,T2>` global; it is appended to the module right after its
 * source so module-level order stays decl-before-use. `rewrites` maps the
 * callee-ident nodes of calls *inside the shared body* whose target depends
 * on this instance's bindings (the same node needs a different mangled name
 * per instance, so the emitter consults this table under the instance the
 * body is being emitted for). */
typedef struct { Node *callee; InternedString name; } GenericRewrite;

typedef struct {
    Node          *source; /* the original generic NODE_FN_DECL */
    Node          *wrapper;
    GenericRewrite *rewrites;
    size_t         rewrite_count;
} GenericInstance;

/* The instances materialized by the last typecheck (borrowed; the arena owns
 * them). Wire them into the emitter with emitter_set_instances. */
GenericInstance *typechecker_instances(TypeChecker *tc, size_t *out_count);

/* Append every instance wrapper to the module right after its source item,
 * preserving module-level decl-before-use order. Call after typecheck and
 * before emitter_set_instances/emitter_emit. */
void typechecker_append_instances(TypeChecker *tc, Node *module);

/* -----------------------------------------------------------
 * §14: Bytecode
 * ----------------------------------------------------------- */

typedef enum {
    /* Stack operations */
    OPCODE_CONST,         /* push constant */
    OPCODE_POP,           /* pop top */
    OPCODE_DUP,           /* duplicate top */
    OPCODE_SWAP,          /* swap top two values */

    /* Local variables */
    OPCODE_GET_LOCAL,     /* get local variable */
    OPCODE_SET_LOCAL,     /* set local variable */

    /* Global variables */
    OPCODE_GET_GLOBAL,
    OPCODE_SET_GLOBAL,

    /* Arithmetic */
    OPCODE_ADD,
    OPCODE_SUB,
    OPCODE_MUL,
    OPCODE_DIV,
    OPCODE_MOD,
    OPCODE_NEG,

    /* Comparison */
    OPCODE_EQ,
    OPCODE_NEQ,
    OPCODE_LT,
    OPCODE_GT,
    OPCODE_LE,
    OPCODE_GE,

    /* Logical */
    OPCODE_AND,
    OPCODE_OR,
    OPCODE_NOT,

    /* Bitwise */
    OPCODE_BIT_AND,
    OPCODE_BIT_OR,
    OPCODE_BIT_XOR,
    OPCODE_SHL,
    OPCODE_SHR,
    OPCODE_BIT_NOT,

    /* Control flow */
    OPCODE_JUMP,          /* unconditional jump */
    OPCODE_JUMP_IF_FALSE, /* conditional jump */
    OPCODE_JUMP_IF_TRUE,

    /* Aggregates */
    OPCODE_NEW_ARRAY,     /* pop N values, push array */
    OPCODE_INDEX,         /* pop index, array; push element */
    OPCODE_LEN,           /* pop array; push length */
    OPCODE_NEW_STRUCT,    /* pop layout + N field values, push struct */
    OPCODE_GET_FIELD,     /* pop field name, struct; push field value */
    OPCODE_SET_INDEX,     /* pop value, index, array; store, push value */
    OPCODE_SET_FIELD,     /* operand: field-name constant; pop value, struct; store, push value */
    OPCODE_NEW_ENUM,      /* operand: (variant << 16) | count; pop N payload values, push enum */
    OPCODE_GET_ENUM_FIELD, /* operand: field index; pop enum data value, push field value */

    /* Functions */
    OPCODE_CALL,          /* call function */
    OPCODE_RET,           /* return from function */
    OPCODE_CLOSURE,       /* operand: (fn_const << 8) | capture_count; pop N captured
                             values, clone the template FnObj with them as env, push */
    OPCODE_GET_CAPTURE,   /* operand: capture index; push env[index] of the callee
                             (slot 0 of the current frame holds the closure) */

    /* I/O */
    OPCODE_PRINT,         /* print value */

    /* Option/Result wrapping */
    OPCODE_WRAP_OK,       /* pop inner, push ok(inner) */
    OPCODE_WRAP_ERR,      /* pop inner, push err(inner) */
    OPCODE_WRAP_SOME,     /* pop inner, push some(inner) */

    /* Special */
    OPCODE_HALT,          /* stop execution */
    OPCODE_TRY_UNWRAP,    /* expr? — unwrap Result/Option or early return */
    OPCODE_TAG_IS,        /* pop value, push bool: is it the given tag? (operand: 0=Ok,1=Err,2=Some,3=None) */
    OPCODE_UNWRAP,        /* pop VAL_OK/VAL_ERR/VAL_SOME, push inner value */
    OPCODE_MATCH_NONE,    /* no match arm matched at runtime: abort with a
                             positioned error. The exhaustiveness checker
                             (audit §3.8) makes this unreachable for
                             provably-total targets, but Tier-2 optional
                             aliasing (ok/err vs some tags) can still slip
                             every arm — never yield a lying nil. Modeled as
                             a push (+1) because the match "produces" the
                             value control never reaches. */
} OpCode;

typedef struct {
    OpCode  op;
    uint32_t line;
    union {
        uint32_t index;    /* constant/local index */
        int32_t  offset;   /* jump offset */
        uint8_t  arg_count; /* call argument count */
    } arg;
} Instruction;

/* Forward declarations for §15/§16 */
typedef struct Value Value;

/* -----------------------------------------------------------
 * §15: Bytecode Emitter API
 * ----------------------------------------------------------- */

typedef struct Emitter Emitter;

Emitter *emitter_create(Arena *arena, StringTable *strings);
void     emitter_emit(Emitter *e, Node *module);
void     emitter_destroy(Emitter *e);

/* The generic instances materialized by the checker (Phase 2.4 step 2b):
 * while emitting a wrapper's body the emitter renames the callee idents
 * listed in that instance's rewrites to the mangled global. */
void     emitter_set_instances(Emitter *e, GenericInstance *instances, size_t count);

/* Access emitted bytecode */
const Instruction *emitter_get_code(Emitter *e, size_t *out_len);
const Value       *emitter_get_constants(Emitter *e, size_t *out_len);

/* Number of code-generation errors recorded (0 = success) */
int emitter_error_count(Emitter *e);

/* -----------------------------------------------------------
 * §16: Value (VM runtime)
 * ----------------------------------------------------------- */

typedef enum {
    VAL_NIL,
    VAL_BOOL,
    VAL_INT,
    VAL_FLOAT,
    VAL_STRING,
    VAL_ARRAY,
    VAL_STRUCT,
    VAL_STRUCT_DEF,
    VAL_ENUM,      /* unit variant: enum_val (name pair, no payload) */
    VAL_ENUM_DATA, /* data-carrying variant: enum_obj (tag + payload fields) */
    VAL_ENUM_DEF,
    VAL_FN,
    VAL_OK,      /* Result::Ok(value) */
    VAL_ERR,     /* Result::Err(value) */
    VAL_SOME,    /* Option::Some(value) */
} ValueKind;

typedef struct Value Value;
typedef struct VM VM;

/* Array object (heap-managed by the VM arena) */
typedef struct {
    Value *elems;
    size_t len;
} ArrayObj;

/* Compile-time struct layout. Strings are interned, so the pointers are
 * stable for the whole compilation and can be shared with the VM. */
typedef struct {
    const char  *name;
    const char **field_names;
    size_t       field_count;
} StructDef;

/* Compile-time layout of one enum variant's payload. Strings are interned.
 * Unnamed fields keep name == NULL; position in the array is their identity. */
typedef struct {
    const char  *name;        /* may be NULL */
    const char **field_names; /* parallel to field_count when named */
    size_t       field_count;
} VariantDef;

/* Compile-time enum layout: the tag is the index into variants. */
typedef struct {
    const char  *name;
    VariantDef  *variants;
    size_t       variant_count;
} EnumDef;

/* Runtime enum value: a variant tag plus its payload fields, stored flat. */
typedef struct {
    const EnumDef *def;
    size_t         variant;
    Value         *fields;
} EnumObj;

/* Runtime struct instance: a layout plus its field values. */
typedef struct {
    const StructDef *def;
    Value           *fields;
} StructObj;

/* Function object.
 *
 * A closure is a FnObj clone whose `env` holds the values captured at
 * creation time (capture-by-value, ARCHITECTURE.md §30.5). Plain functions
 * and lambdas without captures keep env == NULL; the clone shares the
 * template's code/constants pointers, so only the shell is duplicated. */
typedef struct {
    const Instruction *code;
    size_t             code_len;
    Value             *constants;
    size_t             const_len;
    uint8_t            param_count;
    uint16_t           local_count;
    Value             *env;        /* captured values; NULL when not a closure */
    uint8_t            env_len;    /* live entries of env */
} FnObj;

struct Value {
    ValueKind kind;
    union {
        bool        bool_val;
        int64_t     int_val;
        double      float_val;
        /* Strings carry their length: an interned literal may contain a
         * NUL byte (`\0` escape) and a `%s`/strlen read silently
         * truncated it at print, concat, len and equality (audit §2.14). */
        struct { const char *str; size_t len; } string_val;
        ArrayObj   *array_val;
        StructObj  *struct_val;
        StructDef  *struct_def;
        struct { const char *enum_name; const char *variant_name; } enum_val;
        EnumObj     *enum_obj;
        EnumDef     *enum_def;
        FnObj      *fn_val;
        struct { Value *inner; } ok_val;    /* only valid for VAL_OK */
        struct { Value *inner; } err_val;   /* only valid for VAL_ERR */
        struct { Value *inner; } some_val;  /* only valid for VAL_SOME */
    } as;
};

Value value_nil(void);
Value value_bool(bool v);
Value value_int(int64_t v);
Value value_float(double v);
Value value_string(const char *s, size_t len);
Value value_array(ArrayObj *a);
Value value_struct(StructObj *s);
Value value_struct_def(StructDef *d);
Value value_enum(const char *enum_name, const char *variant_name);

/* A data-carrying enum value: `def` carries the layout, `variant` is the tag
 * (index into def->variants) and `fields` holds the payload values in order. */
Value value_enum_with_payload(EnumObj *obj);

/* Compile-time constant: an enum layout the emitter packs once per
 * construction site; the VM clones it when materialising an EnumObj. */
Value value_enum_def(EnumDef *d);
Value value_fn(FnObj *f);
Value value_ok(Arena *a, Value inner);
Value value_err(Arena *a, Value inner);
Value value_some(Arena *a, Value inner);

/* Allocate an array object in the given arena (len may be 0) */
ArrayObj *array_obj_new(Arena *a, size_t len);

/* Allocate a struct instance for the given layout */
StructObj *struct_obj_new(Arena *a, const StructDef *def);
void  value_print(Value v);
bool  value_is_truthy(Value v);

/* -----------------------------------------------------------
 * §17: Virtual Machine API
 * ----------------------------------------------------------- */

typedef enum {
    VM_OK,
    VM_RUNTIME_ERROR,
} VMResult;

VM      *vm_create(Arena *arena);
VMResult vm_run(VM *vm, const Instruction *code, size_t code_len,
                Value *constants, size_t const_len);

/* Render a module's bytecode to stderr. One implementation for both the
 * `--dump-bytecode` flag and the ASTRA_DUMP_VM environment variable. */
void     vm_dump_bytecode(const Instruction *code, size_t code_len,
                          const Value *constants, size_t const_len);
VMResult vm_exec(VM *vm);
void     vm_destroy(VM *vm);

/* -----------------------------------------------------------
 * §18: Compiler Driver
 * ----------------------------------------------------------- */

typedef struct {
    Arena        *arena;
    StringTable  *strings;
    Lexer        *lexer;
    Parser       *parser;
    TypeChecker  *checker;
    Emitter      *emitter;
    VM           *vm;
} Compiler;

Compiler *compiler_create(const char *filename, const char *source, size_t source_len);
VMResult  compiler_run(Compiler *c);
void      compiler_destroy(Compiler *c);

#endif /* ASTRA_H */
