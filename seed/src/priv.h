#ifndef ASTRA_PRIV_H
#define ASTRA_PRIV_H

#include "astra/astra.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define BLOCK_SIZE_DEFAULT (64 * 1024)

/* -----------------------------------------------------------
 * Arena (private)
 * ----------------------------------------------------------- */

typedef struct Block {
    struct Block *next;
    size_t        capacity;
    size_t        used;
    uint8_t       data[];
} Block;

struct Arena {
    Block *head;
    size_t block_size;
};

/* -----------------------------------------------------------
 * StringTable (private)
 * ----------------------------------------------------------- */

struct StringTable {
    Arena          *arena;
    InternedString *entries;
    size_t          capacity;
    size_t          count;
    uint32_t        hash_seed;   /* per-process nonce (M7) */
};

/* -----------------------------------------------------------
 * Lexer (private)
 * ----------------------------------------------------------- */

struct Lexer {
    const char   *filename;
    const char   *source;
    size_t        source_len;
    size_t        pos;
    uint32_t      line;
    uint32_t      column;
    StringTable  *strings;
    Arena        *arena;
    Token         cached;
    bool          has_cached;
    /* `>>` inside a generic context (`Vec<Vec<i32>>`) must lex as two `>`
     * closers, not as a shift. The parser bumps gt_depth while it consumes a
     * `<...>` list; a SHR scanned at depth > 0 emits the first `>` and parks
     * the second one in owed_gt for the next call (Phase 2.4 step 3a). */
    unsigned      gt_depth;
    bool          owed_gt;
    uint32_t      owed_line;
    uint32_t      owed_col;
    uint32_t      owed_off;
};

/* -----------------------------------------------------------
 * Emitter (private)
 * ----------------------------------------------------------- */

#define EMITTER_MAX_LOCALS 256
/* Downstream recursion budget for emit_expr (A4): the parser accepts 256
 * nesting levels, but 240 already overflowed the emitter stack under ASan. */
#define EMITTER_MAX_EMIT_DEPTH 128
#define EMITTER_MAX_CODE   (1024 * 1024)
#define EMITTER_MAX_CONSTS (1024 * 1024)
#define EMITTER_MAX_STRUCTS 128
#define EMITTER_MAX_ENUMS   128
#define EMITTER_MAX_VARIANTS 512
#define EMITTER_MAX_FNS     512

/* Compile-time view of a struct declaration, used to emit literals and
 * resolve field access. */
typedef struct {
    InternedString  name;
    InternedString *fields;
    size_t          field_count;
    const StructDef *def;
} StructInfo;

/* Compile-time view of an enum declaration, used to resolve `Enum.Variant`
 * and to lower data-carrying variant construction. `payloads` is parallel to
 * `variants`: field_names[i][j] == NULL marks an unnamed field j. */
typedef struct {
    InternedString  name;
    InternedString *variants;
    const char   ***field_names;
    uint32_t       *field_counts;
    size_t          variant_count;
} EnumInfo;

typedef struct {
    InternedString name;
    uint8_t        slot;
    uint8_t        depth;
} Local;

/* One entry of a function's capture list (its closure env). `index` is the
 * position in the env array, i.e. the operand of GET_CAPTURE inside the body
 * and the order in which the creation site pushes the values. */
typedef struct {
    InternedString name;
    uint8_t        index;
} Capture;

/* Top-level function names, so the emitter can apply the same
 * "the function wins" tie-break the checker applies when a variant name
 * collides with a function name in a call position. */
typedef struct {
    InternedString name;
} FnName;

/* Pending jump sites for the enclosing loop, patched once the loop
 * body finishes and the exit / continue targets are known. */
#define EMITTER_MAX_LOOP_DEPTH 32

typedef struct {
    size_t *breaks;
    size_t  break_len;
    size_t  break_cap;
    size_t *conts;
    size_t  cont_len;
    size_t  cont_cap;
    size_t  continue_target;
    /* Model height at the loop head (audit §4.10): the back-edge drains the
     * body's declaration cells to it, so every iteration enters the head at
     * the height the emitted code assumes. */
    int32_t head_rt;
    /* Model height the continue target runs at (the head for `while`, the
     * increment for `for`): each `continue` path is reconciled to it. */
    int32_t continue_rt;
} LoopPatch;

struct Emitter {
    Arena        *arena;
    StringTable  *strings;
    /* Source file being emitted: the reports that have no node to point at
     * (`too many locals`) still name the file, matching the zig emitter's
     * `file: error: …` shape (audit §6.3). */
    const char   *filename;

    Instruction  *code;
    size_t         code_len;
    size_t         code_cap;

    Value        *constants;
    size_t         const_len;
    size_t         const_cap;

    /* String-constant index (M8): open-addressed map from string content to
     * the constant index. Avoids the O(n^2) pool scan for every global ref. */
    uint32_t      *str_const_slots;
    size_t         str_const_cap;
    size_t         str_const_count;

    Local          locals[EMITTER_MAX_LOCALS];
    uint16_t       local_count;
    uint8_t        scope_depth;

    /* Captures of the function/lambda currently being emitted: names free in
     * its body that resolve to the enclosing frame's locals (or captures).
     * Saved/restored around nested-lambda emission exactly like `locals`. */
    Capture        captures[EMITTER_MAX_LOCALS];
    uint16_t       capture_count;

    LoopPatch      loops[EMITTER_MAX_LOOP_DEPTH];
    int            loop_depth;
    int            emit_depth;
    bool           emit_depth_reported;

    StructInfo     structs[EMITTER_MAX_STRUCTS];
    size_t         struct_count;

    EnumInfo       enums[EMITTER_MAX_ENUMS];
    size_t         enum_count;

    /* Flat variant -> enum index for resolving bare-name constructions
     * (`Paso(x)`). Only data-carrying variants are registered. */
    struct { InternedString variant; size_t enum_idx; } variant_index[EMITTER_MAX_VARIANTS];
    size_t          variant_index_count;

    /* Top-level function names (the "the function wins" tie-break). */
    FnName          fns[EMITTER_MAX_FNS];
    size_t          fn_count;

    /* Generic instances materialized by the checker (Phase 2.4 step 2b):
     * while a wrapper's body is being emitted, `current_instance` renames
     * the callee idents listed in its rewrites to the mangled global. */
    GenericInstance *instances;
    size_t           instance_count;
    GenericInstance *current_instance;

    /* Compile-time model of the VM stack height, relative to the current
     * frame base. Every emitted instruction updates it and every emit_expr /
     * emit_stmt call asserts the effect its node must have, so an unbalanced
     * path becomes a compile error instead of a silent stale-slot read at run
     * time. See the "stack-height model" block in emitter.c. */
    int32_t        sp;
    int32_t        sp_high;

    /* Exact VM frame height (frame-relative, callee slot included; 0 at
     * module level). Unlike `sp`, which models the historical "locals don't
     * count" convention, `rt` tracks what vm.c will actually see: SET_LOCAL
     * pads the frame up to its slot, pop_scope reclaims table entries but
     * never stack cells, and a value construct's pending values (a call's
     * receiver) sit above the local table. The match/if emitters place their
     * hidden slots, arm locals and closes at this frontier — see audit §4.7. */
    int32_t        rt;

    /* Limit reports fire once each: a 300-local function would otherwise
     * print the same diagnostic per binding. */
    bool           code_limit_reported;
    bool           const_limit_reported;
    bool           locals_limit_reported;

    int            error_count;
};

/* -----------------------------------------------------------
 * VM (private)
 * ----------------------------------------------------------- */

/* DEC-042: el parser self-hosteado tiene que poder recorrer 256 niveles
 * (PARSER_MAX_DEPTH) — medido en issue #91: ~20 slots de pila por enlace
 * else-if (≈5120) y ~2.5 frames por nivel de paréntesis (≈640). Los
 * techos nuevos (8192/1024) los cubren con margen; los fixtures que
 * pinean los límites (stack_overflow_limit, frame_overflow) se crecen
 * en el mismo PR para seguir pineandolos en el nuevo techo. */
#define VM_STACK_SIZE  8192
#define VM_CALL_DEPTH  1024
#define VM_MAX_GLOBALS 256

typedef struct {
    const char *name;
    Value       value;
} Global;

typedef struct {
    const Instruction *ip;
    uint16_t           base;
    /* Saved state for restoring when returning */
    const Instruction *saved_code;
    size_t             saved_code_len;
    const Value       *saved_constants;
    size_t             saved_const_len;
} CallFrame;

struct VM {
    Arena      *arena;

    Value       stack[VM_STACK_SIZE];
    uint16_t    sp;

    CallFrame   frames[VM_CALL_DEPTH];
    uint16_t    frame_count;

    const Instruction *code;
    size_t             code_len;
    const Value       *constants;
    size_t             const_len;

    Global      globals[VM_MAX_GLOBALS];
    uint16_t    global_count;

    /* One marker FnObj per builtin: GET_GLOBAL resolves the builtin *name* to
     * its own marker and OPCODE_CALL discriminates by pointer identity, so no
     * id field is needed in the shared FnObj (research/028 §1.3 option B —
     * astra.h stays untouched). */
    FnObj      *builtin_print_fn;
    FnObj      *builtin_len_fn;
    FnObj      *builtin_to_string_fn;
    FnObj      *builtin_read_file_fn;
    FnObj      *builtin_ord_fn;
    FnObj      *builtin_substr_fn;
    FnObj      *builtin_push_fn;
    FnObj      *builtin_copy_fn;
    FnObj      *builtin_str_to_int_fn;
    FnObj      *builtin_chr_fn;
    FnObj      *builtin_read_line_fn;
    /* stdin line buffer for read_line (DEC-020): one arena buffer grown across
     * consecutive calls, so a lexer reads the source line by line without
     * fread consuming the bytes of the NEXT line. */
    char       *stdin_buf;
    size_t      stdin_cap;

    const char *error_msg;
    uint32_t    error_line;
};

/* -----------------------------------------------------------
 * Compiler Driver (internal, holds mode flags)
 * ----------------------------------------------------------- */

typedef struct {
    Compiler  base;     /* must be first for pointer punning */
    bool      dump_tokens;
    bool      dump_ast;
    /* Stop after code generation and print the bytecode instead of running it
     * (`--dump-bytecode`). Same rendering as ASTRA_DUMP_VM, via
     * vm_dump_bytecode(). */
    bool      dump_bytecode;
} CompilerDriver;

/* -----------------------------------------------------------
 * Utility helpers
 * ----------------------------------------------------------- */

static inline size_t align_up(size_t value, size_t align) {
    size_t mask = align - 1;
    return (value + mask) & ~mask;
}

static inline uint32_t fnv1a_seeded(const char *data, size_t len, uint32_t seed) {
    uint32_t h = 2166136261u ^ seed;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint8_t)data[i];
        h *= 16777619u;
    }
    /* Mix once more so the seed changes every output bit. */
    h ^= h >> 16; h *= 0x7feb352du; h ^= h >> 15;
    return h;
}

static inline uint32_t fnv1a(const char *data, size_t len) {
    return fnv1a_seeded(data, len, 0u);
}

/* -----------------------------------------------------------
 * Driver creation (with mode flags)
 * ----------------------------------------------------------- */

Compiler *driver_create(const char *filename, const char *source,
                        size_t source_len, bool dump_tokens, bool dump_ast);

/* `--dump-bytecode`: after emitting, print the bytecode and stop rather than
 * executing it. Kept as a flag rather than a parameter of driver_create so the
 * public signature does not grow a new argument for every output mode. */
void driver_set_dump_bytecode(Compiler *c, bool on);

/* -----------------------------------------------------------
 * Internal helpers shared across compilation units
 * ----------------------------------------------------------- */

const char *token_kind_name(TokenKind kind);
void        token_print(Token t);
void        ast_dump(Node *node, int indent);

#endif /* ASTRA_PRIV_H */
