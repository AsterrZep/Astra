#include "priv.h"

/* -----------------------------------------------------------
 * Helper: emit a single instruction
 * ----------------------------------------------------------- */

/* -----------------------------------------------------------
 * Compile-time stack-height model
 * -----------------------------------------------------------
 * AGENTS.md invariant #1 requires every emitter path to leave the VM stack
 * at a predictable height. It was documented but never checked, which is why
 * an imbalance surfaced as a silent read of a stale stack slot rather than a
 * compile error. Every emitted instruction updates a model of the height and
 * emit_expr / emit_stmt assert the effect their node must have.
 *
 * The model is linear, so branchy constructs (`if`, `match`, `&&`, `||`,
 * loops) resynchronise it explicitly where their paths rejoin.
 * ----------------------------------------------------------- */

/* Net effect of one instruction on the VM stack height. Checked against the
 * real semantics in vm.c: SET_LOCAL/SET_GLOBAL pop, NEW_ARRAY pops N and
 * pushes one, NEW_STRUCT pops N, GET_FIELD pops one and pushes one, CALL pops
 * the callee and its arguments and pushes the result. */
static int opcode_stack_effect(OpCode op, uint32_t operand) {
    switch (op) {
    case OPCODE_CONST:
    case OPCODE_DUP:
    case OPCODE_GET_LOCAL:
    case OPCODE_GET_GLOBAL:
    case OPCODE_GET_CAPTURE:
        return 1;

    case OPCODE_POP:
        return -(int)(operand ? operand : 1);

    case OPCODE_SET_LOCAL:
    case OPCODE_SET_GLOBAL:
    case OPCODE_JUMP_IF_FALSE:
    case OPCODE_JUMP_IF_TRUE:
    case OPCODE_INDEX:
    case OPCODE_PRINT:
    case OPCODE_ADD:
    case OPCODE_SUB:
    case OPCODE_MUL:
    case OPCODE_DIV:
    case OPCODE_MOD:
    case OPCODE_EQ:
    case OPCODE_NEQ:
    case OPCODE_LT:
    case OPCODE_GT:
    case OPCODE_LE:
    case OPCODE_GE:
    case OPCODE_AND:
    case OPCODE_OR:
    case OPCODE_BIT_AND:
    case OPCODE_BIT_OR:
    case OPCODE_BIT_XOR:
    case OPCODE_SHL:
    case OPCODE_SHR:
    case OPCODE_RET:
        return -1;

    case OPCODE_NEW_ARRAY:
        return 1 - (int)operand;

    /* Pops the N captured values the creation site pushed and pushes the
     * finished closure: net 1 - N, same operand convention as NEW_ARRAY
     * (the emitter applies the real effect via sp_set_index). */
    case OPCODE_CLOSURE:
        return 1 - (int)(operand & 0xFF);

    case OPCODE_NEW_STRUCT:
    case OPCODE_CALL:
        return -(int)operand;

    case OPCODE_SWAP:
    case OPCODE_NEG:
    case OPCODE_NOT:
    case OPCODE_BIT_NOT:
    case OPCODE_LEN:
    case OPCODE_GET_FIELD:
    case OPCODE_JUMP:
    case OPCODE_HALT:
        return 0;

    /* SET_FIELD pops value + object and pushes the value back; SET_INDEX
     * additionally pops the index. In both the aggregate handle is consumed
     * by the store, which is exactly why the NODE_ASSIGN path below needs no
     * resynchronisation. */
    case OPCODE_SET_FIELD:
        return -1;
    case OPCODE_SET_INDEX:
        return -2;

    /* GET_ENUM_FIELD pops an enum data value and pushes one field; net +0. */
    case OPCODE_GET_ENUM_FIELD:
    case OPCODE_TRY_UNWRAP:
    case OPCODE_WRAP_OK:
    case OPCODE_WRAP_ERR:
    case OPCODE_WRAP_SOME:
    case OPCODE_TAG_IS:
    case OPCODE_UNWRAP:
        return 0;

    /* The unreachable match result: modeled as the push it never delivers
     * (audit §3.8). */
    case OPCODE_MATCH_NONE:
        return 1;

    /* The layout constant sits under the N payload values; the VM consumes
     * layout + fields and pushes the finished enum handle. Emission sets the
     * packed operand afterwards, which is why the extra sp_advance lives at
     * the construction site. */
    case OPCODE_NEW_ENUM:
        return 1;
    }
    return 0;
}

static void sp_advance(Emitter *e, int32_t delta) {
    e->sp += delta;
    if (e->sp > e->sp_high) e->sp_high = e->sp;
}

/* Height effect of one instruction on the *actual* VM frame (`e->rt`).
 * Identical to opcode_stack_effect except for SET_LOCAL, where vm.c pops the
 * value and then pads the frame with nil up to the slot: the new height is
 * max(rt-1, slot+1) — net 0 when the slot sits at the frontier (a fresh
 * local), -1 when it reuses a slot further down (audit §4.7). */
static void rt_advance(Emitter *e, OpCode op, uint32_t operand) {
    if (op == OPCODE_SET_LOCAL) {
        int32_t after_pop = e->rt - 1;
        int32_t after_pad = (int32_t)operand + 1;
        e->rt = after_pop > after_pad ? after_pop : after_pad;
    } else {
        e->rt += opcode_stack_effect(op, operand);
    }
}

/* Emit a store into the last link of an lvalue chain. `place` is the final
 * `.field` / `[index]` link with its `object` stripped: the caller already
 * emitted the read of the aggregate the chain walks to. Both store forms
 * consume the handle and push the stored value back, so the node's net effect
 * stays "one value" and no stack-model resync is needed. */
static void emit_expr(Emitter *e, Node *node);
static void emit_inst(Emitter *e, OpCode op, uint32_t line);
static void emit_inst_index(Emitter *e, OpCode op, uint32_t index, uint32_t line);
static uint32_t add_constant(Emitter *e, Value value);

static void emit_assign_into(Emitter *e, Node *place, Node *value, uint32_t line) {
    if (place->kind == NODE_INDEX) {
        emit_expr(e, place->as.index.index);
        emit_expr(e, value);
        emit_inst(e, OPCODE_SET_INDEX, line);
    } else if (place->kind == NODE_FIELD_ACCESS) {
        uint32_t idx = add_constant(e, value_string(place->as.field_access.field.str, place->as.field_access.field.len));
        emit_expr(e, value);
        emit_inst_index(e, OPCODE_SET_FIELD, idx, line);
    } else {
        fprintf(stderr, "error: invalid assignment target\n");
        e->error_count++;
        return;
    }
}

static void emit_inst(Emitter *e, OpCode op, uint32_t line) {
    /* The limit is a policy, not a physical wall: report it once, then keep
     * appending so the stack model stays consistent. error_count > 0 means
     * nothing will run; silently dropping the instruction used to produce a
     * program that computed the wrong answer. */
    if (e->code_len >= EMITTER_MAX_CODE && !e->code_limit_reported) {
        fprintf(stderr, "error: too many instructions (max %d)\n", EMITTER_MAX_CODE);
        e->code_limit_reported = true;
        e->error_count++;
    }
    if (e->code_len >= e->code_cap) {
        size_t new_cap = e->code_cap == 0 ? 256 : e->code_cap * 2;
        Instruction *new_code = arena_alloc(e->arena,
            sizeof(Instruction) * new_cap, _Alignof(Instruction));
        if (new_code && e->code) {
            memcpy(new_code, e->code, sizeof(Instruction) * e->code_len);
        }
        e->code = new_code;
        e->code_cap = new_cap;
    }
    Instruction inst = {0};
    inst.op  = op;
    inst.line = line;
    e->code[e->code_len++] = inst;
    sp_advance(e, opcode_stack_effect(op, 0));
    /* SET_LOCAL's height effect depends on its slot operand, which
     * emit_inst_index patches right after this returns — sp_set_index
     * applies it there. Every SET_LOCAL must go through emit_inst_index. */
    if (op != OPCODE_SET_LOCAL)
        rt_advance(e, op, 0);
}

/* Some operands are counts of values, so patching one changes the stack
 * effect. These two helpers keep the model honest about that. */
static void sp_set_index(Emitter *e, size_t code_index, uint32_t value) {
    if (code_index >= e->code_len) return;
    OpCode op = e->code[code_index].op;
    uint32_t old = e->code[code_index].arg.index;
    e->code[code_index].arg.index = value;
    sp_advance(e, opcode_stack_effect(op, value) - opcode_stack_effect(op, old));
    if (op == OPCODE_SET_LOCAL) {
        /* emit_inst skipped it: now that the slot is known, apply the exact
         * runtime effect (see rt_advance). */
        rt_advance(e, op, value);
    } else {
        e->rt += opcode_stack_effect(op, value) - opcode_stack_effect(op, old);
    }
}

static void sp_set_argcount(Emitter *e, size_t code_index, uint8_t value) {
    if (code_index >= e->code_len) return;
    OpCode op = e->code[code_index].op;
    uint8_t old = e->code[code_index].arg.arg_count;
    e->code[code_index].arg.arg_count = value;
    sp_advance(e, opcode_stack_effect(op, value) - opcode_stack_effect(op, old));
    e->rt += opcode_stack_effect(op, value) - opcode_stack_effect(op, old);
}

static void emit_inst_index(Emitter *e, OpCode op, uint32_t index, uint32_t line) {
    size_t base = e->code_len;
    emit_inst(e, op, line);
    sp_set_index(e, base, index);
}

static void emit_inst_offset(Emitter *e, OpCode op, int32_t offset, uint32_t line) {
    size_t base = e->code_len;
    emit_inst(e, op, line);
    e->code[base].arg.offset = offset;
}

/* -----------------------------------------------------------
 * Helper: add a constant to the pool
 * ----------------------------------------------------------- */

/* -----------------------------------------------------------
 * String-constant index (M8)
 * ----------------------------------------------------------- */

static void str_const_insert(Emitter *e, uint32_t idx) {
    const Value *v = &e->constants[idx];
    const char *s = v->as.string_val.str;
    size_t len = v->as.string_val.len;
    size_t mask = e->str_const_cap - 1;
    size_t slot = (size_t)fnv1a(s, len) & mask;
    while (e->str_const_slots[slot] != 0) slot = (slot + 1) & mask;
    e->str_const_slots[slot] = idx + 1;
    e->str_const_count++;
}

static void str_const_rehash(Emitter *e, size_t new_cap) {
    e->str_const_slots = arena_alloc_zero(e->arena,
        sizeof(uint32_t) * new_cap, _Alignof(uint32_t));
    e->str_const_cap = new_cap;
    e->str_const_count = 0;
    for (size_t i = 0; i < e->const_len; i++) {
        if (e->constants[i].kind == VAL_STRING)
            str_const_insert(e, (uint32_t)i);
    }
}

static bool str_const_lookup(Emitter *e, const char *s, size_t len, uint32_t *out) {
    if (e->str_const_cap == 0) return false;
    size_t mask = e->str_const_cap - 1;
    size_t slot = (size_t)fnv1a(s, len) & mask;
    while (e->str_const_slots[slot] != 0) {
        uint32_t idx = e->str_const_slots[slot] - 1;
        const Value *v = &e->constants[idx];
        if (v->as.string_val.len == len &&
            (len == 0 || memcmp(v->as.string_val.str, s, len) == 0)) {
            *out = idx;
            return true;
        }
        slot = (slot + 1) & mask;
    }
    return false;
}

static uint32_t add_constant(Emitter *e, Value val) {
    if (val.kind == VAL_STRING) {
        uint32_t found;
        if (str_const_lookup(e, val.as.string_val.str, val.as.string_val.len, &found))
            return found;
    } else {
        for (size_t i = 0; i < e->const_len; i++) {
            if (e->constants[i].kind != val.kind) continue;
            switch (val.kind) {
                case VAL_NIL:   return (uint32_t)i;
                case VAL_BOOL:  if (e->constants[i].as.bool_val == val.as.bool_val) return (uint32_t)i; break;
                case VAL_INT:   if (e->constants[i].as.int_val == val.as.int_val) return (uint32_t)i; break;
                case VAL_FLOAT: if (e->constants[i].as.float_val == val.as.float_val) return (uint32_t)i; break;
                case VAL_STRUCT_DEF:
                    if (e->constants[i].as.struct_def == val.as.struct_def) return (uint32_t)i;
                    break;
                default: break;
            }
        }
    }

    /* Report and keep going: returning index 0 used to silently alias every
     * further constant to the first one. */
    if (e->const_len >= EMITTER_MAX_CONSTS && !e->const_limit_reported) {
        fprintf(stderr, "error: too many constants (max %d)\n", EMITTER_MAX_CONSTS);
        e->const_limit_reported = true;
        e->error_count++;
    }
    if (e->const_len >= e->const_cap) {
        size_t new_cap = e->const_cap == 0 ? 64 : e->const_cap * 2;
        Value *new_consts = arena_alloc(e->arena,
            sizeof(Value) * new_cap, _Alignof(Value));
        if (new_consts && e->constants) {
            memcpy(new_consts, e->constants, sizeof(Value) * e->const_len);
        }
        e->constants = new_consts;
        e->const_cap = new_cap;
    }
    uint32_t idx = (uint32_t)e->const_len;
    e->constants[e->const_len++] = val;
    if (val.kind == VAL_STRING) {
        if (e->str_const_cap == 0 || (e->str_const_count + 1) * 2 > e->str_const_cap)
            str_const_rehash(e, e->str_const_cap ? e->str_const_cap * 2 : 64);
        else
            str_const_insert(e, idx);
    }
    return idx;
}

/* -----------------------------------------------------------
 * Local variable helpers
 * ----------------------------------------------------------- */

static int add_local(Emitter *e, InternedString name) {
    /* Reporting here — at the choke point — closes every call site at once.
     * A plain `let` past 256 locals used to silently become a *global*,
     * changing the program's scoping without a word. */
    if (e->local_count >= EMITTER_MAX_LOCALS) {
        if (!e->locals_limit_reported) {
            /* No node carries a position here, so the file alone is what the
             * zig side prints for the same limit (`file: error: …`,
             * diagnostics format with an empty span) — audit §6.3. */
            if (e->filename)
                fprintf(stderr, "%s: error: too many locals (max %d)\n",
                        e->filename, EMITTER_MAX_LOCALS);
            else
                fprintf(stderr, "error: too many locals (max %d)\n",
                        EMITTER_MAX_LOCALS);
            e->locals_limit_reported = true;
            e->error_count++;
        }
        return -1;
    }
    uint8_t slot = e->local_count;
    e->locals[slot].name  = name;
    e->locals[slot].slot  = slot;
    e->locals[slot].depth = e->scope_depth;
    e->local_count++;
    return slot;
}

static int find_local(Emitter *e, InternedString name) {
    for (int i = e->local_count - 1; i >= 0; i--) {
        if (string_eq(e->locals[i].name, name)) {
            return i;
        }
    }
    return -1;
}

/* Release the slots of the locals declared in the scope being left.
 *
 * This deliberately emits no POP. Locals live in VM stack slots *below* sp
 * (SET_LOCAL writes stack[base+slot] and pads with nil to get there), so a
 * `POP n` here would not remove them: it would remove the n values sitting on
 * top, which is exactly the block's result. That POP was the reason a block
 * used as a value lost its tail expression and the enclosing binding then
 * read a stale slot. Dropping the slot index from the local table is enough; a
 * later binding reuses the slot and SET_LOCAL overwrites it. */
static void pop_scope(Emitter *e) {
    while (e->local_count > 0 &&
           e->locals[e->local_count - 1].depth >= e->scope_depth) {
        e->local_count--;
    }
}

/* Index in the current function's capture list, or -1. Captures sit *after*
 * locals in the name-resolution order: a lambda parameter always shadows an
 * enclosing captured variable of the same name. */
static int find_capture(Emitter *e, InternedString name) {
    for (int i = 0; i < (int)e->capture_count; i++) {
        if (string_eq(e->captures[i].name, name)) {
            return (int)e->captures[i].index;
        }
    }
    return -1;
}

/* -----------------------------------------------------------
 * Free-variable analysis for closures (§30.5 capture-by-value)
 * -----------------------------------------------------------
 * Walks a lambda body and collects the names that resolve to the *enclosing*
 * frame's locals or captures but are not bound inside the lambda. Those
 * become the lambda's env: the creation site pushes their current values and
 * OPCODE_CLOSURE clones the template around them. Nested lambdas contribute
 * their own free names too — a name free at any depth must be reachable from
 * the outermost lambda's env, because inner creation sites read it through
 * GET_LOCAL / GET_CAPTURE of the frame that contains them. Nested `fn`
 * declarations are skipped: only lambdas capture, and a nested fn body keeps
 * the pre-closure behaviour of resolving free names as globals. */

#define FREE_SCOPE_MAX 256

typedef struct {
    Emitter       *e;
    InternedString names[EMITTER_MAX_LOCALS];
    int            name_count;
    int            marks[FREE_SCOPE_MAX];
    int            scope_depth;
    Capture        caps[EMITTER_MAX_LOCALS];
    int            cap_count;
    bool           overflow;
} FreeVars;

static void fv_push_scope(FreeVars *fv) {
    if (fv->scope_depth < FREE_SCOPE_MAX) {
        fv->marks[fv->scope_depth++] = fv->name_count;
    }
}

static void fv_pop_scope(FreeVars *fv) {
    if (fv->scope_depth > 0) {
        fv->name_count = fv->marks[--fv->scope_depth];
    }
}

static void fv_bind(FreeVars *fv, InternedString name) {
    if (fv->name_count < EMITTER_MAX_LOCALS) {
        fv->names[fv->name_count++] = name;
    }
}

static bool fv_bound(FreeVars *fv, InternedString name) {
    for (int i = fv->name_count - 1; i >= 0; i--) {
        if (string_eq(fv->names[i], name)) return true;
    }
    return false;
}

static void fv_ref(FreeVars *fv, InternedString name) {
    if (fv_bound(fv, name)) return;
    /* Not bound inside the lambda: a capture iff the enclosing frame can
     * supply it (a local of the enclosing function or lambda, or one of its
     * own captures). Anything else is a global and stays a global. */
    if (find_local(fv->e, name) < 0 && find_capture(fv->e, name) < 0) return;
    for (int i = 0; i < fv->cap_count; i++) {
        if (string_eq(fv->caps[i].name, name)) return;
    }
    if (fv->cap_count >= 255) { fv->overflow = true; return; }
    fv->caps[fv->cap_count].name = name;
    fv->caps[fv->cap_count].index = (uint8_t)fv->cap_count;
    fv->cap_count++;
}

static void fv_walk(FreeVars *fv, Node *n);
static void fv_pattern(FreeVars *fv, Node *pat);

static void fv_pattern(FreeVars *fv, Node *pat) {
    if (!pat) return;
    switch (pat->kind) {
    case NODE_PATTERN_BIND:
        fv_bind(fv, pat->as.pattern_bind.name);
        break;
    case NODE_PATTERN_VARIANT_BIND:
        for (size_t i = 0; i < pat->as.pattern_variant_bind.bindings.len; i++)
            fv_bind(fv, pat->as.pattern_variant_bind.bindings.data[i]);
        break;
    case NODE_PATTERN_BUILTIN_VARIANT:
        fv_pattern(fv, pat->as.pattern_builtin_variant.payload);
        break;
    case NODE_PATTERN_OR:
        for (size_t i = 0; i < pat->as.pattern_or.alts.len; i++)
            fv_pattern(fv, pat->as.pattern_or.alts.data[i]);
        break;
    default:
        break; /* wildcard / literal patterns bind nothing */
    }
}

static void fv_walk(FreeVars *fv, Node *n) {
    if (!n) return;
    switch (n->kind) {
    case NODE_IDENT:
        fv_ref(fv, n->as.ident.name);
        break;
    case NODE_BINARY_OP:
        fv_walk(fv, n->as.binary.left);
        fv_walk(fv, n->as.binary.right);
        break;
    case NODE_UNARY_OP:
        fv_walk(fv, n->as.unary.operand);
        break;
    case NODE_CALL:
        fv_walk(fv, n->as.call.callee);
        for (size_t i = 0; i < n->as.call.args.len; i++)
            fv_walk(fv, n->as.call.args.data[i]);
        break;
    case NODE_INDEX:
        fv_walk(fv, n->as.index.object);
        fv_walk(fv, n->as.index.index);
        break;
    case NODE_ARRAY_LIT:
        for (size_t i = 0; i < n->as.array_lit.elems.len; i++)
            fv_walk(fv, n->as.array_lit.elems.data[i]);
        break;
    case NODE_RANGE:
        fv_walk(fv, n->as.range.start);
        fv_walk(fv, n->as.range.end);
        break;
    case NODE_STRUCT_LIT:
        for (size_t i = 0; i < n->as.struct_lit.field_values.len; i++)
            fv_walk(fv, n->as.struct_lit.field_values.data[i]);
        break;
    case NODE_FIELD_ACCESS:
        fv_walk(fv, n->as.field_access.object);
        break;
    case NODE_SOME_EXPR: fv_walk(fv, n->as.some_expr.value); break;
    case NODE_OK_EXPR:   fv_walk(fv, n->as.ok_expr.value); break;
    case NODE_ERR_EXPR:  fv_walk(fv, n->as.err_expr.value); break;
    case NODE_TRY_EXPR:  fv_walk(fv, n->as.try_expr.inner); break;
    case NODE_NONE_EXPR:
    case NODE_INT_LIT: case NODE_FLOAT_LIT: case NODE_STRING_LIT: case NODE_BOOL_LIT:
    case NODE_BREAK: case NODE_CONTINUE:
        break;
    case NODE_BLOCK:
        fv_push_scope(fv);
        for (size_t i = 0; i < n->as.block.stmts.len; i++)
            fv_walk(fv, n->as.block.stmts.data[i]);
        fv_walk(fv, n->as.block.last_expr);
        fv_pop_scope(fv);
        break;
    case NODE_IF:
        fv_walk(fv, n->as.if_expr.cond);
        fv_walk(fv, n->as.if_expr.then_block);
        fv_walk(fv, n->as.if_expr.else_block);
        break;
    case NODE_WHILE:
        fv_walk(fv, n->as.while_expr.cond);
        fv_walk(fv, n->as.while_expr.body);
        break;
    case NODE_FOR:
        fv_walk(fv, n->as.for_expr.iter);
        fv_push_scope(fv);
        fv_bind(fv, n->as.for_expr.var);
        fv_walk(fv, n->as.for_expr.body);
        fv_pop_scope(fv);
        break;
    case NODE_MATCH:
        fv_walk(fv, n->as.match_expr.target);
        for (size_t i = 0; i < n->as.match_expr.arms.len; i++) {
            fv_push_scope(fv);
            fv_pattern(fv, n->as.match_expr.arms.data[i].pattern);
            fv_walk(fv, n->as.match_expr.arms.data[i].guard);
            fv_walk(fv, n->as.match_expr.arms.data[i].body);
            fv_pop_scope(fv);
        }
        break;
    case NODE_RETURN:
        fv_walk(fv, n->as.return_expr.value);
        break;
    case NODE_ASSIGN:
    case NODE_COMPOUND_ASSIGN:
        /* The target is a write, but it resolves like a read: assigning to a
         * captured name must be diagnosed, which needs it in the capture set
         * for the body emitter to find (and reject) via find_capture. */
        if (n->as.assign.target && n->as.assign.target->kind == NODE_IDENT)
            fv_ref(fv, n->as.assign.target->as.ident.name);
        else
            fv_walk(fv, n->as.assign.target);
        fv_walk(fv, n->as.assign.value);
        break;
    case NODE_FN_DECL:
        /* Nested named functions do not capture (closures are lambda-only);
         * their bodies keep resolving free names as globals. The declaration
         * itself binds the name in the enclosing lambda. */
        fv_bind(fv, n->as.fn_decl.name);
        break;
    case NODE_LAMBDA:
        fv_push_scope(fv);
        for (size_t i = 0; i < n->as.lambda.params.len; i++)
            fv_bind(fv, n->as.lambda.params.data[i]);
        fv_walk(fv, n->as.lambda.body);
        fv_pop_scope(fv);
        break;
    case NODE_VAR_DECL:
        fv_walk(fv, n->as.var_decl.value);
        fv_bind(fv, n->as.var_decl.name);
        break;
    case NODE_CONST_DECL:
        fv_walk(fv, n->as.const_decl.value);
        fv_bind(fv, n->as.const_decl.name);
        break;
    default:
        /* Type nodes, patterns outside arms, declarations without value
         * children: nothing that can capture. */
        break;
    }
}

/* -----------------------------------------------------------
 * Struct layout registry
 * ----------------------------------------------------------- */

static StructInfo *find_struct(Emitter *e, InternedString name) {
    for (size_t i = 0; i < e->struct_count; i++) {
        if (string_eq(e->structs[i].name, name)) return &e->structs[i];
    }
    return NULL;
}

static EnumInfo *find_enum(Emitter *e, InternedString name) {
    for (size_t i = 0; i < e->enum_count; i++) {
        if (string_eq(e->enums[i].name, name)) return &e->enums[i];
    }
    return NULL;
}

/* Index of a variant within an enum, or -1. */
static int enum_variant_index(EnumInfo *ei, InternedString variant) {
    if (!ei) return -1;
    for (size_t i = 0; i < ei->variant_count; i++) {
        if (string_eq(ei->variants[i], variant)) return (int)i;
    }
    return -1;
}

/* Which enum declares this variant name, or NULL. */
static EnumInfo *find_enum_by_variant(Emitter *e, InternedString variant) {
    for (size_t i = 0; i < e->variant_index_count; i++) {
        if (string_eq(e->variant_index[i].variant, variant)) {
            return &e->enums[e->variant_index[i].enum_idx];
        }
    }
    return NULL;
}

static bool is_known_fn(Emitter *e, InternedString name) {
    for (size_t i = 0; i < e->fn_count; i++) {
        if (string_eq(e->fns[i].name, name)) return true;
    }
    return false;
}

/* Emit a data-carrying variant construction `Enum.Variant(args)` — the
 * only spelling the checker accepts for user variants (DEC-008,
 * research/027 §4); the bare form is rejected upstream, so this serves the
 * qualified callee and keeps the bare one working for anything the checker
 * let through. Returns false when `variant` is not one of `ei`'s (caller
 * falls back to a plain call). */
static bool emit_variant_construction(Emitter *e, Node *node, EnumInfo *ei,
                                      InternedString variant) {
    int vi = enum_variant_index(ei, variant);
    if (vi < 0) return false;
    size_t nf = (size_t)ei->field_counts[vi];
    if (node->as.call.args.len != nf) {
        fprintf(stderr,
                "error: variant '%.*s.%.*s' expects %zu field(s), got %zu\n",
                (int)ei->name.len, ei->name.str,
                (int)variant.len, variant.str,
                nf, node->as.call.args.len);
        e->error_count++;
        return true; /* handled: arity error, stop emitting this node */
    }
    /* Pack the runtime layout: shared by value_print/equality.
     * The value stack only ever sees the finished handle. */
    EnumDef *ed = arena_new(e->arena, EnumDef);
    ed->name = ei->name.str;
    ed->variant_count = ei->variant_count;
    ed->variants = arena_new_array(e->arena, VariantDef, ei->variant_count);
    for (size_t v = 0; v < ei->variant_count; v++) {
        ed->variants[v].name = ei->variants[v].str;
        ed->variants[v].field_count = ei->field_counts[v];
        ed->variants[v].field_names = ei->field_names
            ? ei->field_names[v] : NULL;
    }
    uint32_t def_idx = add_constant(e, value_enum_def(ed));
    emit_inst_index(e, OPCODE_CONST, def_idx, node->loc.line);
    for (size_t i = 0; i < node->as.call.args.len; i++) {
        emit_expr(e, node->as.call.args.data[i]);
    }
    emit_inst(e, OPCODE_NEW_ENUM, node->loc.line);
    e->code[e->code_len - 1].arg.index =
        ((uint32_t)vi << 16) | (uint32_t)nf;
    /* emit_inst applied opcode_stack_effect(op, 0) = +1, but
     * the real effect is -(nf) [pops nf+1, pushes 1]. Correct
     * the model: +1 already applied, need total -(nf), so
     * adjust by -(nf) - (+1) = -(nf+1). The exact runtime
     * model needs the same correction (audit §4.7): a match
     * after the construction computes its frontier from rt. */
    sp_advance(e, -(int)nf - 1);
    e->rt += -(int)nf - 1;
    return true;
}

/* Collect struct/enum declarations before emitting code so literals, field
 * accesses and variants can be resolved without a type table. */
static void register_types(Emitter *e, Node *module) {
    for (size_t i = 0; i < module->as.module.items.len; i++) {
        Node *item = module->as.module.items.data[i];

        if (item->kind == NODE_FN_DECL) {
            if (item->as.fn_decl.generics.len > 0) continue; /* inert (Phase 2.4 step 1) */
            if (e->fn_count >= EMITTER_MAX_FNS) {
                fprintf(stderr, "error: too many functions (max %d)\n",
                        EMITTER_MAX_FNS);
                e->error_count++;
                continue;
            }
            e->fns[e->fn_count++].name = item->as.fn_decl.name;
            continue;
        }

        if (item->kind == NODE_ENUM_DECL) {
            if (item->as.enum_decl.generics.len > 0) continue; /* inert (Phase 2.4 step 1) */
            if (e->enum_count >= EMITTER_MAX_ENUMS) {
                fprintf(stderr, "error: too many enum declarations (max %d)\n",
                        EMITTER_MAX_ENUMS);
                e->error_count++;
                continue;
            }
            size_t nv = item->as.enum_decl.variants.len;
            EnumInfo *ei = &e->enums[e->enum_count++];
            ei->name          = item->as.enum_decl.name;
            ei->variant_count = nv;
            ei->variants      = nv > 0 ? arena_new_array(e->arena, InternedString, nv) : NULL;
            ei->field_names   = nv > 0 ? arena_new_array(e->arena, const char **, nv) : NULL;
            ei->field_counts  = nv > 0 ? arena_new_array(e->arena, uint32_t, nv) : NULL;
            for (size_t j = 0; j < nv; j++) {
                ei->variants[j] = item->as.enum_decl.variants.data[j];
                Node *payload = item->as.enum_decl.variant_payloads.len > j
                    ? item->as.enum_decl.variant_payloads.data[j] : NULL;
                size_t nf = payload ? payload->as.payload.fields.len : 0;
                ei->field_counts[j] = (uint32_t)nf;
                ei->field_names[j]  = nf > 0
                    ? arena_new_array(e->arena, const char *, nf) : NULL;
                for (size_t k = 0; k < nf; k++) {
                    PayloadField *pf = &payload->as.payload.fields.data[k];
                    ei->field_names[j][k] = pf->name.str ? pf->name.str : NULL;
                }
            }
            /* Only data-carrying variants need construction resolution. */
            for (size_t j = 0; j < nv; j++) {
                if (ei->field_counts[j] == 0) continue;
                if (e->variant_index_count >= EMITTER_MAX_VARIANTS) {
                    fprintf(stderr, "error: too many enum variants (max %d)\n",
                            EMITTER_MAX_VARIANTS);
                    e->error_count++;
                    break;
                }
                e->variant_index[e->variant_index_count].variant  = ei->variants[j];
                e->variant_index[e->variant_index_count].enum_idx = e->enum_count - 1;
                e->variant_index_count++;
            }
            continue;
        }

        if (item->kind != NODE_STRUCT_DECL) continue;
        /* Generic declarations ARE emitted: every instance (`Box<i32>`,
         * `Box<string>`) shares the source declaration's runtime def — same
         * field names, same layout — so one def per declaration covers all
         * of them (Phase 2.4 step 3b). */

        if (e->struct_count >= EMITTER_MAX_STRUCTS) {
            fprintf(stderr, "error: too many struct declarations (max %d)\n",
                    EMITTER_MAX_STRUCTS);
            e->error_count++;
            continue;
        }

        size_t n = item->as.struct_decl.field_names.len;
        StructInfo *si = &e->structs[e->struct_count++];
        si->name        = item->as.struct_decl.name;
        si->field_count = n;
        si->fields      = n > 0 ? arena_new_array(e->arena, InternedString, n) : NULL;

        StructDef *def = arena_new(e->arena, StructDef);
        def->name        = si->name.str;
        def->field_count = n;
        def->field_names = n > 0 ? arena_new_array(e->arena, const char *, n) : NULL;

        for (size_t j = 0; j < n; j++) {
            si->fields[j]      = item->as.struct_decl.field_names.data[j];
            def->field_names[j] = si->fields[j].str;
        }

        si->def = def;
    }
}

/* -----------------------------------------------------------
 * Forward declarations
 * ----------------------------------------------------------- */

static void emit_stmt(Emitter *e, Node *node);
static void emit_expr(Emitter *e, Node *node);

static void emit_pattern_tests(Emitter *e, Node *pat, uint8_t slot,
                               uint32_t line, size_t **hits,
                               size_t *hit_len, size_t *hit_cap);

/* -----------------------------------------------------------
 * Loop patch lists (break / continue)
 * ----------------------------------------------------------- */

static void patch_push(Emitter *e, size_t **data, size_t *len, size_t *cap, size_t idx) {
    if (*len >= *cap) {
        size_t new_cap = *cap == 0 ? 8 : *cap * 2;
        size_t *nd = arena_alloc(e->arena, sizeof(size_t) * new_cap, _Alignof(size_t));
        if (nd && *data) memcpy(nd, *data, sizeof(size_t) * (*len));
        *data = nd;
        *cap  = new_cap;
    }
    (*data)[(*len)++] = idx;
}

static LoopPatch *loop_enter(Emitter *e, SrcLoc loc) {
    if (e->loop_depth >= EMITTER_MAX_LOOP_DEPTH) {
        /* Same position shape as the zig emitter's `errLoc`: the loop node's
         * `file:line:col: error: …` (audit §6.3). The filename degrades the
         * way diagnostics.format does when a component is missing. */
        if (loc.filename)
            fprintf(stderr, "%s:%u:%u: error: loop nesting too deep (max %d)\n",
                    loc.filename, loc.line, loc.column, EMITTER_MAX_LOOP_DEPTH);
        else if (e->filename)
            fprintf(stderr, "%s:%u:%u: error: loop nesting too deep (max %d)\n",
                    e->filename, loc.line, loc.column, EMITTER_MAX_LOOP_DEPTH);
        else
            fprintf(stderr, "%u:%u: error: loop nesting too deep (max %d)\n",
                    loc.line, loc.column, EMITTER_MAX_LOOP_DEPTH);
        e->error_count++;
        return NULL;
    }
    LoopPatch *lp = &e->loops[e->loop_depth++];
    memset(lp, 0, sizeof(*lp));
    return lp;
}

static size_t loop_leave(Emitter *e, LoopPatch *lp) {
    /* Returns the real join point of the loop's exit paths. A `break` jumps
     * out from wherever it appears: when it sits above the exit height —
     * because it skipped a match/if close on its way — its path must drop
     * those dead cells before joining, or a later value construct would
     * compute a frontier the runtime never reaches (audit §4.7). NODE_BREAK
     * stashed the model height of each break in its placeholder offset.
     * Breaks at or below the exit height join directly: the loop exit's
     * ensure fills them in. The reconcile stubs are appended here, so the
     * caller must re-patch the natural exit (the condition's jump) past
     * them, onto the returned join. */
    if (!lp) return e->code_len;
    int32_t exit_rt = e->rt;
    size_t n = lp->break_len;
    int32_t *heights = NULL;
    size_t *stub_jumps = NULL;
    if (n > 0) {
        heights = arena_alloc(e->arena, sizeof(int32_t) * n, _Alignof(int32_t));
        stub_jumps = arena_alloc(e->arena, sizeof(size_t) * n, _Alignof(size_t));
    }
    for (size_t i = 0; i < n; i++) {
        /* NODE_BREAK stashed the model height here; remember it before the
         * offset is patched away. */
        heights[i] = e->code[lp->breaks[i]].arg.offset;
        stub_jumps[i] = 0;
    }
    for (size_t i = 0; i < n; i++) {
        int32_t extra = (heights ? heights[i] : 0) - exit_rt;
        if (extra > 0 && heights && stub_jumps) {
            size_t site = lp->breaks[i];
            uint32_t bline = e->code[site].line;
            /* The stub only runs on this break's path; keep the linear model
             * (which continues at the natural exit) untouched. */
            int32_t sp_save = e->sp;
            int32_t rt_save = e->rt;
            e->code[site].arg.offset = (int32_t)(e->code_len - site);
            emit_inst(e, OPCODE_POP, bline);
            sp_set_index(e, e->code_len - 1, (uint32_t)extra);
            emit_inst_offset(e, OPCODE_JUMP, 0, bline);
            e->sp = sp_save;
            e->rt = rt_save;
            stub_jumps[i] = e->code_len - 1;
        }
    }
    /* Continue reconcile stubs (audit §4.10). A `continue` jumps straight to
     * the loop head (while) or the increment (for), skipping the back-edge
     * drain, so its path must arrive at the height the target runs at: above
     * it, drop the cells whose close the jump skips; below it (a continue
     * before declarations the target's natural path executed), re-create them
     * as nil — the next iteration overwrites each before any read. NODE_CONTINUE
     * stashed its model height in the placeholder offset, like NODE_BREAK. */
    size_t nc = lp->cont_len;
    int32_t *c_heights = NULL;
    size_t *c_stub_jumps = NULL;
    if (nc > 0) {
        c_heights = arena_alloc(e->arena, sizeof(int32_t) * nc, _Alignof(int32_t));
        c_stub_jumps = arena_alloc(e->arena, sizeof(size_t) * nc, _Alignof(size_t));
    }
    for (size_t i = 0; i < nc; i++) {
        c_heights[i] = e->code[lp->conts[i]].arg.offset;
        c_stub_jumps[i] = 0;
    }
    for (size_t i = 0; i < nc; i++) {
        int32_t extra = (c_heights ? c_heights[i] : 0) - lp->continue_rt;
        if (!c_heights || !c_stub_jumps || extra == 0) continue;
        size_t site = lp->conts[i];
        uint32_t cline = e->code[site].line;
        /* The stub only runs on this continue's path; keep the linear model
         * untouched, like the break stubs above. */
        int32_t sp_save = e->sp;
        int32_t rt_save = e->rt;
        e->code[site].arg.offset = (int32_t)(e->code_len - site);
        if (extra > 0) {
            emit_inst(e, OPCODE_POP, cline);
            sp_set_index(e, e->code_len - 1, (uint32_t)extra);
        } else {
            uint32_t z = add_constant(e, value_nil());
            for (int32_t k = 0; k < -extra; k++)
                emit_inst_index(e, OPCODE_CONST, z, cline);
        }
        emit_inst_offset(e, OPCODE_JUMP, 0, cline);
        c_stub_jumps[i] = e->code_len - 1;
        e->sp = sp_save;
        e->rt = rt_save;
    }
    size_t join = e->code_len;
    for (size_t i = 0; i < n; i++) {
        bool stubbed = stub_jumps && stub_jumps[i] != 0;
        int32_t extra = heights ? heights[i] - exit_rt : 0;
        if (!stubbed && extra <= 0)
            e->code[lp->breaks[i]].arg.offset =
                (int32_t)(join - lp->breaks[i]);
    }
    for (size_t i = 0; i < n; i++) {
        if (stub_jumps && stub_jumps[i] != 0) {
            e->code[stub_jumps[i]].arg.offset =
                (int32_t)(join - stub_jumps[i]);
        }
    }
    for (size_t i = 0; i < nc; i++) {
        if (c_stub_jumps && c_stub_jumps[i] != 0) {
            e->code[c_stub_jumps[i]].arg.offset =
                (int32_t)(lp->continue_target - c_stub_jumps[i]);
        } else {
            e->code[lp->conts[i]].arg.offset =
                (int32_t)(lp->continue_target - lp->conts[i]);
        }
    }
    e->loop_depth--;
    return join;
}

/* Emit a branch so that it always leaves exactly one value on the stack.
 * Blocks without a tail expression would otherwise leave nothing, making
 * `if`/`else` paths disagree on stack height. */
static void emit_value_branch(Emitter *e, Node *n) {
    if (n && n->kind == NODE_BLOCK && n->as.block.last_expr == NULL) {
        emit_expr(e, n);
        uint32_t z = add_constant(e, value_nil());
        emit_inst_index(e, OPCODE_CONST, z, n->loc.line);
    } else {
        emit_expr(e, n);
    }
}

/* A branch body must leave exactly one value, which is what `if` and `match`
 * require of every arm. */
static void emit_branch_value(Emitter *e, Node *n, const char *where, uint32_t line) {
    int32_t before = e->sp;
    emit_value_branch(e, n);
    if (e->sp != before + 1) {
        fprintf(stderr, "error:%u: internal: %s body left %d values, expected 1\n",
                line, where, e->sp - before);
        e->error_count++;
        e->sp = before + 1;
    }
}

/* Emit a loop body, discarding its tail value if the block has one.
 * Loop bodies are statements: any value they produce must not accumulate
 * on the VM stack across iterations. */
static void emit_loop_body(Emitter *e, Node *body) {
    if (body && body->kind == NODE_BLOCK) {
        bool has_tail = body->as.block.last_expr != NULL;
        emit_expr(e, body);
        if (has_tail) {
            emit_inst(e, OPCODE_POP, body->loc.line);
            e->code[e->code_len - 1].arg.index = 1;
        }
    } else {
        emit_stmt(e, body);
    }
}

/* Emit the value a single pattern alternative matches against. */
static void emit_pattern_value(Emitter *e, Node *pat, uint32_t line) {
    if (!pat) return;

    switch (pat->kind) {
    case NODE_INT_LIT:
    case NODE_FLOAT_LIT:
    case NODE_STRING_LIT:
    case NODE_BOOL_LIT:
    case NODE_UNARY_OP:
        emit_expr(e, pat);
        return;

    case NODE_FIELD_ACCESS: {
        Node *obj = pat->as.field_access.object;
        EnumInfo *ei = (obj && obj->kind == NODE_IDENT)
            ? find_enum(e, obj->as.ident.name) : NULL;
        if (!ei) {
            fprintf(stderr, "error: pattern must be a literal, `_` or Enum.Variant\n");
            e->error_count++;
            break;
        }
        InternedString variant = pat->as.field_access.field;
        if (enum_variant_index(ei, variant) < 0) {
            fprintf(stderr, "error: enum '%.*s' has no variant '%.*s'\n",
                    (int)ei->name.len, ei->name.str,
                    (int)variant.len, variant.str);
            e->error_count++;
        }
        uint32_t idx = add_constant(e, value_enum(ei->name.str, variant.str));
        emit_inst_index(e, OPCODE_CONST, idx, line);
        return;
    }

    default:
        fprintf(stderr, "error: unsupported pattern in match arm\n");
        e->error_count++;
        break;
    }

    /* Fall back to nil so the test is well-formed even after an error. */
    uint32_t z = add_constant(e, value_nil());
    emit_inst_index(e, OPCODE_CONST, z, line);
}

/* Emit `target == pattern` tests; on success jump to the arm body. */
static void emit_pattern_tests(Emitter *e, Node *pat, uint8_t slot,
                               uint32_t line, size_t **hits,
                               size_t *hit_len, size_t *hit_cap) {
    if (!pat) return;

    if (pat->kind == NODE_PATTERN_OR) {
        for (size_t i = 0; i < pat->as.pattern_or.alts.len; i++) {
            emit_pattern_tests(e, pat->as.pattern_or.alts.data[i], slot, line,
                               hits, hit_len, hit_cap);
        }
        return;
    }

    /* Binding pattern: always matches, no comparison needed. The caller
     * will create the local and store the value before emitting the body. */
    if (pat->kind == NODE_PATTERN_BIND) {
        emit_inst_offset(e, OPCODE_JUMP, 0, line);
        patch_push(e, hits, hit_len, hit_cap, e->code_len - 1);
        return;
    }

    /* Enum variant with payload bindings: check the variant tag, then let
     * the caller extract payload fields into binding locals. */
    if (pat->kind == NODE_PATTERN_VARIANT_BIND) {
        Node *var_path = pat->as.pattern_variant_bind.variant;
        if (!var_path || var_path->kind != NODE_FIELD_ACCESS) {
            fprintf(stderr, "error: pattern must be a literal, `_` or Enum.Variant\n");
            e->error_count++;
            return;
        }
        Node *obj = var_path->as.field_access.object;
        EnumInfo *ei = (obj && obj->kind == NODE_IDENT)
            ? find_enum(e, obj->as.ident.name) : NULL;
        if (!ei) {
            fprintf(stderr, "error: pattern must be a literal, `_` or Enum.Variant\n");
            e->error_count++;
            return;
        }
        InternedString variant = var_path->as.field_access.field;
        if (enum_variant_index(ei, variant) < 0) {
            fprintf(stderr, "error: enum '%.*s' has no variant '%.*s'\n",
                    (int)ei->name.len, ei->name.str,
                    (int)variant.len, variant.str);
            e->error_count++;
        }
        uint32_t idx = add_constant(e, value_enum(ei->name.str, variant.str));
        emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
        emit_inst_index(e, OPCODE_CONST, idx, line);
        emit_inst(e, OPCODE_EQ, line);
        emit_inst_offset(e, OPCODE_JUMP_IF_TRUE, 0, line);
        patch_push(e, hits, hit_len, hit_cap, e->code_len - 1);
        return;
    }

    /* Builtin variant pattern: ok(v), err(e), some(x), none.
     * Check the value tag and jump to the arm body on match. */
    if (pat->kind == NODE_PATTERN_BUILTIN_VARIANT) {
        uint32_t tag;
        switch (pat->as.pattern_builtin_variant.kind) {
            case BUILTIN_VARIANT_OK:   tag = 0; break;
            case BUILTIN_VARIANT_ERR:  tag = 1; break;
            case BUILTIN_VARIANT_SOME: tag = 2; break;
            case BUILTIN_VARIANT_NONE: tag = 3; break;
            default: tag = 3; break;
        }
        emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
        emit_inst_index(e, OPCODE_TAG_IS, tag, line);
        emit_inst_offset(e, OPCODE_JUMP_IF_TRUE, 0, line);
        patch_push(e, hits, hit_len, hit_cap, e->code_len - 1);
        return;
    }

    emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
    emit_pattern_value(e, pat, line);
    emit_inst(e, OPCODE_EQ, line);
    emit_inst_offset(e, OPCODE_JUMP_IF_TRUE, 0, line);
    patch_push(e, hits, hit_len, hit_cap, e->code_len - 1);
}

/* Hidden loop temporaries use names that cannot collide with user
 * identifiers, so slot lookups stay unambiguous. */
static InternedString hidden_local(Emitter *e, const char *tag) {
    char buf[32];
    snprintf(buf, sizeof(buf), "$%s", tag);
    return string_intern_cstr(e->strings, buf);
}

/* Pad the local table up to the runtime frontier (audit §4.7). The locals a
 * value construct allocates (hidden scrutinee, arm bindings, arm `let`s) must
 * all land at or above every cell that is already live: a call receiver
 * pushed just before the construct sits at rt-1, and a declaration-count slot
 * below it would overwrite the receiver, because SET_LOCAL writes at
 * base+slot. After padding, `local_count == rt`, so each of the construct's
 * SET_LOCALs lands exactly on the frontier and extends the frame the way the
 * VM's own padding does. */
static void pad_locals_to_rt(Emitter *e, int32_t rt) {
    while ((int32_t)e->local_count < rt) {
        if (add_local(e, hidden_local(e, "pad")) < 0)
            break; /* add_local already reported the limit; recovery only */
    }
}

/* Close a value construct (audit §4.7). Its result sits on top of the stack,
 * but the cells the construct allocated — hidden scrutinee, bindings, arm
 * locals — sit between the frontier the construct entered at and that result.
 * Move the result down to `target` (the entry frontier) and drop everything
 * above it, so every path leaves exactly one cell — the value — above where
 * the construct started. The receiver of a surrounding call then sits at
 * target-1 with the result at target, which keeps the callee and its
 * arguments contiguous for OPCODE_CALL's fn_idx = sp - 1 - argc. */
static void emit_value_close(Emitter *e, int32_t target, uint32_t line) {
    emit_inst_index(e, OPCODE_SET_LOCAL, (uint32_t)target, line);
    /* rt_advance's max() guarantees e->rt >= target + 1 after the store. */
    int32_t extra = e->rt - (target + 1);
    if (extra > 0) {
        emit_inst(e, OPCODE_POP, line);
        sp_set_index(e, e->code_len - 1, (uint32_t)extra);
    }
}

/* After a loop, the cells its declarations created exist only on paths that
 * executed them: a `while false { let t = 1 }` (or a `break` before the
 * declaration) leaves the frame lower than the linear model counted, and a
 * later value construct would compute its frontier from a height the runtime
 * never reached (audit §4.7). Re-create the missing cells unconditionally at
 * the exit target: each `CONST nil; SET_LOCAL s` either fills a hole —
 * extending the frame up to the model, exactly like the VM's padding — or
 * overwrites a dead loop local with nil. Every exit path (natural, `break`,
 * zero iterations) then leaves the same height. The range starts at the
 * loop-entry frontier, so loop state that outlives an iteration (for_i,
 * for_arr, the loop variable) is only overwritten after the loop ends, when
 * it is dead. */
static void emit_loop_exit_ensure(Emitter *e, int32_t entry_rt, uint32_t line) {
    for (int32_t s = entry_rt; s < e->rt; s++) {
        uint32_t z = add_constant(e, value_nil());
        emit_inst_index(e, OPCODE_CONST, z, line);
        emit_inst_index(e, OPCODE_SET_LOCAL, (uint32_t)s, line);
    }
}

/* Back-edge reconcile (audit §4.10). The body's model heights are computed
 * at loop entry, but the natural back-edge carries the runtime to the
 * body-end height: from the second iteration on, the body would run one
 * (or more) cells high, and a value construct whose hidden slot or close
 * target sits between the two heights overwrites live cells — a call's
 * receiver among them (`print(match …)` then dials a stale cell and traps
 * "cannot call non-function value"). Drain the difference before jumping
 * back, so every iteration enters the head at head_rt and re-creates its
 * own declaration cells. The stub only runs on the back-edge path, so the
 * linear model (and loop_leave's exit height) stays untouched. */
static void emit_back_edge_reconcile(Emitter *e, LoopPatch *lp, uint32_t line) {
    if (!lp) return;
    int32_t discard = e->rt - lp->head_rt;
    if (discard <= 0) return;
    int32_t sp_save = e->sp;
    int32_t rt_save = e->rt;
    emit_inst(e, OPCODE_POP, line);
    sp_set_index(e, e->code_len - 1, (uint32_t)discard);
    e->sp = sp_save;
    e->rt = rt_save;
}

/* -----------------------------------------------------------
 * Stack-height assertions
 * ----------------------------------------------------------- */

static const char *node_kind_name(NodeKind kind) {
    switch (kind) {
    case NODE_INT_LIT:           return "IntLit";
    case NODE_FLOAT_LIT:         return "FloatLit";
    case NODE_STRING_LIT:        return "StringLit";
    case NODE_BOOL_LIT:          return "BoolLit";
    case NODE_SOME_EXPR:         return "SomeExpr";
    case NODE_NONE_EXPR:         return "NoneExpr";
    case NODE_OK_EXPR:           return "OkExpr";
    case NODE_ERR_EXPR:          return "ErrExpr";
    case NODE_TRY_EXPR:          return "TryExpr";
    case NODE_IDENT:             return "Ident";
    case NODE_BINARY_OP:         return "BinaryOp";
    case NODE_UNARY_OP:          return "UnaryOp";
    case NODE_CALL:              return "Call";
    case NODE_INDEX:             return "Index";
    case NODE_ARRAY_LIT:         return "ArrayLit";
    case NODE_RANGE:             return "Range";
    case NODE_LAMBDA:            return "Lambda";
    case NODE_STRUCT_LIT:        return "StructLit";
    case NODE_PAYLOAD:           return "Payload";
    case NODE_FIELD_ACCESS:      return "FieldAccess";
    case NODE_PATTERN_WILDCARD:    return "PatternWildcard";
    case NODE_PATTERN_BIND:        return "PatternBind";
    case NODE_PATTERN_VARIANT_BIND: return "PatternVariantBind";
    case NODE_PATTERN_BUILTIN_VARIANT: return "PatternBuiltinVariant";
    case NODE_PATTERN_OR:          return "PatternOr";
    case NODE_OPTIONAL_CHAIN:    return "OptionalChain";
    case NODE_BLOCK:             return "Block";
    case NODE_IF:                return "If";
    case NODE_WHILE:             return "While";
    case NODE_FOR:               return "For";
    case NODE_MATCH:             return "Match";
    case NODE_RETURN:            return "Return";
    case NODE_BREAK:             return "Break";
    case NODE_CONTINUE:          return "Continue";
    case NODE_ASSIGN:            return "Assign";
    case NODE_COMPOUND_ASSIGN:   return "CompoundAssign";
    case NODE_FN_DECL:           return "FnDecl";
    case NODE_STRUCT_DECL:       return "StructDecl";
    case NODE_TYPE_ALIAS:        return "TypeAlias";
    case NODE_ENUM_DECL:         return "EnumDecl";
    case NODE_CONST_DECL:        return "ConstDecl";
    case NODE_VAR_DECL:          return "VarDecl";
    case NODE_TYPE_IDENT:        return "TypeIdent";
    case NODE_TYPE_OPTIONAL:     return "TypeOptional";
    case NODE_TYPE_ARRAY:        return "TypeArray";
    case NODE_TYPE_FN:           return "TypeFn";
    case NODE_MODULE:            return "Module";
    case NODE_USE:               return "Use";
    case NODE_IMPORT:            return "Import";
    case NODE_FROM:              return "From";
    case NODE_IMPORT_ITEM:       return "ImportItem";
    case NODE_TYPE_PARAM:        return "TypeParam";
    case NODE_TRAIT:             return "Trait";
    case NODE_IMPL:              return "Impl";
    }
    return "?";
}

/* Height a node is required to leave behind when emitted as an expression:
 * one value when it produces one, zero for declarations and for constructs
 * that are statements (`while`, `for`, `return`, `break`, `continue`). */
static int node_value_effect(Node *node) {
    if (!node) return 0;
    switch (node->kind) {
    case NODE_WHILE:
    case NODE_FOR:
    case NODE_RETURN:
    case NODE_BREAK:
    case NODE_CONTINUE:
    case NODE_FN_DECL:
    case NODE_STRUCT_DECL:
    case NODE_ENUM_DECL:
    case NODE_TYPE_ALIAS:
    case NODE_CONST_DECL:
    case NODE_VAR_DECL:
    case NODE_USE:
    case NODE_IMPORT:
    case NODE_FROM:
    case NODE_IMPORT_ITEM:
    case NODE_TYPE_PARAM:
    case NODE_TRAIT:
    case NODE_IMPL:
    case NODE_MODULE:
    case NODE_RANGE:
        return 0;
    case NODE_BLOCK:
        return node->as.block.last_expr ? 1 : 0;
    default:
        return 1;
    }
}

/* Assert the height a node was required to produce, then resynchronise so a
 * single bug does not cascade into a flood of follow-on reports. */
static void sp_check(Emitter *e, Node *node, int32_t before, int expected,
                     const char *where) {
    int32_t want = before + expected;
    if (e->sp == want) return;

    fprintf(stderr, "%s:%u: error: internal: stack imbalance in %s %s: "
                    "expected height %d, emitter computed %d\n",
            node->loc.filename ? node->loc.filename : "?", node->loc.line,
            where, node_kind_name(node->kind), want, e->sp);
    e->error_count++;
    e->sp = want;
}

/* -----------------------------------------------------------
 * Expression emitter — leaves a value on the stack
 * ----------------------------------------------------------- */

static void emit_expr_inner(Emitter *e, Node *node);

static void emit_expr(Emitter *e, Node *node) {
    if (!node) return;
    if (e->emit_depth >= EMITTER_MAX_EMIT_DEPTH) {
        if (!e->emit_depth_reported) {
            SrcLoc loc = node->loc;
            if (loc.filename)
                fprintf(stderr, "%s:%u:%u: error: emit nesting too deep (max %d)\n",
                        loc.filename, loc.line, loc.column, EMITTER_MAX_EMIT_DEPTH);
            else if (e->filename)
                fprintf(stderr, "%s:%u:%u: error: emit nesting too deep (max %d)\n",
                        e->filename, loc.line, loc.column, EMITTER_MAX_EMIT_DEPTH);
            else
                fprintf(stderr, "%u:%u: error: emit nesting too deep (max %d)\n",
                        loc.line, loc.column, EMITTER_MAX_EMIT_DEPTH);
            e->emit_depth_reported = true;
            e->error_count++;
        }
        /* Keep the stack model balanced so the failure stays one diagnostic. */
        uint32_t nil_idx = add_constant(e, value_nil());
        emit_inst_index(e, OPCODE_CONST, nil_idx, node->loc.line);
        return;
    }
    e->emit_depth++;
    emit_expr_inner(e, node);
    e->emit_depth--;
}

static void emit_expr_inner(Emitter *e, Node *node) {
    int32_t sp_before = e->sp;

    switch (node->kind) {
    case NODE_INT_LIT: {
        uint32_t idx = add_constant(e, value_int(node->as.int_lit.value));
        emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
    } break;

    case NODE_FLOAT_LIT: {
        uint32_t idx = add_constant(e, value_float(node->as.float_lit.value));
        emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
    } break;

    case NODE_STRING_LIT: {
        uint32_t idx = add_constant(e, value_string(node->as.string_lit.value.str, node->as.string_lit.value.len));
        emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
    } break;

    case NODE_BOOL_LIT: {
        uint32_t idx = add_constant(e, value_bool(node->as.bool_lit.value));
        emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
    } break;

    case NODE_IDENT: {
        int slot = find_local(e, node->as.ident.name);
        if (slot >= 0) {
            emit_inst_index(e, OPCODE_GET_LOCAL, (uint32_t)slot, node->loc.line);
        } else {
            int cap = find_capture(e, node->as.ident.name);
            if (cap >= 0) {
                /* Free variable of the enclosing lambda: read it out of the
                 * closure's env. Slot 0 of this frame still holds the callee,
                 * so GET_CAPTURE reaches it without a CallFrame change. */
                emit_inst_index(e, OPCODE_GET_CAPTURE, (uint32_t)cap, node->loc.line);
            } else {
                /* Phase 2.4 step 2b: inside an instance body a recorded
                 * callee ident names the mangled global of its target
                 * instance, not the source generic. */
                InternedString gname = node->as.ident.name;
                if (e->current_instance) {
                    for (size_t i = 0; i < e->current_instance->rewrite_count; i++) {
                        if (e->current_instance->rewrites[i].callee == node) {
                            gname = e->current_instance->rewrites[i].name;
                            break;
                        }
                    }
                }
                uint32_t idx = add_constant(e, value_string(gname.str, gname.len));
                emit_inst_index(e, OPCODE_GET_GLOBAL, idx, node->loc.line);
            }
        }
    } break;

    case NODE_BINARY_OP: {
        uint32_t line = node->loc.line;
        if (node->as.binary.op == OP_AND) {
            /* Short-circuit AND: any false operand decides the result. Each
             * skip target is entered right after a JUMP_IF_FALSE popped its
             * condition, so both rejoin at the same height. */
            int32_t base = e->sp;
            int32_t rt0 = e->rt;
            emit_expr(e, node->as.binary.left);
            emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
            size_t patch_false = e->code_len - 1;
            emit_expr(e, node->as.binary.right);
            emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
            size_t patch_right_false = e->code_len - 1;
            uint32_t true_idx = add_constant(e, value_bool(true));
            emit_inst_index(e, OPCODE_CONST, true_idx, line);
            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            size_t patch_end = e->code_len - 1;

            e->code[patch_false].arg.offset = (int32_t)(e->code_len - patch_false);
            e->sp = base;
            e->rt = rt0;
            uint32_t false_idx = add_constant(e, value_bool(false));
            emit_inst_index(e, OPCODE_CONST, false_idx, line);
            /* Each branch target pushes its own constant: without this jump
             * the first CONST falls through to the second and the caller
             * (e.g. a CALL right after) reads the wrong slot — the
             * "cannot call non-function value" of `print(a && b)` with a
             * false left operand (&& / || double-push bug). */
            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            size_t patch_first_end = e->code_len - 1;

            e->code[patch_right_false].arg.offset = (int32_t)(e->code_len - patch_right_false);
            e->sp = base;
            e->rt = rt0;
            emit_inst_index(e, OPCODE_CONST, false_idx, line);

            e->code[patch_first_end].arg.offset = (int32_t)(e->code_len - patch_first_end);
            e->code[patch_end].arg.offset = (int32_t)(e->code_len - patch_end);
            e->sp = base + 1;
            e->rt = rt0 + 1;
        } else if (node->as.binary.op == OP_OR) {
            /* Short-circuit OR: any true operand decides the result. */
            int32_t base = e->sp;
            int32_t rt0 = e->rt;
            emit_expr(e, node->as.binary.left);
            emit_inst_offset(e, OPCODE_JUMP_IF_TRUE, 0, line);
            size_t patch_true = e->code_len - 1;
            emit_expr(e, node->as.binary.right);
            emit_inst_offset(e, OPCODE_JUMP_IF_TRUE, 0, line);
            size_t patch_right_true = e->code_len - 1;
            uint32_t false_idx = add_constant(e, value_bool(false));
            emit_inst_index(e, OPCODE_CONST, false_idx, line);
            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            size_t patch_end = e->code_len - 1;

            e->code[patch_true].arg.offset = (int32_t)(e->code_len - patch_true);
            e->sp = base;
            e->rt = rt0;
            uint32_t true_idx = add_constant(e, value_bool(true));
            emit_inst_index(e, OPCODE_CONST, true_idx, line);
            /* Same double-push guard as OP_AND: the true path must skip the
             * second CONST true or a CALL right after reads the wrong slot. */
            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            size_t patch_first_end = e->code_len - 1;

            e->code[patch_right_true].arg.offset = (int32_t)(e->code_len - patch_right_true);
            e->sp = base;
            e->rt = rt0;
            emit_inst_index(e, OPCODE_CONST, true_idx, line);

            e->code[patch_first_end].arg.offset = (int32_t)(e->code_len - patch_first_end);
            e->code[patch_end].arg.offset = (int32_t)(e->code_len - patch_end);
            e->sp = base + 1;
            e->rt = rt0 + 1;
        } else {
            emit_expr(e, node->as.binary.left);
            emit_expr(e, node->as.binary.right);
            switch (node->as.binary.op) {
                case OP_ADD: emit_inst(e, OPCODE_ADD, line); break;
                case OP_SUB: emit_inst(e, OPCODE_SUB, line); break;
                case OP_MUL: emit_inst(e, OPCODE_MUL, line); break;
                case OP_DIV: emit_inst(e, OPCODE_DIV, line); break;
                case OP_MOD: emit_inst(e, OPCODE_MOD, line); break;
                case OP_EQ:  emit_inst(e, OPCODE_EQ,  line); break;
                case OP_NEQ: emit_inst(e, OPCODE_NEQ, line); break;
                case OP_LT:  emit_inst(e, OPCODE_LT,  line); break;
                case OP_GT:  emit_inst(e, OPCODE_GT,  line); break;
                case OP_LE:  emit_inst(e, OPCODE_LE,  line); break;
                case OP_GE:  emit_inst(e, OPCODE_GE,  line); break;
                case OP_BIT_AND: emit_inst(e, OPCODE_BIT_AND, line); break;
                case OP_BIT_OR:  emit_inst(e, OPCODE_BIT_OR,  line); break;
                case OP_BIT_XOR: emit_inst(e, OPCODE_BIT_XOR, line); break;
                case OP_SHL:     emit_inst(e, OPCODE_SHL,     line); break;
                case OP_SHR:     emit_inst(e, OPCODE_SHR,     line); break;
                default: break;
            }
        }
    } break;

    case NODE_UNARY_OP: {
        emit_expr(e, node->as.unary.operand);
        switch (node->as.unary.op) {
            case UNOP_NEG:     emit_inst(e, OPCODE_NEG,     node->loc.line); break;
            case UNOP_NOT:     emit_inst(e, OPCODE_NOT,     node->loc.line); break;
            case UNOP_BIT_NOT: emit_inst(e, OPCODE_BIT_NOT, node->loc.line); break;
            default: break;
        }
    } break;

    case NODE_CALL: {
        /* A bare-identifier callee may name a data-carrying enum variant
         * (`Paso(x)`); the checker already decided, so mirror its rule here:
         * variant first, function call otherwise. */
        Node *callee = node->as.call.callee;
        /* DEC-022/026 nil-red (R4): `transfer(x);` never becomes a call.
         * The ownership pass (S1/S2) already ran, so this only stores nil
         * into the binding and pushes one value for the statement POP:
         * CONST nil; SET x; CONST nil (net +1, discarded by the stmt).
         * The name therefore never reaches GET_GLOBAL on any bytecode
         * route — a slip outside statement position would fail loudly
         * ("undefined variable") instead of diverging. The value itself
         * is not moved anywhere: with no fiber crossing yet, invalidating
         * the sender IS the move (research/026 §3.4 «check sin cruce»). */
        if (callee->kind == NODE_IDENT &&
            callee->as.ident.name.len == 8 &&
            memcmp(callee->as.ident.name.str, "transfer", 8) == 0) {
            uint32_t line = node->loc.line;
            Node *arg = node->as.call.args.data[0]; /* 1 Ident arg (typecheck) */
            InternedString name = arg->as.ident.name;
            uint32_t nil_idx = add_constant(e, value_nil());
            emit_inst_index(e, OPCODE_CONST, nil_idx, line);
            int slot = find_local(e, name);
            if (slot >= 0) {
                emit_inst_index(e, OPCODE_SET_LOCAL, (uint32_t)slot, line);
            } else if (find_capture(e, name) >= 0) {
                /* Unreachable: a captured binding is aliased, so S2 rejects
                 * the transfer before emit. Refuse instead of writing the
                 * closure's snapshot copy (same stance as assign). */
                fprintf(stderr,
                        "%s:%u: error: cannot transfer captured variable '%.*s'\n",
                        node->loc.filename ? node->loc.filename : "?", line,
                        (int)name.len, name.str);
                e->error_count++;
            } else {
                uint32_t idx = add_constant(e, value_string(name.str, name.len));
                emit_inst_index(e, OPCODE_SET_GLOBAL, idx, line);
            }
            emit_inst_index(e, OPCODE_CONST, nil_idx, line);
            break;
        }
        /* DEC-027 (fase E2): `x.copy()` — the receiver travels as the
         * single argument of the builtin: GET_GLOBAL "copy" + receiver +
         * CALL 1. The typechecker left method == NULL (no mangling), so
         * this must run before the variant/generic paths, which would
         * lower it as a field READ and drop the receiver (argc = 0). */
        if (callee->kind == NODE_FIELD_ACCESS &&
            !callee->as.field_access.method.str &&
            callee->as.field_access.field.len == 4 &&
            memcmp(callee->as.field_access.field.str, "copy", 4) == 0) {
            uint32_t line = node->loc.line;
            uint32_t name_idx = add_constant(e,
                value_string(callee->as.field_access.field.str, callee->as.field_access.field.len));
            emit_inst_index(e, OPCODE_GET_GLOBAL, name_idx, line);
            emit_expr(e, callee->as.field_access.object);
            emit_inst(e, OPCODE_CALL, line);
            sp_set_argcount(e, e->code_len - 1, 1);
            break;
        }
        /* Static method dispatch (Phase 2.3 step 4): the checker annotated
         * the callee with its mangled global, so push that function, then the
         * receiver (argument 0), then the source arguments. */
        if (callee->kind == NODE_FIELD_ACCESS &&
            callee->as.field_access.method.str) {
            uint32_t line = node->loc.line;
            uint32_t name_idx = add_constant(e,
                value_string(callee->as.field_access.method.str, callee->as.field_access.method.len));
            emit_inst_index(e, OPCODE_GET_GLOBAL, name_idx, line);
            emit_expr(e, callee->as.field_access.object);
            for (size_t i = 0; i < node->as.call.args.len; i++) {
                emit_expr(e, node->as.call.args.data[i]);
            }
            emit_inst(e, OPCODE_CALL, line);
            sp_set_argcount(e, e->code_len - 1,
                            (uint8_t)(node->as.call.args.len + 1));
            break;
        }
        /* Qualified variant construction `Enum.Variant(args)` (DEC-008,
         * research/027 §4): same bytecode the bare spelling used to emit. */
        if (callee->kind == NODE_FIELD_ACCESS) {
            Node *obj = callee->as.field_access.object;
            if (obj && obj->kind == NODE_IDENT) {
                EnumInfo *ei = find_enum(e, obj->as.ident.name);
                if (ei && emit_variant_construction(e, node, ei,
                                                    callee->as.field_access.field)) {
                    break;
                }
            }
        }
        /* Bare callee: the checker rejects user variants here (DEC-008), so
         * this only mirrors its rule defensively — the builtins `some/ok/err`
         * are VM natives and never resolve through this registry. */
        if (callee->kind == NODE_IDENT && !is_known_fn(e, callee->as.ident.name)) {
            EnumInfo *ei = find_enum_by_variant(e, callee->as.ident.name);
            if (ei && emit_variant_construction(e, node, ei, callee->as.ident.name)) {
                break;
            }
        }
        emit_expr(e, node->as.call.callee);
        for (size_t i = 0; i < node->as.call.args.len; i++) {
            emit_expr(e, node->as.call.args.data[i]);
        }
        emit_inst(e, OPCODE_CALL, node->loc.line);
        sp_set_argcount(e, e->code_len - 1, (uint8_t)node->as.call.args.len);
    } break;

    case NODE_ARRAY_LIT: {
        for (size_t i = 0; i < node->as.array_lit.elems.len; i++) {
            emit_expr(e, node->as.array_lit.elems.data[i]);
        }
        emit_inst(e, OPCODE_NEW_ARRAY, node->loc.line);
        sp_set_index(e, e->code_len - 1, (uint32_t)node->as.array_lit.elems.len);
    } break;

    case NODE_INDEX: {
        emit_expr(e, node->as.index.object);
        emit_expr(e, node->as.index.index);
        emit_inst(e, OPCODE_INDEX, node->loc.line);
    } break;

    case NODE_STRUCT_LIT: {
        uint32_t line = node->loc.line;
        InternedString sname = node->as.struct_lit.name;
        StructInfo *si = find_struct(e, sname);
        if (!si) {
            fprintf(stderr, "error: unknown struct '%.*s'\n", (int)sname.len, sname.str);
            e->error_count++;
            break;
        }

        bool ok = true;

        /* Reject fields the struct does not declare. */
        for (size_t j = 0; j < node->as.struct_lit.field_names.len; j++) {
            InternedString fname = node->as.struct_lit.field_names.data[j];
            bool found = false;
            for (size_t i = 0; i < si->field_count; i++) {
                if (string_eq(si->fields[i], fname)) { found = true; break; }
            }
            if (!found) {
                fprintf(stderr, "error: struct '%.*s' has no field '%.*s'\n",
                        (int)sname.len, sname.str, (int)fname.len, fname.str);
                e->error_count++;
                ok = false;
            }
        }

        /* Values are pushed in declaration order, so the runtime layout and
         * the stack always agree regardless of literal field order. The
         * layout constant is added per function pool, since each function
         * owns its own constant table. */
        uint32_t def_idx = add_constant(e, value_struct_def((StructDef *)si->def));
        emit_inst_index(e, OPCODE_CONST, def_idx, line);
        for (size_t i = 0; i < si->field_count; i++) {
            int vi = -1;
            for (size_t j = 0; j < node->as.struct_lit.field_names.len; j++) {
                if (string_eq(node->as.struct_lit.field_names.data[j], si->fields[i])) {
                    vi = (int)j;
                    break;
                }
            }
            if (vi < 0) {
                fprintf(stderr, "error: missing field '%.*s' in initializer of '%.*s'\n",
                        (int)si->fields[i].len, si->fields[i].str,
                        (int)sname.len, sname.str);
                e->error_count++;
                ok = false;
                uint32_t z = add_constant(e, value_nil());
                emit_inst_index(e, OPCODE_CONST, z, line);
            } else {
                emit_expr(e, node->as.struct_lit.field_values.data[vi]);
            }
        }
        (void)ok;
        emit_inst(e, OPCODE_NEW_STRUCT, line);
        sp_set_index(e, e->code_len - 1, (uint32_t)si->field_count);
    } break;

    case NODE_FIELD_ACCESS: {
        Node *obj = node->as.field_access.object;
        /* `Enum.Variant` is a value, not a field read. */
        if (obj && obj->kind == NODE_IDENT) {
            EnumInfo *ei = find_enum(e, obj->as.ident.name);
            if (ei) {
                InternedString variant = node->as.field_access.field;
                if (enum_variant_index(ei, variant) < 0) {
                    fprintf(stderr, "error: enum '%.*s' has no variant '%.*s'\n",
                            (int)ei->name.len, ei->name.str,
                            (int)variant.len, variant.str);
                    e->error_count++;
                }
                uint32_t idx = add_constant(e,
                    value_enum(ei->name.str, variant.str));
                emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
                break;
            }
        }
        emit_expr(e, obj);
        uint32_t idx = add_constant(e, value_string(node->as.field_access.field.str, node->as.field_access.field.len));
        emit_inst_index(e, OPCODE_GET_FIELD, idx, node->loc.line);
    } break;

    case NODE_MATCH: {
        uint32_t line = node->loc.line;
        size_t n_arms = node->as.match_expr.arms.len;
        int32_t base = e->sp;
        /* Exact runtime height at entry (audit §4.7). Pending expression
         * values — a call's receiver — live above the local table, so the
         * declaration-count slots below cannot hold the scrutinee: the store
         * would overwrite the receiver. */
        int32_t rt0 = e->rt;

        /* Snapshot the local table before the hidden local and the arm
         * bindings: the epilogue restores it wholesale. Retracting only
         * the last slot (the old `local_count--`) left every earlier
         * binding name in the table, so a later same-name reference
         * resolved to the dead payload slot (audit §4.3). */
        uint16_t match_lc0 = e->local_count;

        /* Pad past every live cell, then take the next slot: the hidden
         * local lands exactly on the frontier where the scrutinee is about
         * to be pushed, so SET_LOCAL stores it without moving it and without
         * touching the receiver (audit §4.7). */
        pad_locals_to_rt(e, rt0);

        /* The matched value lives in a hidden local; every arm tests against
         * it and the arm body supplies the match's result. */
        int slot = add_local(e, hidden_local(e, "match_val"));
        if (slot < 0) {
            /* add_local already reported the limit; recovery only. */
            break;
        }
        emit_expr(e, node->as.match_expr.target);
        emit_inst_index(e, OPCODE_SET_LOCAL, slot, line);
        /* Every arm is entered at this height: the store landed on the
         * frontier (slot == rt0), so it is net-zero on the frame. */
        int32_t rt_test = e->rt;

        size_t *end_jumps = NULL;
        size_t  end_len = 0, end_cap = 0;
        bool    has_wildcard = false;

        for (size_t i = 0; i < n_arms; i++) {
            Node *pat  = node->as.match_expr.arms.data[i].pattern;
            Node *body = node->as.match_expr.arms.data[i].body;

            /* Builtin/variant arms fall through into a duplicate plain copy
             * of themselves (re-testing there is harmless), so their
             * guard-false edge — which must start at arm-entry height again —
             * is re-targeted past that copy onto the real next arm at the end
             * of the iteration (audit §4.7). */
            size_t arm_stub_jump = 0;

            /* Each arm is entered after the previous arm's body jumped away, so
             * it starts at the height the scrutinee store left behind. The
             * pattern tests are net zero: GET_LOCAL, push the pattern, EQ,
             * JUMP_IF_TRUE. */
            e->sp = base;
            e->rt = rt_test;

            if (pat && pat->kind == NODE_PATTERN_WILDCARD) {
                Node *guard = node->as.match_expr.arms.data[i].guard;
                if (guard) {
                    /* A guarded wildcard is refutable (audit §4.8): only an
                     * unguarded one makes later arms unreachable and
                     * suppresses the MATCH_NONE backstop. Guard-false falls
                     * into the next arm's tests at arm-entry height — a
                     * wildcard extracts no bindings, so no stub is needed. */
                    emit_expr(e, guard);
                    emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
                    size_t guard_false = e->code_len - 1;
                    emit_branch_value(e, body, "match arm", line);
                    emit_value_close(e, rt0, line);
                    emit_inst_offset(e, OPCODE_JUMP, 0, line);
                    patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);
                    e->code[guard_false].arg.offset = (int32_t)(e->code_len - guard_false);
                    continue; /* tests nothing: no plain copy either */
                }
                has_wildcard = true;
                emit_branch_value(e, body, "match arm", line);
                emit_value_close(e, rt0, line);
                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);
                break; /* an unguarded wildcard makes later arms unreachable */
            }

            /* Binding pattern: always matches. Bind the scrutinee to a local
             * and jump directly to the arm body. */
            if (pat && pat->kind == NODE_PATTERN_BIND) {
                int bind_slot = add_local(e, pat->as.pattern_bind.name);
                if (bind_slot < 0) {
                    /* add_local already reported the limit; recovery only. */
                    break;
                }
                emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
                emit_inst_index(e, OPCODE_SET_LOCAL, bind_slot, line);
                uint32_t bind_rt = (uint32_t)e->rt;
                Node *guard = node->as.match_expr.arms.data[i].guard;
                if (guard) {
                    /* A guarded binding is refutable (audit §4.8): the
                     * guard-false edge drops the extracted binding and falls
                     * into the next arm's tests at arm-entry height — the
                     * same reconcile the variant arms do for their payload
                     * bindings (audit §4.7). The drop covers a stale pad
                     * cell too, when a previous arm's slots pushed
                     * local_count past the frontier (audit §4.11). */
                    emit_expr(e, guard);
                    emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
                    size_t guard_false = e->code_len - 1;
                    emit_branch_value(e, body, "match arm", line);
                    emit_value_close(e, rt0, line);
                    emit_inst_offset(e, OPCODE_JUMP, 0, line);
                    patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);
                    e->code[guard_false].arg.offset = (int32_t)(e->code_len - guard_false);
                    uint32_t drop = bind_rt - (uint32_t)rt_test;
                    emit_inst_index(e, OPCODE_POP, drop, line);
                    sp_set_index(e, e->code_len - 1, drop);
                    continue; /* the binding slot reclaims with the match table */
                }
                emit_branch_value(e, body, "match arm", line);
                emit_value_close(e, rt0, line);
                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);
                break; /* an unguarded binding makes later arms unreachable */
            }

            /* Enum variant with payload bindings: check the variant tag, then
             * extract payload fields into binding locals. */
            if (pat && pat->kind == NODE_PATTERN_VARIANT_BIND) {
                size_t *hits = NULL;
                size_t  hit_len = 0, hit_cap = 0;
                emit_pattern_tests(e, pat, slot, line, &hits, &hit_len, &hit_cap);

                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                size_t no_match = e->code_len - 1;

                size_t body_start = e->code_len;
                for (size_t k = 0; k < hit_len; k++) {
                    e->code[hits[k]].arg.offset = (int32_t)(body_start - hits[k]);
                }

                /* Extract payload fields into binding locals. We re-fetch the
                 * enum value from the match local for each field extraction
                 * to avoid stack corruption: SET_LOCAL writes to a fixed stack
                 * slot, which can overwrite the enum data if the binding slot
                 * happens to coincide with the enum value's stack position. */
                size_t bind_count = pat->as.pattern_variant_bind.bindings.len;
                for (size_t b = 0; b < bind_count; b++) {
                    emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
                    emit_inst_index(e, OPCODE_GET_ENUM_FIELD, (uint32_t)b, line);

                    int bind_slot = add_local(e, pat->as.pattern_variant_bind.bindings.data[b]);
                    if (bind_slot < 0) {
                        /* add_local already reported the limit; recovery only. */
                        break;
                    }
                    emit_inst_index(e, OPCODE_SET_LOCAL, bind_slot, line);
                }

                /* Guard: after binding extraction, evaluate the guard. */
                uint32_t bind_rt = (uint32_t)e->rt;
                Node *guard = node->as.match_expr.arms.data[i].guard;
                size_t guard_false_jump = 0;
                bool has_guard = (guard != NULL);
                if (has_guard) {
                    emit_expr(e, guard);
                    emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
                    guard_false_jump = e->code_len - 1;
                }

                emit_branch_value(e, body, "match arm", line);
                emit_value_close(e, rt0, line);
                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);

                /* A failed guard jumps from *after* the bindings were
                 * extracted: drop them on that edge, so the next arm's tests
                 * start at arm-entry height again (audit §4.7). The edge's
                 * final target is patched after the duplicate plain copy,
                 * below. The drop is everything the extraction put above
                 * rt_test, not just bind_count: when a previous arm's slots
                 * pushed local_count past the frontier, each binding lands
                 * one cell higher and SET_LOCAL pads a stale cell below it
                 * (audit §4.11). */
                size_t guard_stub = 0;
                bool has_stub = has_guard && bind_count > 0;
                if (has_stub) {
                    uint32_t drop = bind_rt - (uint32_t)rt_test;
                    guard_stub = e->code_len;
                    emit_inst_index(e, OPCODE_POP, drop, line);
                    sp_set_index(e, e->code_len - 1, drop);
                    emit_inst_offset(e, OPCODE_JUMP, 0, line);
                    arm_stub_jump = e->code_len - 1;
                }

                size_t next_arm = e->code_len;
                e->code[no_match].arg.offset = (int32_t)(next_arm - no_match);
                if (has_guard) {
                    if (has_stub) {
                        e->code[guard_false_jump].arg.offset =
                            (int32_t)(guard_stub - guard_false_jump);
                    } else {
                        e->code[guard_false_jump].arg.offset =
                            (int32_t)(next_arm - guard_false_jump);
                    }
                }
            }

            /* Builtin variant pattern: ok(v), err(e), some(x), none.
             * Check the tag, unwrap, and bind the payload. */
            if (pat && pat->kind == NODE_PATTERN_BUILTIN_VARIANT) {
                size_t *hits = NULL;
                size_t  hit_len = 0, hit_cap = 0;
                emit_pattern_tests(e, pat, slot, line, &hits, &hit_len, &hit_cap);

                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                size_t no_match = e->code_len - 1;

                size_t body_start = e->code_len;
                for (size_t k = 0; k < hit_len; k++) {
                    e->code[hits[k]].arg.offset = (int32_t)(body_start - hits[k]);
                }

                /* Extract payload: unwrap the value and bind to a local. */
                Node *payload = pat->as.pattern_builtin_variant.payload;
                if (payload && payload->kind == NODE_PATTERN_BIND) {
                    emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
                    emit_inst(e, OPCODE_UNWRAP, line);
                    int bind_slot = add_local(e, payload->as.pattern_bind.name);
                    if (bind_slot >= 0) {
                        emit_inst_index(e, OPCODE_SET_LOCAL, bind_slot, line);
                    }
                } else if (payload && payload->kind == NODE_PATTERN_WILDCARD) {
                    /* ok(_) — unwrap and discard */
                    emit_inst_index(e, OPCODE_GET_LOCAL, slot, line);
                    emit_inst(e, OPCODE_UNWRAP, line);
                    emit_inst(e, OPCODE_POP, line);
                }

                Node *guard = node->as.match_expr.arms.data[i].guard;
                uint32_t bind_rt = (uint32_t)e->rt;
                size_t guard_false_jump = 0;
                bool has_guard = (guard != NULL);
                if (has_guard) {
                    emit_expr(e, guard);
                    emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
                    guard_false_jump = e->code_len - 1;
                }

                emit_branch_value(e, body, "match arm", line);
                emit_value_close(e, rt0, line);
                emit_inst_offset(e, OPCODE_JUMP, 0, line);
                patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);

                /* A failed guard jumps from *after* the payload was extracted
                 * into its binding local: drop that cell on the edge so the
                 * next arm's tests start at arm-entry height again (audit
                 * §4.7). The edge's final target is patched after the
                 * duplicate plain copy, below. */
                size_t guard_stub = 0;
                bool has_stub = has_guard && payload && payload->kind == NODE_PATTERN_BIND;
                if (has_stub) {
                    /* Same drop formula as the variant path: everything the
                     * extraction put above rt_test (audit §4.11). */
                    uint32_t drop = bind_rt - (uint32_t)rt_test;
                    guard_stub = e->code_len;
                    emit_inst_index(e, OPCODE_POP, drop, line);
                    sp_set_index(e, e->code_len - 1, drop);
                    emit_inst_offset(e, OPCODE_JUMP, 0, line);
                    arm_stub_jump = e->code_len - 1;
                }

                size_t next_arm = e->code_len;
                e->code[no_match].arg.offset = (int32_t)(next_arm - no_match);
                if (has_guard) {
                    if (has_stub) {
                        e->code[guard_false_jump].arg.offset =
                            (int32_t)(guard_stub - guard_false_jump);
                    } else {
                        e->code[guard_false_jump].arg.offset =
                            (int32_t)(next_arm - guard_false_jump);
                    }
                }
            }

            size_t *hits = NULL;
            size_t  hit_len = 0, hit_cap = 0;
            emit_pattern_tests(e, pat, slot, line, &hits, &hit_len, &hit_cap);

            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            size_t no_match = e->code_len - 1;

            size_t body_start = e->code_len;
            for (size_t k = 0; k < hit_len; k++) {
                e->code[hits[k]].arg.offset = (int32_t)(body_start - hits[k]);
            }

            /* Guard: after pattern match, evaluate the guard expression.
             * If false, jump past the arm body to the next arm. */
            Node *guard = node->as.match_expr.arms.data[i].guard;
            size_t guard_false_jump = 0;
            bool has_guard = (guard != NULL);
            if (has_guard) {
                emit_expr(e, guard);
                emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
                guard_false_jump = e->code_len - 1;
            }

            emit_branch_value(e, body, "match arm", line);
            emit_value_close(e, rt0, line);
            emit_inst_offset(e, OPCODE_JUMP, 0, line);
            patch_push(e, &end_jumps, &end_len, &end_cap, e->code_len - 1);

            /* A failed guard falls into the next arm's tests from
             * arm-entry height: a plain pattern extracts no bindings, so no
             * stub is needed on this edge (audit §4.7). */
            size_t next_arm = e->code_len;
            e->code[no_match].arg.offset = (int32_t)(next_arm - no_match);
            if (has_guard) {
                e->code[guard_false_jump].arg.offset = (int32_t)(next_arm - guard_false_jump);
            }

            /* Re-target the builtin/variant arms' guard-false *stub* past
             * the duplicate plain copy emitted above, onto the real next
             * arm. Only the stub's own JUMP gets this final target: the
             * guard-false edge must keep pointing at the stub, or it skips
             * the POP and the extracted binding cells stay live under the
             * next arm. Re-patching the JIF itself (the old arm_gf_patch)
             * did exactly that — the §4.7 stub was dead code whenever the
             * binding carried a payload (audit §4.11). */
            if (arm_stub_jump)
                e->code[arm_stub_jump].arg.offset = (int32_t)(e->code_len - arm_stub_jump);
        }

        if (!has_wildcard) {
            /* No arm matched. After audit §3.8 the typechecker proves
             * totality for enums/optionals/bools and demands a catch-all
             * for scalars, but Tier-2 optional aliasing (an ok/err value
             * flowing where some/none was expected) can still slip every
             * arm — trap with position instead of yielding a nil that
             * lies under the promised type. Effect +1 keeps the same
             * stack model as the old `CONST nil`; control never reaches
             * past the trap. */
            e->sp = base;
            e->rt = rt0;
            emit_inst(e, OPCODE_MATCH_NONE, line);
        }

        size_t end_target = e->code_len;
        for (size_t k = 0; k < end_len; k++) {
            e->code[end_jumps[k]].arg.offset = (int32_t)(end_target - end_jumps[k]);
        }

        /* The hidden local and the arm bindings are reclaimed by restoring
         * the whole table snapshot, not by dropping one index: slots are
         * live local slots below the result (audit §4.3). */
        e->local_count = match_lc0;
        e->sp = base + 1;
        /* Every arm path closed itself to the entry frontier: the match
         * leaves exactly one cell — its result — above where it started. */
        e->rt = rt0 + 1;
    } break;

    case NODE_RANGE: {
        fprintf(stderr, "error: range expression is only valid as a for-loop iterator\n");
        e->error_count++;
    } break;

    case NODE_BLOCK: {
        uint8_t saved_depth = e->scope_depth;
        e->scope_depth++;
        for (size_t i = 0; i < node->as.block.stmts.len; i++) {
            emit_stmt(e, node->as.block.stmts.data[i]);
        }
        if (node->as.block.last_expr) {
            emit_expr(e, node->as.block.last_expr);
        }
        pop_scope(e);
        e->scope_depth = saved_depth;
    } break;

    case NODE_IF: {
        uint32_t line2 = node->loc.line;
        int32_t base = e->sp;
        /* Exact runtime height at entry (audit §4.7): branch `let`s live in
         * hidden locals just like the match's scrutinee, so they need the
         * same frontier treatment to stay clear of a pending receiver. */
        int32_t rt0 = e->rt;
        uint16_t if_lc0 = e->local_count;
        pad_locals_to_rt(e, rt0);
        emit_expr(e, node->as.if_expr.cond);
        emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line2);
        size_t patch_false = e->code_len - 1;
        emit_branch_value(e, node->as.if_expr.then_block, "if", line2);
        emit_value_close(e, rt0, line2);
        emit_inst_offset(e, OPCODE_JUMP, 0, line2);
        size_t patch_over = e->code_len - 1;
        e->code[patch_false].arg.offset = (int32_t)(e->code_len - patch_false);
        /* The else arm is entered after JUMP_IF_FALSE popped the condition, so
         * it starts at the height the then arm did. Both arms must then agree,
         * which emit_branch_value enforces. */
        e->sp = base;
        e->rt = rt0;
        if (node->as.if_expr.else_block) {
            emit_branch_value(e, node->as.if_expr.else_block, "else", line2);
        } else {
            uint32_t z = add_constant(e, value_nil());
            emit_inst_index(e, OPCODE_CONST, z, line2);
        }
        emit_value_close(e, rt0, line2);
        e->code[patch_over].arg.offset = (int32_t)(e->code_len - patch_over);
        e->sp = base + 1;
        e->rt = rt0 + 1;
        /* Reclaim the pad dummies; the branch locals were already popped by
         * their blocks. */
        e->local_count = if_lc0;
    } break;

    case NODE_WHILE: {
        uint32_t line = node->loc.line;
        int32_t entry_rt = e->rt;
        size_t loop_start = e->code_len;
        LoopPatch *lp = loop_enter(e, node->loc);
        if (lp) {
            lp->continue_target = loop_start;
            lp->head_rt = e->rt;
            lp->continue_rt = e->rt;
        }
        emit_expr(e, node->as.while_expr.cond);
        emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
        size_t patch_exit = e->code_len - 1;
        emit_loop_body(e, node->as.while_expr.body);
        emit_back_edge_reconcile(e, lp, line);
        emit_inst_offset(e, OPCODE_JUMP,
            (int32_t)((int64_t)loop_start - (int64_t)e->code_len), line);
        size_t join = loop_leave(e, lp);
        /* The natural exit skips the break reconcile stubs. */
        e->code[patch_exit].arg.offset = (int32_t)(join - patch_exit);
        /* Every exit path (natural, break, zero iterations) lands here. */
        emit_loop_exit_ensure(e, entry_rt, line);
    } break;

    case NODE_FOR: {
        uint32_t line = node->loc.line;
        int32_t entry_rt = e->rt;
        Node *iter = node->as.for_expr.iter;
        uint8_t saved_depth = e->scope_depth;
        e->scope_depth++;

        int slot_idx = add_local(e, hidden_local(e, "for_i"));
        size_t loop_start;
        size_t patch_exit;
        LoopPatch *lp;
        int var_slot;

        if (iter && iter->kind == NODE_RANGE) {
            /* for i in start..end  /  start..=end */
            int slot_end = add_local(e, hidden_local(e, "for_end"));

            if (iter->as.range.start) {
                emit_expr(e, iter->as.range.start);
            } else {
                uint32_t z = add_constant(e, value_int(0));
                emit_inst_index(e, OPCODE_CONST, z, line);
            }
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_idx, line);

            if (iter->as.range.end) {
                emit_expr(e, iter->as.range.end);
            } else {
                e->error_count++;
                fprintf(stderr, "error: open-ended range is not supported in Astra-0\n");
                uint32_t z = add_constant(e, value_int(0));
                emit_inst_index(e, OPCODE_CONST, z, line);
            }
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_end, line);

            loop_start = e->code_len;
            lp = loop_enter(e, node->loc);
            if (lp) lp->head_rt = e->rt;

            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_end, line);
            emit_inst(e, iter->as.range.inclusive ? OPCODE_LE : OPCODE_LT, line);
            emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
            patch_exit = e->code_len - 1;

            var_slot = add_local(e, node->as.for_expr.var);
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            emit_inst_index(e, OPCODE_SET_LOCAL, var_slot, line);

            emit_loop_body(e, node->as.for_expr.body);

            if (lp) {
                lp->continue_target = e->code_len;
                lp->continue_rt = e->rt;
            }
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            uint32_t one = add_constant(e, value_int(1));
            emit_inst_index(e, OPCODE_CONST, one, line);
            emit_inst(e, OPCODE_ADD, line);
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_idx, line);
        } else {
            /* for x in array */
            int slot_arr = add_local(e, hidden_local(e, "for_arr"));

            emit_expr(e, iter);
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_arr, line);
            uint32_t z = add_constant(e, value_int(0));
            emit_inst_index(e, OPCODE_CONST, z, line);
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_idx, line);

            loop_start = e->code_len;
            lp = loop_enter(e, node->loc);
            if (lp) lp->head_rt = e->rt;

            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_arr, line);
            emit_inst(e, OPCODE_LEN, line);
            emit_inst(e, OPCODE_LT, line);
            emit_inst_offset(e, OPCODE_JUMP_IF_FALSE, 0, line);
            patch_exit = e->code_len - 1;

            var_slot = add_local(e, node->as.for_expr.var);
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_arr, line);
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            emit_inst(e, OPCODE_INDEX, line);
            emit_inst_index(e, OPCODE_SET_LOCAL, var_slot, line);

            emit_loop_body(e, node->as.for_expr.body);

            if (lp) {
                lp->continue_target = e->code_len;
                lp->continue_rt = e->rt;
            }
            emit_inst_index(e, OPCODE_GET_LOCAL, slot_idx, line);
            uint32_t one = add_constant(e, value_int(1));
            emit_inst_index(e, OPCODE_CONST, one, line);
            emit_inst(e, OPCODE_ADD, line);
            emit_inst_index(e, OPCODE_SET_LOCAL, slot_idx, line);
        }

        emit_back_edge_reconcile(e, lp, line);
        emit_inst_offset(e, OPCODE_JUMP,
            (int32_t)((int64_t)loop_start - (int64_t)e->code_len), line);
        size_t join = loop_leave(e, lp);
        /* The natural exit skips the break reconcile stubs. */
        e->code[patch_exit].arg.offset = (int32_t)(join - patch_exit);
        /* Every exit path (natural, break, zero iterations) lands here. */
        emit_loop_exit_ensure(e, entry_rt, line);

        pop_scope(e);
        e->scope_depth = saved_depth;
    } break;

    case NODE_ASSIGN: {
        /* Assignment is an expression: it yields the assigned value so it can
         * safely be the tail of a block. The target is an LValue
         * (`Identifier | LValue "." Identifier | LValue "[" Expression"]"`);
         * plain identifiers store into the binding, anything else stores
         * through the binding into the aggregate it names. */
        uint32_t line = node->loc.line;
        Node *target = node->as.assign.target;
        if (!target) {
            fprintf(stderr, "error: assignment without a target\n");
            e->error_count++;
            break;
        }
        if (target->kind == NODE_IDENT) {
            emit_expr(e, node->as.assign.value);
            InternedString name = target->as.ident.name;
            int slot = find_local(e, name);
            if (slot >= 0) {
                emit_inst_index(e, OPCODE_SET_LOCAL, (uint32_t)slot, line);
                emit_inst_index(e, OPCODE_GET_LOCAL, (uint32_t)slot, line);
            } else if (find_capture(e, name) >= 0) {
                /* Closures capture by value (ARCHITECTURE.md §30.5): there is
                 * no cell to store into, and writing only the local copy would
                 * silently diverge from the enclosing frame. Refuse at compile
                 * time instead. */
                fprintf(stderr,
                        "%s:%u: error: cannot assign to captured variable '%.*s' "
                        "(closures capture by value)\n",
                        node->loc.filename ? node->loc.filename : "?", line,
                        (int)name.len, name.str);
                e->error_count++;
            } else {
                uint32_t idx = add_constant(e, value_string(name.str, name.len));
                emit_inst_index(e, OPCODE_SET_GLOBAL, idx, line);
                emit_inst_index(e, OPCODE_GET_GLOBAL, idx, line);
            }
        } else if (target->kind == NODE_INDEX || target->kind == NODE_FIELD_ACCESS) {
            /* The chain may be deeper than one link (`xs[i].f = v`), so emit
             * the read of everything above the *last* link, reusing emit_expr:
             * that keeps one path for how a node reads, instead of a second
             * emitter that can drift from it. */
            Node *inner = target->kind == NODE_INDEX
                ? target->as.index.object
                : target->as.field_access.object;
            emit_expr(e, inner);                       /* aggregate handle */
            Node leaf = *target;                       /* detached last link */
            if (target->kind == NODE_INDEX) {
                leaf.as.index.object = NULL;
            } else {
                leaf.as.field_access.object = NULL;
            }
            emit_assign_into(e, &leaf, node->as.assign.value, line);
        } else {
            fprintf(stderr, "error: invalid assignment target\n");
            e->error_count++;
        }
    } break;

    case NODE_RETURN: {
        if (node->as.return_expr.value) {
            emit_expr(e, node->as.return_expr.value);
        } else {
            uint32_t idx = add_constant(e, value_nil());
            emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
        }
        emit_inst(e, OPCODE_RET, node->loc.line);
    } break;

    case NODE_BREAK: {
        if (e->loop_depth == 0) {
            fprintf(stderr, "%s:%u:%u: error: 'break' used outside of a loop\n",
                    node->loc.filename ? node->loc.filename : "?",
                    node->loc.line, node->loc.column);
            e->error_count++;
            break;
        }
        emit_inst_offset(e, OPCODE_JUMP, 0, node->loc.line);
        LoopPatch *lp = &e->loops[e->loop_depth - 1];
        /* Stash this break's model height in the still-unused offset:
         * loop_leave needs to know how far this path sits above the exit
         * height, to drop any cells whose close the jump skips (audit §4.7). */
        e->code[e->code_len - 1].arg.offset = e->rt;
        patch_push(e, &lp->breaks, &lp->break_len, &lp->break_cap, e->code_len - 1);
    } break;

    case NODE_CONTINUE: {
        if (e->loop_depth == 0) {
            fprintf(stderr, "%s:%u:%u: error: 'continue' used outside of a loop\n",
                    node->loc.filename ? node->loc.filename : "?",
                    node->loc.line, node->loc.column);
            e->error_count++;
            break;
        }
        emit_inst_offset(e, OPCODE_JUMP, 0, node->loc.line);
        LoopPatch *lp = &e->loops[e->loop_depth - 1];
        /* Stash this continue's model height in the still-unused offset:
         * loop_leave reconciles the path to the height the continue target
         * runs at (audit §4.10), like NODE_BREAK does for the exit. */
        e->code[e->code_len - 1].arg.offset = e->rt;
        patch_push(e, &lp->conts, &lp->cont_len, &lp->cont_cap, e->code_len - 1);
    } break;

    case NODE_SOME_EXPR: {
        emit_expr(e, node->as.some_expr.value);
        emit_inst(e, OPCODE_WRAP_SOME, node->loc.line);
    } break;

    case NODE_NONE_EXPR: {
        uint32_t idx = add_constant(e, value_nil());
        emit_inst_index(e, OPCODE_CONST, idx, node->loc.line);
    } break;

    case NODE_OK_EXPR: {
        emit_expr(e, node->as.ok_expr.value);
        emit_inst(e, OPCODE_WRAP_OK, node->loc.line);
    } break;

    case NODE_ERR_EXPR: {
        emit_expr(e, node->as.err_expr.value);
        emit_inst(e, OPCODE_WRAP_ERR, node->loc.line);
    } break;

    case NODE_TRY_EXPR: {
        emit_expr(e, node->as.try_expr.inner);
        emit_inst(e, OPCODE_TRY_UNWRAP, node->loc.line);
    } break;

    case NODE_LAMBDA: {
        uint32_t line = node->loc.line;

        /* Free-variable analysis against the *enclosing* frame: the names it
         * yields become this lambda's env, pushed at the creation site before
         * OPCODE_CLOSURE clones the template around them (capture-by-value,
         * ARCHITECTURE.md §30.5). */
        FreeVars fv = {0};
        fv.e = e;
        fv_push_scope(&fv);
        for (size_t i = 0; i < node->as.lambda.params.len; i++) {
            fv_bind(&fv, node->as.lambda.params.data[i]);
        }
        fv_walk(&fv, node->as.lambda.body);
        fv_pop_scope(&fv);
        if (fv.overflow) {
            fprintf(stderr, "error: too many captured variables (max 255)\n");
            e->error_count++;
        }

        /* Push each captured value in env order. A name from the enclosing
         * function is a local slot; one the enclosing lambda itself captured
         * is read from *its* env — we are still emitting the outer frame, so
         * both resolve through the outer frame's tables. */
        for (int i = 0; i < fv.cap_count; i++) {
            int slot = find_local(e, fv.caps[i].name);
            if (slot >= 0) {
                emit_inst_index(e, OPCODE_GET_LOCAL, (uint32_t)slot, line);
            } else {
                int cap = find_capture(e, fv.caps[i].name);
                if (cap >= 0) {
                    emit_inst_index(e, OPCODE_GET_CAPTURE, (uint32_t)cap, line);
                } else {
                    /* Analysis and emission must agree; a miss here would
                     * build an env with the wrong layout. */
                    fprintf(stderr, "%s:%u: error: internal: capture '%.*s' "
                            "unresolved at creation site\n",
                            node->loc.filename ? node->loc.filename : "?", line,
                            (int)fv.caps[i].name.len, fv.caps[i].name.str);
                    e->error_count++;
                    uint32_t z = add_constant(e, value_nil());
                    emit_inst_index(e, OPCODE_CONST, z, line);
                }
            }
        }

        FnObj *fn = arena_alloc_zero(e->arena, sizeof(FnObj), _Alignof(FnObj));
        if (!fn) return;

        Instruction *saved_code = e->code;
        size_t saved_len = e->code_len;
        Value *saved_consts = e->constants;
        size_t saved_clen = e->const_len;
        uint32_t *saved_str_slots = e->str_const_slots;
        size_t saved_str_cap = e->str_const_cap;
        size_t saved_str_count = e->str_const_count;
        uint16_t saved_local_count = e->local_count;
        uint8_t saved_scope_depth = e->scope_depth;
        int32_t saved_sp = e->sp;
        int32_t saved_rt = e->rt;
        uint16_t saved_capture_count = e->capture_count;

        /* Save the local slots we're about to overwrite (indices 0..N-1) */
        Local saved_locals[EMITTER_MAX_LOCALS];
        for (uint16_t i = 0; i < saved_local_count && i < EMITTER_MAX_LOCALS; i++) {
            saved_locals[i] = e->locals[i];
        }
        Capture saved_captures[EMITTER_MAX_LOCALS];
        for (uint16_t i = 0; i < saved_capture_count && i < EMITTER_MAX_LOCALS; i++) {
            saved_captures[i] = e->captures[i];
        }

        e->code = NULL;
        e->code_len = 0;
        e->code_cap = 0;
        e->constants = NULL;
        e->const_len = 0;
        e->const_cap = 0;
        e->str_const_slots = NULL;
        e->str_const_cap = 0;
        e->str_const_count = 0;
        e->scope_depth = 1;
        e->local_count = 0;
        e->sp = 0;
        /* Inside the body, free names resolve through this lambda's captures
         * (GET_CAPTURE), not the enclosing frame's. */
        e->capture_count = (uint16_t)fv.cap_count;
        for (int i = 0; i < fv.cap_count; i++) {
            e->captures[i] = fv.caps[i];
        }

        add_local(e, hidden_local(e, "ret"));

        fn->param_count = (uint8_t)node->as.lambda.params.len;
        for (size_t i = 0; i < fn->param_count; i++) {
            add_local(e, node->as.lambda.params.data[i]);
        }
        /* The callee sits at slot 0 and the caller pushed the arguments
         * contiguously after it: the body starts with exactly local_count
         * cells on the frame (audit §4.7). */
        e->rt = (int32_t)e->local_count;

        bool body_is_block = node->as.lambda.body &&
                             node->as.lambda.body->kind == NODE_BLOCK;
        bool implicit_return = body_is_block &&
            node->as.lambda.body->as.block.last_expr != NULL;

        if (node->as.lambda.body) {
            emit_expr(e, node->as.lambda.body);
        }

        if (e->code_len == 0 || e->code[e->code_len - 1].op != OPCODE_RET) {
            if (!implicit_return) {
                uint32_t nil_idx = add_constant(e, value_nil());
                emit_inst_index(e, OPCODE_CONST, nil_idx, line);
            }
            emit_inst(e, OPCODE_RET, line);
        }

        if (e->sp != 0) {
            fprintf(stderr, "%s:%u: error: internal: lambda leaves %d "
                            "value(s) on the stack at return\n",
                    node->loc.filename ? node->loc.filename : "?", node->loc.line,
                    (int)e->sp);
            e->error_count++;
        }

        fn->local_count = e->local_count;
        fn->code     = e->code;
        fn->code_len = e->code_len;
        fn->constants     = e->constants;
        fn->const_len     = e->const_len;

        e->code = saved_code;
        e->code_len = saved_len;
        e->code_cap = saved_len;
        e->constants = saved_consts;
        e->const_len = saved_clen;
        e->const_cap = saved_clen;
        e->str_const_slots = saved_str_slots;
        e->str_const_cap = saved_str_cap;
        e->str_const_count = saved_str_count;
        e->local_count = saved_local_count;
        e->scope_depth = saved_scope_depth;
        e->sp = saved_sp;
        e->rt = saved_rt;
        e->capture_count = saved_capture_count;

        /* Restore the local slots we overwrote */
        for (uint16_t i = 0; i < saved_local_count && i < EMITTER_MAX_LOCALS; i++) {
            e->locals[i] = saved_locals[i];
        }
        for (uint16_t i = 0; i < saved_capture_count && i < EMITTER_MAX_LOCALS; i++) {
            e->captures[i] = saved_captures[i];
        }

        /* The captured values are already on the stack (pushed above, in the
         * enclosing frame); CLOSURE pops them and pushes the finished closure,
         * which is the lambda expression's one value. */
        uint32_t fn_idx = add_constant(e, value_fn(fn));
        emit_inst_index(e, OPCODE_CLOSURE,
                        (fn_idx << 8) | (uint32_t)(uint8_t)fv.cap_count, line);
    } break;

    default:
        break;
    }

    sp_check(e, node, sp_before, node_value_effect(node), "expression");
}

/* -----------------------------------------------------------
 * Statement emitter
 * ----------------------------------------------------------- */

static void emit_stmt(Emitter *e, Node *node) {
    if (!node) return;

    int32_t sp_before = e->sp;

    switch (node->kind) {
    case NODE_FN_DECL: {
        /* A generic source declaration never reaches codegen: every call
         * targets a materialized instance wrapper instead (Phase 2.4 step
         * 2b), so the shared body is emitted once per instance and once
         * here would only register an unused global. */
        if (node->as.fn_decl.generics.len > 0) break;
        uint32_t line = node->loc.line;
        FnObj *fn = arena_alloc_zero(e->arena, sizeof(FnObj), _Alignof(FnObj));
        if (!fn) return;

        Instruction *saved_code = e->code;
        size_t saved_len = e->code_len;
        Value *saved_consts = e->constants;
        size_t saved_clen = e->const_len;
        uint32_t *saved_str_slots = e->str_const_slots;
        size_t saved_str_cap = e->str_const_cap;
        size_t saved_str_count = e->str_const_count;
        uint16_t saved_local_count = e->local_count;
        uint8_t saved_scope_depth = e->scope_depth;
        int32_t saved_sp = e->sp;
        int32_t saved_rt = e->rt;
        uint16_t saved_capture_count = e->capture_count;

        e->code = NULL;
        e->code_len = 0;
        e->code_cap = 0;
        e->constants = NULL;
        e->const_len = 0;
        e->const_cap = 0;
        e->str_const_slots = NULL;
        e->str_const_cap = 0;
        e->str_const_count = 0;
        e->scope_depth = 1;
        e->local_count = 0;
        e->sp = 0;   /* the callee starts with an empty frame of its own */
        /* Named functions do not capture: inside their body even the enclosing
         * lambda's captured names must resolve as globals (the callee in slot
         * 0 has no env), so the capture table starts empty here. */
        e->capture_count = 0;

        /* Reserve slot 0 for the callee/return value: the VM reuses the
         * function-value slot as the return-value slot, so parameters must
         * start at slot 1. */
        add_local(e, hidden_local(e, "ret"));

        fn->param_count = (uint8_t)node->as.fn_decl.params.len;
        for (size_t i = 0; i < fn->param_count; i++) {
            add_local(e, node->as.fn_decl.params.data[i]);
        }
        /* The callee sits at slot 0 and the caller pushed the arguments
         * contiguously after it: the body starts with exactly local_count
         * cells on the frame (audit §4.7). */
        e->rt = (int32_t)e->local_count;

        /* A block ending in a tail expression already left that value on the
         * stack, so it becomes the return value: this is the Rust-style
         * implicit tail return of research/001 §4.2. Without this the body's
         * value was thrown away and the function returned nil. */
        bool body_is_block = node->as.fn_decl.body &&
                             node->as.fn_decl.body->kind == NODE_BLOCK;
        bool implicit_return = body_is_block &&
            node->as.fn_decl.body->as.block.last_expr != NULL;

        /* Phase 2.4 step 2b: while emitting an instance wrapper's body the
         * recorded callee idents resolve to the mangled globals — the same
         * body node is emitted once per instance with a different name at
         * each shared call site. */
        GenericInstance *saved_inst = e->current_instance;
        for (size_t i = 0; i < e->instance_count; i++) {
            if (e->instances[i].wrapper == node) {
                e->current_instance = &e->instances[i];
                break;
            }
        }

        if (node->as.fn_decl.body) {
            emit_expr(e, node->as.fn_decl.body);
        }

        e->current_instance = saved_inst;

        if (e->code_len == 0 || e->code[e->code_len - 1].op != OPCODE_RET) {
            if (!implicit_return) {
                uint32_t nil_idx = add_constant(e, value_nil());
                emit_inst_index(e, OPCODE_CONST, nil_idx, line);
            }
            emit_inst(e, OPCODE_RET, line);
        }

        /* RET hands exactly one value back to the caller, so a function frame
         * must be empty at that point. Leaving something behind means some
         * path inside the body unbalanced the stack — which is how the missing
         * implicit return used to pass unnoticed. */
        if (e->sp != 0) {
            fprintf(stderr, "%s:%u: error: internal: function '%.*s' leaves %d "
                            "value(s) on the stack at return\n",
                    node->loc.filename ? node->loc.filename : "?", node->loc.line,
                    (int)node->as.fn_decl.name.len, node->as.fn_decl.name.str,
                    (int)e->sp);
            e->error_count++;
        }

        fn->local_count = e->local_count;
        fn->code     = e->code;
        fn->code_len = e->code_len;
        fn->constants     = e->constants;
        fn->const_len     = e->const_len;

        e->code = saved_code;
        e->code_len = saved_len;
        e->code_cap = saved_len;
        e->constants = saved_consts;
        e->const_len = saved_clen;
        e->const_cap = saved_clen;
        e->str_const_slots = saved_str_slots;
        e->str_const_cap = saved_str_cap;
        e->str_const_count = saved_str_count;
        e->local_count = saved_local_count;
        e->scope_depth = saved_scope_depth;
        e->sp = saved_sp;
        e->rt = saved_rt;
        e->capture_count = saved_capture_count;

        /* Top-level functions become globals so any function can call them
         * (function frames reset their local table). */
        uint32_t fn_idx = add_constant(e, value_fn(fn));
        uint32_t name_idx = add_constant(e, value_string(node->as.fn_decl.name.str, node->as.fn_decl.name.len));
        if (e->scope_depth == 0) {
            emit_inst_index(e, OPCODE_CONST, fn_idx, line);
            emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
        } else {
            int slot = add_local(e, node->as.fn_decl.name);
            if (slot >= 0) {
                emit_inst_index(e, OPCODE_CONST, fn_idx, line);
                emit_inst_index(e, OPCODE_SET_LOCAL, slot, line);
            } else {
                emit_inst_index(e, OPCODE_CONST, fn_idx, line);
                emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
            }
        }
    } break;

    case NODE_VAR_DECL: {
        uint32_t line = node->loc.line;
        if (node->as.var_decl.value) {
            emit_expr(e, node->as.var_decl.value);
        } else {
            uint32_t idx = add_constant(e, value_nil());
            emit_inst_index(e, OPCODE_CONST, idx, line);
        }
        if (e->scope_depth == 0) {
            /* Module-level bindings are globals, visible from every function. */
            uint32_t name_idx = add_constant(e, value_string(node->as.var_decl.name.str, node->as.var_decl.name.len));
            emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
        } else {
            int slot = add_local(e, node->as.var_decl.name);
            if (slot < 0) {
                uint32_t name_idx = add_constant(e, value_string(node->as.var_decl.name.str, node->as.var_decl.name.len));
                emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
            } else {
                emit_inst_index(e, OPCODE_SET_LOCAL, slot, line);
            }
        }
    } break;

    case NODE_CONST_DECL: {
        uint32_t line = node->loc.line;
        if (node->as.const_decl.value) {
            emit_expr(e, node->as.const_decl.value);
        } else {
            uint32_t idx = add_constant(e, value_nil());
            emit_inst_index(e, OPCODE_CONST, idx, line);
        }
        if (e->scope_depth == 0) {
            uint32_t name_idx = add_constant(e, value_string(node->as.const_decl.name.str, node->as.const_decl.name.len));
            emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
        } else {
            int slot = add_local(e, node->as.const_decl.name);
            if (slot < 0) {
                uint32_t name_idx = add_constant(e, value_string(node->as.const_decl.name.str, node->as.const_decl.name.len));
                emit_inst_index(e, OPCODE_SET_GLOBAL, name_idx, line);
            } else {
                /* Without this store a `const` declared inside a function left
                 * its value on the stack, unbalancing every following
                 * statement. */
                emit_inst_index(e, OPCODE_SET_LOCAL, slot, line);
            }
        }
    } break;

    case NODE_STRUCT_DECL:
    case NODE_ENUM_DECL:
    case NODE_TYPE_ALIAS:
    case NODE_USE:
    case NODE_IMPORT:
    case NODE_FROM:
    case NODE_IMPORT_ITEM:
    case NODE_TRAIT:
        break;

    /* Methods compile as ordinary top-level function globals under their
     * mangled `Type.method` names (the checker rewrote fn_decl.name), so an
     * impl emits its items through the normal statement path. */
    case NODE_IMPL: {
        if (node->as.impl_decl.generics.len > 0) break; /* inert (Phase 2.4 step 1) */
        for (size_t i = 0; i < node->as.impl_decl.items.len; i++) {
            emit_stmt(e, node->as.impl_decl.items.data[i]);
        }
    } break;

    case NODE_MODULE: {
        /* Module items are statements, so they go through emit_stmt — the one
         * place that pops an expression's value and asserts stack neutrality.
         * The former emit_node() dispatcher sent expression items straight to
         * emit_expr, which left their value on the stack: every module-level
         * `print(...)`, bare expression, `if` or assignment then failed with a
         * bogus "internal: stack imbalance in statement Module". */
        for (size_t i = 0; i < node->as.module.items.len; i++) {
            emit_stmt(e, node->as.module.items.data[i]);
        }
    } break;

    /* Block statements discard their tail value (if any). */
    case NODE_BLOCK: {
        bool has_tail = node->as.block.last_expr != NULL;
        emit_expr(e, node);
        if (has_tail) {
            emit_inst(e, OPCODE_POP, node->loc.line);
            e->code[e->code_len - 1].arg.index = 1;
        }
    } break;

    /* Statements that produce no value on the stack. */
    case NODE_WHILE:
    case NODE_FOR:
    case NODE_RETURN:
    case NODE_BREAK:
    case NODE_CONTINUE:
        emit_expr(e, node);
        break;

    default: {
        emit_expr(e, node);
        /* Pop unused expression result from statement context */
        if (node_value_effect(node) != 0) {
            emit_inst(e, OPCODE_POP, node->loc.line);
            sp_set_index(e, e->code_len - 1, 1);
        }
    } break;
    }

    /* A statement is stack neutral by definition. */
    sp_check(e, node, sp_before, 0, "statement");
}

/* -----------------------------------------------------------
 * Public API
 * ----------------------------------------------------------- */

Emitter *emitter_create(Arena *arena, StringTable *strings) {
    Emitter *e = arena_alloc_zero(arena, sizeof(Emitter), _Alignof(Emitter));
    if (!e) return NULL;
    e->arena   = arena;
    e->strings = strings;
    return e;
}

void emitter_set_instances(Emitter *e, GenericInstance *instances, size_t count) {
    if (!e) return;
    e->instances = instances;
    e->instance_count = count;
}

void emitter_emit(Emitter *e, Node *module) {
    if (!e || !module) return;
    /* The module node's SrcLoc comes straight from the lexer, filename
     * included: adopting it here gives every report that has *no* node to
     * point at (`too many locals`) the same `file: error: …` first line the
     * zig emitter prints (audit §6.3). Deriving it from the tree instead of
     * threading it through `emitter_create` keeps the constructor — and its
     * three callers (driver, the --emit-c path, the fuzzer) — untouched. */
    if (!e->filename) e->filename = module->loc.filename;
    register_types(e, module);
    emit_stmt(e, module);

    /* If the module defines main(), call it. Top-level functions live in the
     * globals table, so a name lookup is enough. */
    InternedString main_name = string_intern_cstr(e->strings, "main");
    for (size_t i = 0; i < module->as.module.items.len; i++) {
        Node *item = module->as.module.items.data[i];
        if (item->kind == NODE_FN_DECL && item->as.fn_decl.generics.len == 0 &&
            string_eq(item->as.fn_decl.name, main_name)) {
            uint32_t name_idx = add_constant(e, value_string(main_name.str, main_name.len));
            emit_inst_index(e, OPCODE_GET_GLOBAL, name_idx, item->loc.line);
            emit_inst(e, OPCODE_CALL, item->loc.line);
            e->code[e->code_len - 1].arg.arg_count = 0;
            break;
        }
    }

    emit_inst(e, OPCODE_HALT, 0);
}

void emitter_destroy(Emitter *e) {
    (void)e;
}

const Instruction *emitter_get_code(Emitter *e, size_t *out_len) {
    if (!e) {
        if (out_len) *out_len = 0;
        return NULL;
    }
    if (out_len) *out_len = e->code_len;
    return e->code;
}

const Value *emitter_get_constants(Emitter *e, size_t *out_len) {
    if (!e) {
        if (out_len) *out_len = 0;
        return NULL;
    }
    if (out_len) *out_len = e->const_len;
    return e->constants;
}

int emitter_error_count(Emitter *e) {
    return e ? e->error_count : 0;
}
