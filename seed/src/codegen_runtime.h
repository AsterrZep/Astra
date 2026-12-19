#ifndef ASTRA_CODEGEN_RUNTIME_H
#define ASTRA_CODEGEN_RUNTIME_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdarg.h>
#include <math.h>      /* fmod, for float remainder */
#include <setjmp.h>
#include <stdbool.h>

/* ================================================================
 * Astra C Runtime — included by every --emit-c generated file
 * ================================================================ */

/* ---------- Frame stack size ----------
 *
 * Slots available to the generated code. It mirrors the VM's VM_STACK_SIZE
 * (see src/priv.h): both backends must be able to run the same programs, so
 * they get the same stack budget. The value is a *hard* limit and is enforced
 * by ASTRA_PUSH below — before that existed, deep recursion in the compiled
 * program wrote past this array (ASan-confirmed stack-buffer-overflow in
 * generated C), which is the same class of failure as the VM's 8-bit frame
 * base truncation fixed alongside it. */
#define ASTRA_FRAME_SIZE 8192   /* DEC-042: espejo de VM_STACK_SIZE */

/* ---------- Call depth ----------
 *
 * Nesting of user-function calls. It mirrors the VM's VM_CALL_DEPTH (see
 * src/priv.h): both backends must accept and reject the same recursion, so
 * runaway recursion stops with the same diagnostic at the same call site.
 * Before this guard existed the C backend had no frame-count limit at all —
 * `countdown(300)` printed 300 on the compiled side while the VM stopped
 * with "call depth exceeded" (audit §1.1, PRE_LLVM_AUDIT.md). Builtins push
 * no frame on either side and do not count. Keep in sync with priv.h. */
#define ASTRA_CALL_DEPTH 1024  /* DEC-042: espejo de VM_CALL_DEPTH */

/* ---------- Tag enum ---------- */
typedef enum {
    AST_NIL = 0,
    AST_BOOL,
    AST_INT,
    AST_FLOAT,
    AST_STRING,
    AST_ARRAY,
    AST_STRUCT,
    AST_ENUM,
    AST_ENUM_DATA,
    AST_FN,
    AST_OK,
    AST_ERR,
    AST_SOME,
    AST_PTR
} AstraTag;

/* ---------- Forward declarations ---------- */
typedef struct AstraValue AstraValue;
typedef struct AstraString AstraString;
typedef struct AstraArray AstraArray;

/* Function pointer type: takes array of args + argc, returns value */
typedef AstraValue (*AstraFnPtr)(AstraValue *args, uint8_t argc);

/* ---------- Function object ---------- */
typedef struct {
    AstraFnPtr fun;
    uint8_t    param_count;
    /* Mirror of the VM's FnObj.code (audit §5.6): NULL exactly for builtins,
     * which have no bytecode — their "body" is C behind `fun`. User functions
     * and closures carry their own C function address here so CALL dispatch
     * can tell a builtin apart from a real 255-parameter function, which vm.c
     * does with `param_count == 255 && code == NULL` (vm.c OPCODE_CALL).
     * Without the marker a closure with exactly 255 params took the builtin
     * path and silently returned nil. */
    const void *code;
    /* Closure env: captured values in capture-index order (capture-by-value,
     * ARCHITECTURE.md §30.5). Plain functions leave it NULL; a lambda body
     * reads it as frame[0].as.fn_val->env[i] because slot 0 of the frame is
     * the callee for the whole call (same contract as the VM). */
    AstraValue *env;
    uint8_t     env_len;
} AstraFn;

/* ---------- StructDef + StructObj (matches VM layout) ---------- */
typedef struct {
    const char  *name;
    const char **field_names;
    size_t       field_count;
} AstraStructDef;

typedef struct {
    const AstraStructDef *def;
    AstraValue           *fields;
} AstraStruct;

/* ---------- EnumObj (matches VM layout) ---------- */
typedef struct {
    const void *def;      /* EnumDef* — opaque here */
    size_t      variant;
    AstraValue *fields;
    size_t      field_count;   /* live entries of `fields`; structural equality needs it */
    const char *enum_name;     /* for pattern matching */
    const char *variant_name;  /* for pattern matching */
} AstraEnumObj;

/* ---------- Value ---------- */
struct AstraValue {
    AstraTag tag;
    union {
        uint8_t          bool_val;
        int64_t          int_val;
        double           float_val;
        AstraString     *string_val;
        AstraArray      *array_val;
        void            *struct_val;   /* any struct — access via cast */
        struct { const char *enum_name; const char *variant_name; } enum_val;
        void            *enum_obj;     /* EnumObj* — for data-carrying variants */
        AstraFn         *fn_val;
        struct AstraValue *wrapped;    /* for OK/ERR/SOME */
        void            *ptr_val;      /* generic pointer (struct defs, etc.) */
    } as;
};

/* ---------- Runtime error reporting ----------
 *
 * The VM and the compiled program have to be *observably the same language*, so
 * this backend words its runtime errors exactly like vm_runtime_error() does
 * ("cannot add int and bool", not "unsupported + operands") and names types the
 * way the VM's type_name() does. The conformance runner compares the two
 * backends' output, and identical wording is what makes a strict comparison of
 * runtime failures possible at all.
 *
 * astra_runtime_error() itself sits at the bottom of this header; declaring it
 * here lets the operations above it report through it. astra_try_unwind() is
 * the sibling entry used only by the `?` propagation path (audit §5.2). */
static inline void astra_runtime_error(const char *msg);
static inline void astra_try_unwind(void);

/* Source position of the instruction currently executing, written by the
 * generated code before each fallible instruction (cg_set_line in
 * codegen.c) so runtime errors print `file:line: ` exactly like the VM's
 * driver. astra_line == 0 reproduces the VM's line-less errors. */
extern const char *astra_file;
extern unsigned    astra_line;

static inline void astra_errorf(const char *fmt, ...) {
    char msg[192];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof(msg), fmt, ap);
    va_end(ap);
    astra_runtime_error(msg);
}

/* Type names as the VM spells them (vm.c:type_name). */
static inline const char *astra_tag_name(AstraTag t) {
    switch (t) {
    case AST_NIL:       return "nil";
    case AST_BOOL:      return "bool";
    case AST_INT:       return "int";
    case AST_FLOAT:     return "float";
    case AST_STRING:    return "string";
    case AST_ARRAY:     return "array";
    case AST_STRUCT:    return "struct";
    case AST_ENUM:
    case AST_ENUM_DATA: return "enum";
    case AST_FN:        return "function";
    case AST_OK:        return "ok";
    case AST_ERR:       return "err";
    case AST_SOME:      return "some";
    case AST_PTR:       return "ptr";
    }
    return "unknown";
}

static inline AstraStruct *astra_struct_new(const AstraStructDef *def) {
    AstraStruct *s = (AstraStruct *)malloc(sizeof(AstraStruct));
    s->def = def;
    s->fields = (AstraValue *)calloc(def->field_count, sizeof(AstraValue));
    return s;
}

/* ---------- String ---------- */
struct AstraString {
    int64_t   len;
    char     *data;
    int64_t   refcount;
};

/* ---------- Array ---------- */
struct AstraArray {
    AstraValue *elems;
    int64_t     len;
    int64_t     capacity;
    int64_t     refcount;
};

/* ---------- Error handling ---------- */
extern jmp_buf  astra_error_jmp;
extern int      astra_error_active;
extern AstraValue astra_error_value;

#define ASTRA_TRY_UNWRAP(val) do { \
    if ((val).tag == AST_OK || (val).tag == AST_SOME) { \
        (val) = *(val).as.wrapped; \
    } else if ((val).tag == AST_ERR || (val).tag == AST_NIL) { \
        astra_error_value = (val); \
        /* The `?` propagation unwind — the ONLY longjmp into a try context \
         * (audit §5.2). Hard runtime errors never land here; they exit. */ \
        astra_try_unwind(); \
    } else { \
        /* Same wording as the VM's TRY_UNWRAP default arm, so a `?` on a plain
         * value reads identically from either backend. */ \
        astra_errorf("? operator requires Result or Option, got %s", \
                     astra_tag_name(val.tag)); \
        (val) = astra_nil(); \
    } \
} while(0)

/* Set up error recovery context. Call once per function that uses ?. */
#define ASTRA_TRY_CONTEXT() (astra_error_active = 1, setjmp(astra_error_jmp))

/* ---------- Constructors ---------- */
static inline AstraValue astra_int(int64_t v) {
    AstraValue r; r.tag = AST_INT; r.as.int_val = v; return r;
}
static inline AstraValue astra_float(double v) {
    AstraValue r; r.tag = AST_FLOAT; r.as.float_val = v; return r;
}
static inline AstraValue astra_bool(uint8_t v) {
    AstraValue r; r.tag = AST_BOOL; r.as.bool_val = v; return r;
}
static inline AstraValue astra_nil(void) {
    AstraValue r; r.tag = AST_NIL; memset(&r.as, 0, sizeof(r.as)); return r;
}

/* Allocate a new string (copies data). Caller owns the memory. */
static inline AstraValue astra_string_new(const char *s, int64_t len) {
    AstraString *str = (AstraString *)malloc(sizeof(AstraString) + (size_t)len + 1);
    str->len = len;
    str->data = (char *)(str + 1);
    if (s && len > 0) memcpy(str->data, s, (size_t)len);
    str->data[len] = '\0';
    str->refcount = 1;
    AstraValue r; r.tag = AST_STRING; r.as.string_val = str; return r;
}

/* Wrap an existing C string (NUL-terminated, borrowed). */
static inline AstraValue astra_string_lit(const char *s) {
    return astra_string_new(s, (int64_t)strlen(s));
}

/* Allocate a new array with given elements. Takes ownership of elems buf. */
/* Build an array that owns `heap_elems` (a heap buffer it may free). */
static inline AstraValue astra_array_take(AstraValue *heap_elems, int64_t len) {
    AstraArray *a = (AstraArray *)malloc(sizeof(AstraArray));
    a->elems = heap_elems;
    a->len = len;
    a->capacity = len;
    a->refcount = 1;
    AstraValue r; r.tag = AST_ARRAY; r.as.array_val = a; return r;
}

/* Build an array literal by *copying* n values out of `elems`.
 *
 * The generated code evaluates an array literal into a local `AstraValue
 * _elems[n]` of the surrounding C function and then called this constructor.
 * When the constructor adopted that pointer instead of copying, the array
 * pointed into a stack frame that no longer existed as soon as the creating
 * function returned — ASan-reported stack-use-after-scope for
 * `fn mk() -> [i32] { return [1, 2, 3] }`. The VM's NEW_ARRAY copies from its
 * operand stack, so copying here is also what keeps the two backends identical. */
static inline AstraValue astra_array_new(const AstraValue *elems, int64_t len) {
    AstraValue *buf = (AstraValue *)calloc((size_t)(len > 0 ? len : 1), sizeof(AstraValue));
    for (int64_t i = 0; i < len; i++) buf[i] = elems[i];
    return astra_array_take(buf, len);
}

/* Allocate an empty array with given capacity. */
static inline AstraValue astra_array_empty(int64_t capacity) {
    AstraValue *buf = (AstraValue *)calloc((size_t)capacity, sizeof(AstraValue));
    return astra_array_take(buf, 0);
}

/* Create a raw pointer value. Used for struct/enum definition objects, which the
 * generated code stores in a `static const` global and pushes as an opaque
 * handle: the parameter is `const void *` so those literals pass without
 * -Wdiscarded-qualifiers (audit §5.8). */
static inline AstraValue astra_ptr(const void *p) {
    AstraValue r; r.tag = AST_PTR; r.as.ptr_val = (void *)p; return r;
}

/* Create a unit enum variant value (`Color.Red`). Pattern matching compares the
 * pair by name, exactly like the VM does for VAL_ENUM. */
static inline AstraValue astra_enum_val(const char *enum_name, const char *variant_name) {
    AstraValue r;
    r.tag = AST_ENUM;
    r.as.enum_val.enum_name = enum_name;
    r.as.enum_val.variant_name = variant_name;
    return r;
}

/* Create a function value (user function or closure): `code` is non-NULL,
 * the VM's marker for "this has bytecode to run". */
static inline AstraValue astra_fn_new(AstraFnPtr fun, uint8_t param_count) {
    AstraFn *f = (AstraFn *)malloc(sizeof(AstraFn));
    f->fun = fun;
    f->param_count = param_count;
    f->code = (const void *)fun;
    f->env = NULL;
    f->env_len = 0;
    AstraValue r; r.tag = AST_FN; r.as.fn_val = f; return r;
}

/* Create a *builtin* function value: `code` stays NULL, exactly like a VM
 * FnObj with no bytecode (audit §5.6). CALL dispatch picks the builtin path
 * only when param_count == 255 *and* code == NULL. */
static inline AstraValue astra_builtin_fn_new(AstraFnPtr fun, uint8_t param_count) {
    AstraFn *f = (AstraFn *)malloc(sizeof(AstraFn));
    f->fun = fun;
    f->param_count = param_count;
    f->code = NULL;
    f->env = NULL;
    f->env_len = 0;
    AstraValue r; r.tag = AST_FN; r.as.fn_val = f; return r;
}

/* Create a closure: a function value plus its captured environment. The env
 * is copied so the caller's stack slots die with the frame, matching the VM's
 * arena-cloned capture-by-value semantics. */
static inline AstraValue astra_closure_new(AstraFnPtr fun, uint8_t param_count,
                                           const AstraValue *env, uint8_t env_len) {
    AstraFn *f = (AstraFn *)malloc(sizeof(AstraFn));
    f->fun = fun;
    f->param_count = param_count;
    f->code = (const void *)fun;
    f->env = NULL;
    f->env_len = env_len;
    if (env_len > 0) {
        f->env = (AstraValue *)malloc(sizeof(AstraValue) * env_len);
        for (uint8_t i = 0; i < env_len; i++) f->env[i] = env[i];
    }
    AstraValue r; r.tag = AST_FN; r.as.fn_val = f; return r;
}

/* Create tagged wrappers. */
static inline AstraValue astra_wrap_ok(AstraValue inner) {
    AstraValue *heap = (AstraValue *)malloc(sizeof(AstraValue));
    *heap = inner;
    AstraValue r; r.tag = AST_OK; r.as.wrapped = heap; return r;
}
static inline AstraValue astra_wrap_err(AstraValue inner) {
    AstraValue *heap = (AstraValue *)malloc(sizeof(AstraValue));
    *heap = inner;
    AstraValue r; r.tag = AST_ERR; r.as.wrapped = heap; return r;
}
static inline AstraValue astra_wrap_some(AstraValue inner) {
    AstraValue *heap = (AstraValue *)malloc(sizeof(AstraValue));
    *heap = inner;
    AstraValue r; r.tag = AST_SOME; r.as.wrapped = heap; return r;
}
/* Unwrap ok/err/some into the inner value.
 *
 * Deliberately does NOT free `val.as.wrapped` (audit §5.1): `val` is a copy of
 * the value, so freeing the heap cell here frees memory the *original* value
 * still points at — two `match`es over the same `ok` double-freed it, and
 * printing the scrutinee after a match was a heap-use-after-free (ASan). The
 * VM frees nothing (arena, process lifetime), and this whole runtime follows
 * the same process-lifetime allocation model: wrappers are malloc'd once and
 * never released, which is what makes aliasing between copies safe. */
static inline AstraValue astra_unwrap(AstraValue val) {
    return *val.as.wrapped;
}
static inline uint8_t astra_tag_is(AstraValue val, int tag) {
    return (uint8_t)(val.tag == (AstraTag)tag);
}

/* ---------- Truthiness ---------- */
static inline uint8_t astra_truthy(AstraValue v) {
    switch (v.tag) {
    case AST_NIL:   return 0;
    case AST_BOOL:  return v.as.bool_val;
    case AST_INT:   return (uint8_t)(v.as.int_val != 0);
    case AST_FLOAT: return (uint8_t)(v.as.float_val != 0.0);
    case AST_STRING:return (uint8_t)(v.as.string_val && v.as.string_val->len > 0);
    case AST_ARRAY: return (uint8_t)(v.as.array_val && v.as.array_val->len > 0);
    default:        return 1;
    }
}

/* ---------- Print helpers ---------- */
/* Shared cycle guard (A5): cycles are constructible (DEC-027), so print and
 * eq walk with a depth cap and report a runtime error instead of recursing
 * until the stack overflows. */
#define ASTRA_WALK_MAX_DEPTH 64

static inline void astra_print_value(AstraValue v);
static inline void astra_print_value_d(AstraValue v, int depth);

static inline void astra_print_string(AstraString *s) {
    printf("%.*s", (int)s->len, s->data);
}

static inline bool astra_print_depth_ok(AstraValue v, int depth) {
    if (depth > ASTRA_WALK_MAX_DEPTH) return false;
    switch (v.tag) {
    case AST_ARRAY: {
        AstraArray *a = v.as.array_val;
        if (!a) return true;
        for (int64_t i = 0; i < a->len; i++)
            if (!astra_print_depth_ok(a->elems[i], depth + 1)) return false;
        return true;
    }
    case AST_STRUCT: {
        AstraStruct *s = (AstraStruct *)v.as.struct_val;
        if (!s || !s->def) return true;
        for (size_t i = 0; i < s->def->field_count; i++)
            if (!astra_print_depth_ok(s->fields[i], depth + 1)) return false;
        return true;
    }
    case AST_ENUM_DATA: {
        AstraEnumObj *e = (AstraEnumObj *)v.as.enum_obj;
        if (!e) return true;
        for (size_t i = 0; i < e->field_count; i++)
            if (!astra_print_depth_ok(e->fields[i], depth + 1)) return false;
        return true;
    }
    case AST_OK: case AST_ERR: case AST_SOME:
        return v.as.wrapped && astra_print_depth_ok(*v.as.wrapped, depth + 1);
    default: return true;
    }
}

static inline void astra_print_array_d(AstraArray *a, int depth) {
    printf("[");
    for (int64_t i = 0; i < a->len; i++) {
        if (i > 0) printf(", ");
        astra_print_value_d(a->elems[i], depth + 1);
    }
    printf("]");
}

/* Print any value to stdout (no newline). */
static inline void astra_print_value_d(AstraValue v, int depth) {
    if (depth > ASTRA_WALK_MAX_DEPTH) {
        astra_errorf("print depth limit exceeded");
        return;
    }
    switch (v.tag) {
    case AST_NIL:      printf("nil"); break;
    case AST_BOOL:     printf("%s", v.as.bool_val ? "true" : "false"); break;
    case AST_INT:      printf("%ld", (long)v.as.int_val); break;
    case AST_FLOAT:    printf("%g", v.as.float_val); break;
    case AST_STRING:   astra_print_string(v.as.string_val); break;
    case AST_ARRAY:    astra_print_array_d(v.as.array_val, depth); break;
    case AST_STRUCT: {
        AstraStruct *s = (AstraStruct *)v.as.struct_val;
        if (s && s->def) {
            printf("%s { ", s->def->name);
            for (size_t i = 0; i < s->def->field_count; i++) {
                if (i > 0) printf(", ");
                printf("%s: ", s->def->field_names[i]);
                astra_print_value_d(s->fields[i], depth + 1);
            }
            printf(" }");
        } else {
            printf("struct");
        }
    } break;
    case AST_ENUM:     printf("%s.%s", v.as.enum_val.enum_name, v.as.enum_val.variant_name); break;
    case AST_ENUM_DATA: {
        AstraEnumObj *eo = (AstraEnumObj *)v.as.enum_obj;
        if (eo && eo->enum_name && eo->variant_name && eo->enum_name[0]) {
            printf("%s.%s", eo->enum_name, eo->variant_name);
            if (eo->field_count == 1) {
                printf("(");
                astra_print_value_d(eo->fields[0], depth + 1);
                printf(")");
            } else if (eo->field_count > 1) {
                printf("(");
                for (size_t i = 0; i < eo->field_count; i++) {
                    if (i > 0) printf(", ");
                    astra_print_value_d(eo->fields[i], depth + 1);
                }
                printf(")");
            }
        } else {
            printf("enum_data");
        }
    } break;
    case AST_FN:       printf("<fn>"); break;
    case AST_OK:       printf("ok("); astra_print_value_d(*v.as.wrapped, depth + 1); printf(")"); break;
    case AST_ERR:      printf("err("); astra_print_value_d(*v.as.wrapped, depth + 1); printf(")"); break;
    case AST_SOME:     printf("some("); astra_print_value_d(*v.as.wrapped, depth + 1); printf(")"); break;
    case AST_PTR:      printf("<ptr>"); break;
    }
}

static inline void astra_print_value(AstraValue v) {
    if (!astra_print_depth_ok(v, 0)) {
        astra_errorf("print depth limit exceeded");
        return;
    }
    astra_print_value_d(v, 0);
}

/* ---------- Arithmetic operations ---------- */
/* Integer add/sub/mul wrap through uint64, matching the VM and zig's
 * `+%`/`-%`/`*%` (audit §4.2): the raw operators were UB on overflow. */
static inline AstraValue astra_add(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int((int64_t)((uint64_t)a.as.int_val + (uint64_t)b.as.int_val));
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT)
        return astra_float(a.as.float_val + b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)
        return astra_float((double)a.as.int_val + b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)
        return astra_float(a.as.float_val + (double)b.as.int_val);
    /* String concatenation */
    if (a.tag == AST_STRING && b.tag == AST_STRING) {
        int64_t len = a.as.string_val->len + b.as.string_val->len;
        char *buf = (char *)malloc((size_t)len + 1);
        memcpy(buf, a.as.string_val->data, (size_t)a.as.string_val->len);
        memcpy(buf + a.as.string_val->len, b.as.string_val->data, (size_t)b.as.string_val->len);
        buf[len] = '\0';
        AstraValue result = astra_string_new(buf, len);
        free(buf);
        return result;
    }
    astra_errorf("cannot add %s and %s", astra_tag_name(a.tag), astra_tag_name(b.tag));
    return astra_nil();   /* not reached: astra_errorf exits */
}

static inline AstraValue astra_sub(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int((int64_t)((uint64_t)a.as.int_val - (uint64_t)b.as.int_val));
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT)
        return astra_float(a.as.float_val - b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)
        return astra_float((double)a.as.int_val - b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)
        return astra_float(a.as.float_val - (double)b.as.int_val);
    /* Operand order in the message follows the VM: "subtract <b> from <a>". */
    astra_errorf("cannot subtract %s from %s", astra_tag_name(b.tag), astra_tag_name(a.tag));
    return astra_nil();
}

static inline AstraValue astra_mul(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int((int64_t)((uint64_t)a.as.int_val * (uint64_t)b.as.int_val));
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT)
        return astra_float(a.as.float_val * b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)
        return astra_float((double)a.as.int_val * b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)
        return astra_float(a.as.float_val * (double)b.as.int_val);
    astra_errorf("cannot multiply %s and %s", astra_tag_name(a.tag), astra_tag_name(b.tag));
    return astra_nil();
}

static inline AstraValue astra_div(AstraValue a, AstraValue b) {
    /* The VM rejects a zero divisor for floats as well as ints, even though
     * IEEE-754 would produce inf. Keeping that rule here is what makes
     * `1.0 / 0.0` behave the same in both backends; whether the language should
     * prefer inf instead is a design question the specification does not
     * answer (PHASE1_PROGRESS.md §6, S14). */
    if (b.tag == AST_INT && b.as.int_val == 0) {
        astra_runtime_error("division by zero");
    }
    if (b.tag == AST_FLOAT && b.as.float_val == 0.0) {
        astra_runtime_error("division by zero");
    }
    if (a.tag == AST_INT && b.tag == AST_INT) {
        /* INT64_MIN / -1 traps the hardware; the VM reports it as a
         * positioned runtime error (audit §4.1). */
        if (a.as.int_val == INT64_MIN && b.as.int_val == -1)
            astra_runtime_error("integer overflow");
        return astra_int(a.as.int_val / b.as.int_val);
    }
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT)
        return astra_float(a.as.float_val / b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)
        return astra_float((double)a.as.int_val / b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)
        return astra_float(a.as.float_val / (double)b.as.int_val);
    astra_errorf("cannot divide %s by %s", astra_tag_name(a.tag), astra_tag_name(b.tag));
    return astra_nil();
}

static inline AstraValue astra_mod(AstraValue a, AstraValue b) {
    if (b.tag == AST_INT && b.as.int_val == 0) {
        astra_runtime_error("modulo by zero");
    }
    if (b.tag == AST_FLOAT && b.as.float_val == 0.0) {
        astra_runtime_error("modulo by zero");
    }
    if (a.tag == AST_INT && b.tag == AST_INT) {
        /* Same hardware trap as division (audit §4.1). */
        if (a.as.int_val == INT64_MIN && b.as.int_val == -1)
            astra_runtime_error("integer overflow");
        return astra_int(a.as.int_val % b.as.int_val);
    }
    /* Float remainder goes through fmod, like the VM's OPCODE_MOD. Without this
     * the C backend errored on `7.5 % 2.0`, which the VM evaluates to 1.5. */
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT)
        return astra_float(fmod(a.as.float_val, b.as.float_val));
    astra_errorf("cannot apply modulo to %s and %s",
                 astra_tag_name(a.tag), astra_tag_name(b.tag));
    return astra_nil();
}

static inline AstraValue astra_neg(AstraValue a) {
    /* Wrapping negation (audit §4.2), matching the VM and zig. */
    if (a.tag == AST_INT) return astra_int((int64_t)(0u - (uint64_t)a.as.int_val));
    if (a.tag == AST_FLOAT) return astra_float(-a.as.float_val);
    astra_errorf("cannot negate %s", astra_tag_name(a.tag));
    return astra_nil();
}

/* ---------- Bitwise operations ---------- */
/* Integer-only, mirroring the VM's OPCODE_BIT_* handlers opcode for opcode so
 * the generated program and `astra-seed` stay observably identical. */
static inline AstraValue astra_bit_and(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int(a.as.int_val & b.as.int_val);
    astra_runtime_error("bitwise & requires integer operands");
    return astra_nil();
}

static inline AstraValue astra_bit_or(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int(a.as.int_val | b.as.int_val);
    astra_runtime_error("bitwise | requires integer operands");
    return astra_nil();
}

static inline AstraValue astra_bit_xor(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)
        return astra_int(a.as.int_val ^ b.as.int_val);
    astra_runtime_error("bitwise ^ requires integer operands");
    return astra_nil();
}

static inline AstraValue astra_shl(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT) {
        if (b.as.int_val < 0 || b.as.int_val >= 64)
            astra_runtime_error("shift amount out of range (must be 0..63)");
        return astra_int((uint64_t)a.as.int_val << (int)b.as.int_val);
    }
    astra_runtime_error("bitwise << requires integer operands");
    return astra_nil();
}

static inline AstraValue astra_shr(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT) {
        if (b.as.int_val < 0 || b.as.int_val >= 64)
            astra_runtime_error("shift amount out of range (must be 0..63)");
        return astra_int(a.as.int_val >> (int)b.as.int_val);
    }
    astra_runtime_error("bitwise >> requires integer operands");
    return astra_nil();
}

static inline AstraValue astra_bit_not(AstraValue a) {
    if (a.tag == AST_INT) return astra_int(~a.as.int_val);
    astra_runtime_error("bitwise ~ requires integer operand");
    return astra_nil();
}

/* ---------- Comparison operations ---------- */
static inline AstraValue astra_eq_d(AstraValue a, AstraValue b, int depth) {
    if (depth > ASTRA_WALK_MAX_DEPTH) {
        astra_errorf("eq depth limit exceeded");
        return astra_bool(0);
    }
    if (a.tag != b.tag) {
        /* Cross-kind: unit enum pattern (AST_ENUM) vs data-carrying instance (AST_ENUM_DATA) */
        if ((a.tag == AST_ENUM && b.tag == AST_ENUM_DATA) ||
            (a.tag == AST_ENUM_DATA && b.tag == AST_ENUM)) {
            const char *an, *av, *bn, *bv;
            if (a.tag == AST_ENUM) {
                an = a.as.enum_val.enum_name;
                av = a.as.enum_val.variant_name;
                AstraEnumObj *y = (AstraEnumObj *)b.as.enum_obj;
                if (!y) return astra_bool(0);
                bn = y->enum_name;
                bv = y->variant_name;
            } else {
                AstraEnumObj *x = (AstraEnumObj *)a.as.enum_obj;
                if (!x) return astra_bool(0);
                an = x->enum_name;
                av = x->variant_name;
                bn = b.as.enum_val.enum_name;
                bv = b.as.enum_val.variant_name;
            }
            if (!an || !av || !bn || !bv) return astra_bool(0);
            return astra_bool(strcmp(an, bn) == 0 && strcmp(av, bv) == 0);
        }
        return astra_bool(0);
    }
    switch (a.tag) {
    case AST_NIL:   return astra_bool(1);
    case AST_BOOL:  return astra_bool(a.as.bool_val == b.as.bool_val);
    case AST_INT:   return astra_bool(a.as.int_val == b.as.int_val);
    case AST_FLOAT: return astra_bool(a.as.float_val == b.as.float_val);
    case AST_STRING:
        return astra_bool(a.as.string_val->len == b.as.string_val->len &&
                          memcmp(a.as.string_val->data, b.as.string_val->data,
                                 (size_t)a.as.string_val->len) == 0);
    case AST_ENUM:
        return astra_bool(
            strcmp(a.as.enum_val.enum_name, b.as.enum_val.enum_name) == 0 &&
            strcmp(a.as.enum_val.variant_name, b.as.enum_val.variant_name) == 0);
    case AST_ARRAY: {
        /* Structural, like the VM's value_eq: identity first, then same length
         * and element-wise equality. Without this case `[1, 2] == [1, 2]` was
         * false in the compiled program and true in the VM. */
        AstraArray *x = a.as.array_val;
        AstraArray *y = b.as.array_val;
        if (x == y) return astra_bool(1);
        if (!x || !y || x->len != y->len) return astra_bool(0);
        for (int64_t i = 0; i < x->len; i++)
            if (!astra_eq_d(x->elems[i], y->elems[i], depth + 1).as.bool_val) return astra_bool(0);
        return astra_bool(1);
    }
    case AST_STRUCT: {
        /* Same struct definition (by name), then field-wise. Field order is the
         * definition's order in both backends. */
        AstraStruct *x = (AstraStruct *)a.as.struct_val;
        AstraStruct *y = (AstraStruct *)b.as.struct_val;
        if (x == y) return astra_bool(1);
        if (!x || !y || !x->def || !y->def) return astra_bool(0);
        if (strcmp(x->def->name, y->def->name) != 0) return astra_bool(0);
        if (x->def->field_count != y->def->field_count) return astra_bool(0);
        for (size_t i = 0; i < x->def->field_count; i++)
            if (!astra_eq_d(x->fields[i], y->fields[i], depth + 1).as.bool_val) return astra_bool(0);
        return astra_bool(1);
    }
    case AST_ENUM_DATA: {
        /* Structural: same enum, same variant, equal payloads (VM's
         * VAL_ENUM_DATA case). Needs field_count, which the generated code now
         * stores on the object. */
        AstraEnumObj *x = (AstraEnumObj *)a.as.enum_obj;
        AstraEnumObj *y = (AstraEnumObj *)b.as.enum_obj;
        if (x == y) return astra_bool(1);
        if (!x || !y) return astra_bool(0);
        if (x->variant != y->variant) return astra_bool(0);
        if (!x->enum_name || !y->enum_name || strcmp(x->enum_name, y->enum_name) != 0)
            return astra_bool(0);
        if (x->field_count != y->field_count) return astra_bool(0);
        for (size_t i = 0; i < x->field_count; i++)
            if (!astra_eq_d(x->fields[i], y->fields[i], depth + 1).as.bool_val) return astra_bool(0);
        return astra_bool(1);
    }
    case AST_FN:    return astra_bool(a.as.fn_val == b.as.fn_val);
    case AST_PTR:   return astra_bool(a.as.ptr_val == b.as.ptr_val);
    case AST_OK:
    case AST_ERR:
    case AST_SOME:
        return astra_bool(
            a.tag == b.tag &&
            a.as.wrapped != NULL && b.as.wrapped != NULL &&
            astra_eq_d(*a.as.wrapped, *b.as.wrapped, depth + 1).as.bool_val);
    default: return astra_bool(0);
    }
}

static inline AstraValue astra_eq(AstraValue a, AstraValue b) {
    return astra_eq_d(a, b, 0);
}

static inline AstraValue astra_neq(AstraValue a, AstraValue b) {
    AstraValue r = astra_eq(a, b);
    r.as.bool_val = !r.as.bool_val;
    return r;
}

/* Ordering comparisons are numeric-only, exactly like the VM's OPCODE_LT family:
 * an unsupported pair is a runtime error, not a silent `false`. Returning false
 * for e.g. two strings is worse than an error — the program keeps running with a
 * wrong answer that no test comparing a boolean can notice. */
static inline AstraValue astra_cmp_error(AstraValue a, AstraValue b) {
    astra_errorf("cannot compare %s and %s", astra_tag_name(a.tag), astra_tag_name(b.tag));
    return astra_bool(0);
}

static inline AstraValue astra_lt(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)     return astra_bool(a.as.int_val < b.as.int_val);
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT) return astra_bool(a.as.float_val < b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)   return astra_bool((double)a.as.int_val < b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)   return astra_bool(a.as.float_val < (double)b.as.int_val);
    return astra_cmp_error(a, b);
}

static inline AstraValue astra_gt(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)     return astra_bool(a.as.int_val > b.as.int_val);
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT) return astra_bool(a.as.float_val > b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)   return astra_bool((double)a.as.int_val > b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)   return astra_bool(a.as.float_val > (double)b.as.int_val);
    return astra_cmp_error(a, b);
}

static inline AstraValue astra_le(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)     return astra_bool(a.as.int_val <= b.as.int_val);
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT) return astra_bool(a.as.float_val <= b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)   return astra_bool((double)a.as.int_val <= b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)   return astra_bool(a.as.float_val <= (double)b.as.int_val);
    return astra_cmp_error(a, b);
}

static inline AstraValue astra_ge(AstraValue a, AstraValue b) {
    if (a.tag == AST_INT && b.tag == AST_INT)     return astra_bool(a.as.int_val >= b.as.int_val);
    if (a.tag == AST_FLOAT && b.tag == AST_FLOAT) return astra_bool(a.as.float_val >= b.as.float_val);
    if (a.tag == AST_INT && b.tag == AST_FLOAT)   return astra_bool((double)a.as.int_val >= b.as.float_val);
    if (a.tag == AST_FLOAT && b.tag == AST_INT)   return astra_bool(a.as.float_val >= (double)b.as.int_val);
    return astra_cmp_error(a, b);
}

static inline AstraValue astra_not(AstraValue a) {
    return astra_bool(!astra_truthy(a));
}

/* ---------- Built-in: print ---------- */
static inline AstraValue astra_builtin_print(AstraValue *args, uint8_t argc) {
    for (uint8_t i = 0; i < argc; i++) {
        if (i > 0) printf(" ");
        astra_print_value(args[i]);
    }
    printf("\n");
    return astra_nil();
}

/* ---------- Built-in: len (DEC-013, research/028 PR1) ----------
 *
 * len(array | string) -> i64. The receiver and arity wording mirrors vm.c's
 * builtin_len and OPCODE_LEN (`cannot take length of %s` / `expected 1
 * arguments but got %u`) so the VM and this backend stay byte-comparable
 * (sweep_emit_c.sh). */
static inline AstraValue astra_builtin_len(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue v = args[0];
    if (v.tag == AST_ARRAY && v.as.array_val)
        return astra_int(v.as.array_val->len);
    if (v.tag == AST_STRING && v.as.string_val)
        return astra_int(v.as.string_val->len);
    astra_errorf("cannot take length of %s", astra_tag_name(v.tag));
    return astra_nil(); /* astra_errorf exits; not reached */
}

/* ---------- Built-in: to_string (DEC-014, research/028 PR2) ----------
 *
 * to_string(int) -> string, rendered with the same `%ld` conversion
 * astra_print_value uses for AST_INT, so `print(to_string(n))` is
 * byte-identical to `print(n)`. Arity and type wording mirror vm.c's
 * builtin_to_string so all four routes stay byte-comparable. */
static inline AstraValue astra_builtin_to_string(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue v = args[0];
    if (v.tag != AST_INT) {
        astra_errorf("to_string expects an int, got %s", astra_tag_name(v.tag));
        return astra_nil(); /* astra_errorf exits; not reached */
    }
    char buf[32]; /* int64 min is 20 chars + sign */
    int n = snprintf(buf, sizeof(buf), "%ld", (long)v.as.int_val);
    if (n < 0) {
        astra_errorf("to_string conversion failed");
        return astra_nil(); /* astra_errorf exits; not reached */
    }
    return astra_string_new(buf, n);
}

/* ---------- Built-in: read_file (DEC-014, research/028 PR2) ----------
 *
 * read_file(path: string) -> string. Open failures report
 * `cannot open file '<path>'`; read failures report `cannot read file '<path>'`
 * (DEC-048) so the VM, this backend and LLVM stay byte-identical. */
static inline AstraValue astra_builtin_read_file(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue p = args[0];
    if (p.tag != AST_STRING) {
        astra_errorf("expected string path, got %s", astra_tag_name(p.tag));
        return astra_nil(); /* astra_errorf exits; not reached */
    }
    /* astra_string_new NUL-terminates every string, but an empty path may be
     * a NULL payload — the VM's {NULL, 0} empty string lands here as such. */
    const char *path = p.as.string_val ? p.as.string_val->data : "";

    FILE *f = fopen(path, "rb");
    if (!f) {
        astra_errorf("cannot open file '%s'", path);
        return astra_nil(); /* astra_errorf exits; not reached */
    }
    /* Chunked read (no fseek/ftell: size reporting is not reliable on every
     * target — wasm/procfs — and the VM reads the same way). */
    size_t cap = 4096, len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        fclose(f);
        astra_errorf("out of memory reading '%s'", path);
        return astra_nil(); /* not reached */
    }
    for (;;) {
        if (len == cap) {
            char *bigger = (char *)realloc(buf, cap * 2);
            if (!bigger) {
                free(buf);
                fclose(f);
                astra_errorf("out of memory reading '%s'", path);
                return astra_nil(); /* not reached */
            }
            buf = bigger;
            cap *= 2;
        }
        size_t got = fread(buf + len, 1, cap - len, f);
        len += got;
        if (got == 0) break; /* EOF or read error */
    }
    int io_err = ferror(f) != 0;
    fclose(f);
    if (io_err) {
        free(buf);
        astra_errorf("cannot read file '%s'", path);
        return astra_nil(); /* not reached */
    }
    AstraValue r = astra_string_new(buf, (int64_t)len);
    free(buf);
    return r;
}

/* ---------- Built-in: ord (DEC-018, research/028 M2a) ----------
 *
 * ord(string) -> i64: the value of the FIRST BYTE (0..255), a byte and not a
 * codepoint — `s[i]` already yields a 1-byte string and the seed's lexer is
 * byte-oriented, so every route reads the same number. Arity, type and
 * emptiness wording mirror vm.c's builtin_ord (`ord expects a string, got
 * <tipo>` / `ord() of empty string`) so sweep_emit_c.sh stays byte-equal. */
static inline AstraValue astra_builtin_ord(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue v = args[0];
    if (v.tag != AST_STRING)
        astra_errorf("ord expects a string, got %s", astra_tag_name(v.tag));
    /* No string payload is an empty string here (the VM's `""` is {NULL, 0}),
     * and reading data[0] of an empty payload would be a heap over-read. */
    if (!v.as.string_val || v.as.string_val->len == 0)
        astra_errorf("ord() of empty string");
    return astra_int((unsigned char)v.as.string_val->data[0]);
}

/* ---------- Built-in: substr (DEC-018, research/028 M2a) ----------
 *
 * substr(string, start, len) -> string: `len` bytes from `start`, or a
 * runtime error — no silent clipping, the same contract as `s[i]`. The bounds
 * wording mirrors vm.c's builtin_substr (`substr start/length %ld out of
 * bounds (len %zu)`); `start <= len(s)` is established first so the remaining
 * room is exact and `start + n` can never overflow. */
static inline AstraValue astra_builtin_substr(AstraValue *args, uint8_t argc) {
    if (argc != 3)
        astra_errorf("expected 3 arguments but got %u", (unsigned)argc);
    AstraValue sv = args[0], st = args[1], ln = args[2];
    if (sv.tag != AST_STRING)
        astra_errorf("substr expects a string, got %s", astra_tag_name(sv.tag));
    /* Both integer parameters word their rejection the same way, like the VM. */
    if (st.tag != AST_INT)
        astra_errorf("substr expects an int, got %s", astra_tag_name(st.tag));
    if (ln.tag != AST_INT)
        astra_errorf("substr expects an int, got %s", astra_tag_name(ln.tag));
    int64_t slen = sv.as.string_val ? sv.as.string_val->len : 0;
    int64_t start = st.as.int_val, n = ln.as.int_val;
    if (start < 0 || start > slen)
        astra_errorf("substr start %ld out of bounds (len %zu)",
                     (long)start, (size_t)slen);
    if (n < 0 || n > slen - start)
        astra_errorf("substr length %ld out of bounds (len %zu)",
                     (long)n, (size_t)slen);
    if (n == 0) return astra_string_new("", 0);
    return astra_string_new(sv.as.string_val->data + start, n);
}

/* ---------- Built-in: push (DEC-019, research/028 M2b) ----------
 *
 * push(array, value) -> array: a NEW array with `value` appended — the
 * caller rebinds (`a = push(a, x)`), so the array it came from is untouched
 * for everyone who still holds it (in-place growth would work through this
 * backend's `{elems, len}` handle, but the LLVM object stores its elements
 * inline and is shared, so only the copy is correct on all four routes).
 * The copy is O(n) here (malloc + memcpy), like the VM's arena bump.
 * Receiver, arity and element-kind wording mirrors vm.c's builtin_push
 * (`push expects an array, got <tipo>` / `push element has type <X>,
 * expected <Y>`) so sweep_emit_c.sh stays byte-equal. */
static inline AstraValue astra_builtin_push(AstraValue *args, uint8_t argc) {
    if (argc != 2)
        astra_errorf("expected 2 arguments but got %u", (unsigned)argc);
    AstraValue av = args[0], v = args[1];
    if (av.tag != AST_ARRAY || !av.as.array_val)
        astra_errorf("push expects an array, got %s", astra_tag_name(av.tag));
    AstraArray *a = av.as.array_val;
    if (a->len > 0 && a->elems[0].tag != v.tag)
        astra_errorf("push element has type %s, expected %s",
                     astra_tag_name(v.tag), astra_tag_name(a->elems[0].tag));
    AstraValue *buf = (AstraValue *)malloc(((size_t)a->len + 1) * sizeof(AstraValue));
    if (!buf)
        astra_errorf("out of memory pushing to array");
    for (int64_t i = 0; i < a->len; i++) buf[i] = a->elems[i];
    buf[a->len] = v;
    return astra_array_take(buf, a->len + 1);
}

/* ---------- Built-in: copy (DEC-027, fase E2) ----------
 *
 * Deep structural copy, mirror of vm.c's value_copy: arrays/structs/
 * enums/wrapped optionals recurse, strings and unit variants are shared,
 * stateless fns are shared and closures clone the shell with a deep env.
 * Builtin fns (`code == NULL`) are shared by pointer — CALL dispatch is
 * by identity. Depth-capped because cycles are constructible
 * (`n.kid = some(n)`); wording mirrors vm.c byte for byte so
 * sweep_emit_c.sh stays equal. */
#define ASTRA_COPY_MAX_DEPTH 64

static AstraValue astra_value_copy(AstraValue v, int depth); /* fwd */

static inline AstraValue astra_value_copy_wrapped(AstraValue v, int depth) {
    AstraValue inner = astra_value_copy(*v.as.wrapped, depth + 1);
    AstraValue r;
    r.tag = v.tag;
    r.as.wrapped = (AstraValue *)malloc(sizeof(AstraValue));
    if (!r.as.wrapped)
        astra_errorf("out of memory copying value");
    *r.as.wrapped = inner;
    return r;
}

static AstraValue astra_value_copy(AstraValue v, int depth) {
    if (depth > ASTRA_COPY_MAX_DEPTH)
        astra_errorf("copy depth limit exceeded");
    switch (v.tag) {
    case AST_ARRAY: {
        AstraArray *a = v.as.array_val;
        if (!a) return v;
        AstraValue *buf = (AstraValue *)malloc(((size_t)a->len > 0 ? (size_t)a->len : 1) * sizeof(AstraValue));
        if (!buf)
            astra_errorf("out of memory copying value");
        for (int64_t i = 0; i < a->len; i++) buf[i] = astra_value_copy(a->elems[i], depth + 1);
        return astra_array_take(buf, a->len);
    }
    case AST_STRUCT: {
        AstraStruct *st = (AstraStruct *)v.as.struct_val;
        if (!st) return v;
        AstraStruct *ns = astra_struct_new(st->def);
        if (!ns)
            astra_errorf("out of memory copying value");
        for (size_t i = 0; i < st->def->field_count; i++)
            ns->fields[i] = astra_value_copy(st->fields[i], depth + 1);
        return (AstraValue){ .tag = AST_STRUCT, .as = { .struct_val = ns } };
    }
    case AST_ENUM_DATA: {
        AstraEnumObj *eo = (AstraEnumObj *)v.as.enum_obj;
        if (!eo) return v;
        AstraEnumObj *ne = (AstraEnumObj *)malloc(sizeof(AstraEnumObj));
        if (!ne)
            astra_errorf("out of memory copying value");
        *ne = *eo;
        ne->fields = (AstraValue *)malloc((eo->field_count > 0 ? eo->field_count : 1) * sizeof(AstraValue));
        if (!ne->fields)
            astra_errorf("out of memory copying value");
        for (size_t i = 0; i < eo->field_count; i++)
            ne->fields[i] = astra_value_copy(eo->fields[i], depth + 1);
        return (AstraValue){ .tag = AST_ENUM_DATA, .as = { .enum_obj = ne } };
    }
    case AST_FN: {
        AstraFn *f = v.as.fn_val;
        /* Builtin markers (code == NULL) and stateless fns: share. */
        if (!f || f->env == NULL || f->env_len == 0) return v;
        AstraValue *env = (AstraValue *)malloc(sizeof(AstraValue) * f->env_len);
        if (!env)
            astra_errorf("out of memory copying value");
        for (uint8_t i = 0; i < f->env_len; i++) env[i] = astra_value_copy(f->env[i], depth + 1);
        AstraValue r = astra_closure_new(f->fun, f->param_count, env, f->env_len);
        free(env); /* closure_new clones the env; ours is the scratch */
        return r;
    }
    case AST_OK: case AST_ERR: case AST_SOME:
        return astra_value_copy_wrapped(v, depth);
    default:
        /* scalars, strings, unit variants, defs, nil: values or immutable */
        return v;
    }
}

static inline AstraValue astra_builtin_copy(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    return astra_value_copy(args[0], 0);
}

/* ---------- Built-in: str_to_int (DEC-019, research/028 M2b) ----------
 *
 * str_to_int(string) -> i64: the decimal rendering to_string produces —
 * `str_to_int(to_string(n))` round-trips for every int the language can
 * name. A leading `-` is part of that rendering and is accepted; `+`,
 * whitespace, `_` and the `0x`/`0b`/`0o` spellings are not (the lexer owns
 * them). Anything else — including the empty string — is one runtime error
 * naming the input, and the magnitude is capped at INT64_MAX exactly like
 * the lexer's accumulate_digit, so "-9223372036854775808" fails just as the
 * source literal does. Wording mirrors vm.c's builtin_str_to_int. */
static inline AstraValue astra_builtin_str_to_int(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue s = args[0];
    if (s.tag != AST_STRING)
        astra_errorf("str_to_int expects a string, got %s", astra_tag_name(s.tag));
    const char *p = s.as.string_val ? s.as.string_val->data : "";
    int64_t len = s.as.string_val ? s.as.string_val->len : 0;
    int64_t i = 0;
    int neg = 0;
    if (i < len && p[i] == '-') { neg = 1; i++; }
    uint64_t acc = 0;
    int any = 0;
    for (; i < len; i++) {
        char c = p[i];
        if (c < '0' || c > '9')
            /* Displayed literal truncated to 64 bytes (and up to the first
             * NUL, as every %s here does): identical wording on all four
             * routes — the seed, this backend and LLVM cap their error
             * buffers at different sizes otherwise. */
            astra_errorf("str_to_int: invalid integer literal '%.*s'",
                         (int)(len < 64 ? len : 64), p);
        any = 1;
        uint64_t d = (uint64_t)(c - '0');
        if (acc > ((uint64_t)INT64_MAX - d) / 10)
            astra_errorf("str_to_int: integer literal is out of range for i64");
        acc = acc * 10 + d;
    }
    if (!any)
        astra_errorf("str_to_int: invalid integer literal '%.*s'",
                     (int)(len < 64 ? len : 64), p);
    return astra_int(neg ? -(int64_t)acc : (int64_t)acc);
}

/* ---------- Built-in: chr (DEC-020, research/028 M3) ----------
 *
 * chr(int) -> string: the 1-byte string whose FIRST BYTE is the value — the
 * inverse of `ord` (DEC-018), a byte and not a codepoint, so `chr(ord(s))`
 * round-trips a 1-byte `s`. Out of range is a runtime error, never a masked
 * low byte. Arity, type and bounds wording mirror vm.c's builtin_chr
 * (`chr expects an int, got <tipo>` / `chr value %ld out of bounds (0..255)`)
 * so sweep_emit_c.sh stays byte-equal. */
static inline AstraValue astra_builtin_chr(AstraValue *args, uint8_t argc) {
    if (argc != 1)
        astra_errorf("expected 1 argument but got %u", (unsigned)argc);
    AstraValue v = args[0];
    if (v.tag != AST_INT)
        astra_errorf("chr expects an int, got %s", astra_tag_name(v.tag));
    int64_t code = v.as.int_val;
    if (code < 0 || code > 255)
        astra_errorf("chr value %ld out of bounds (0..255)", (long)code);
    char b = (char)(unsigned char)code;
    return astra_string_new(&b, 1);
}

/* ---------- Built-in: read_line (DEC-020, research/028 M3) ----------
 *
 * read_line() -> string: one line of STANDARD INPUT up to (not including) the
 * trailing `\n`, or a runtime error `end of input` on EOF with no data. stdin
 * is read a byte at a time through fgetc so the SAME static buffer serves
 * every consecutive call (fread-by-blocks would consume the next line's bytes
 * into a discarded buffer); a final line without `\n` returns what it has, an
 * empty line yields "". Arity wording mirrors vm.c's argc check so the routes
 * stay byte-equal. The buffer is static because this backend's builtins have
 * no arena; astra_string_new copies the bytes out, so the reuse is safe. */
static inline AstraValue astra_builtin_read_line(AstraValue *args, uint8_t argc) {
    (void)args;
    if (argc != 0)
        astra_errorf("expected 0 arguments but got %u", (unsigned)argc);
    static char *buf = NULL;
    static size_t cap = 0;
    size_t len = 0;
    int c;
    while ((c = fgetc(stdin)) != EOF && c != '\n') {
        if (len == cap) {
            cap = cap ? cap * 2 : 4096;
            char *bigger = (char *)realloc(buf, cap);
            if (!bigger)
                astra_errorf("out of memory reading stdin");
            buf = bigger;
        }
        buf[len++] = (char)c;
    }
    if (c == EOF && len == 0 && ferror(stdin) == 0)
        astra_errorf("end of input");
    return astra_string_new(buf, (int64_t)len);
}

/* ---------- Runtime error ---------- */
/* A *hard* runtime error (div-by-zero, bounds, nil receiver, …) is fatal, full
 * stop: print `file:line: runtime error: msg` exactly like the VM's driver
 * (driver.c) and exit(1). Audit §5.2: this used to longjmp whenever a try
 * context was armed, so a function that both used `?` and hit a runtime error
 * returned a stale astra_error_value instead — the program printed the error
 * and then kept running with `nil`, exit 0, while the VM and zig aborted with
 * exit 1. The setjmp context exists for one thing only: propagating `?`
 * (none/err), which goes through astra_try_unwind() below. */
static inline void astra_runtime_error(const char *msg) {
    fprintf(stderr, "%s:%u: runtime error: %s\n", astra_file, astra_line, msg);
    exit(1);
}

/* The `?` none/err unwind: the only longjmp into a try context. Reached
 * exclusively from ASTRA_TRY_UNWRAP, whose landing pad is the function
 * prologue's ASTRA_TRY_CONTEXT() (or the module-level one), so the context is
 * always armed when this runs — `astra_error_active` doubles as the guard
 * against an unarmed longjmp (undefined behaviour), mirroring the VM's
 * frame_count == 0 check on its TRY_UNWRAP none/err arms. */
static inline void astra_try_unwind(void) {
    if (!astra_error_active)
        astra_runtime_error("try operator outside function");
    longjmp(astra_error_jmp, 1);
}

/* ---------- Bounds-checked array access ----------
 *
 * The only way in from generated code. Indexing `elems[]` directly made an
 * out-of-bounds index a *silent wrong value* on read (the VM stops with
 * "index 5 out of bounds (len 3)") and an out-of-bounds heap write on
 * assignment — ASan-confirmed corruption from nothing worse than a bad index in
 * a .astra file. The message is worded like the VM's so that the two backends
 * stay comparable. */
static inline void astra_array_bounds(AstraArray *a, int64_t idx) {
    /* Defensive: every caller (codegen.c INDEX/SET_INDEX) now guards its
     * receiver first, so NULL cannot arrive — wording matches what those
     * guards print for an AST_ARRAY with a NULL pointer, i.e. what vm.c says
     * for VAL_ARRAY with a NULL pointer: "cannot index array" (audit §5.3). */
    if (!a)
        astra_runtime_error("cannot index array");
    if (idx < 0 || idx >= a->len) {
        char msg[96];
        snprintf(msg, sizeof(msg), "index %ld out of bounds (len %ld)",
                 (long)idx, (long)a->len);
        astra_runtime_error(msg);
    }
}

static inline AstraValue astra_array_get(AstraArray *a, int64_t idx) {
    astra_array_bounds(a, idx);
    return a->elems[idx];
}

static inline void astra_array_set(AstraArray *a, int64_t idx, AstraValue val) {
    astra_array_bounds(a, idx);
    a->elems[idx] = val;
}

/* Bounds-checked one-byte string index — vm.c OPCODE_INDEX's string arm
 * (DEC-013 `s[i]`): same receiver guard, same `index i out of bounds (len n)`
 * wording as the array path, then a fresh 1-byte string so the value owns its
 * copy (astra_string_new copies). */
static inline AstraValue astra_string_get(AstraString *s, int64_t idx) {
    if (!s)
        astra_runtime_error("cannot index string"); /* defensive; the caller guards */
    if (idx < 0 || idx >= s->len) {
        char msg[96];
        snprintf(msg, sizeof(msg), "index %ld out of bounds (len %ld)",
                 (long)idx, (long)s->len);
        astra_runtime_error(msg);
    }
    return astra_string_new(s->data + idx, 1);
}

/* ---------- Bounds-checked push ----------
 *
 * The mirror of the VM's vm_push() guard. Every push in generated code grows
 * `sp`, and an unchecked `frame[sp] = ...; sp++;` let a program that recurses
 * deeply enough write past the end of the frame array — an ASan-confirmed
 * stack-buffer-overflow in generated C. Routing every push through this macro
 * makes the frame a bounded resource with a diagnostic, exactly like the VM
 * (vm_push refuses to grow the stack past VM_STACK_SIZE).
 *
 * Note the bound is on the *absolute* slot, not on `sp`: inside a function,
 * `frame` points into the middle of astra_frame (the caller passed
 * `astra_frame + _fn_slot`), so comparing `sp` alone would happily allow
 * frame_base + sp to run off the end. */
#define ASTRA_PUSH(frame, sp, val) do {                                          \
        if ((size_t)((frame) - astra_frame) + (size_t)(sp) >= ASTRA_FRAME_SIZE) { \
            astra_line = 0; /* VM reports stack overflow on line 0 */             \
            astra_runtime_error("stack overflow");                               \
        }                                                                        \
        (frame)[(sp)] = (val);                                                   \
        (sp)++;                                                                  \
    } while (0)

/* ---------- Global error state ---------- */

/* The operand stack of the generated program.
 *
 * It is one global array shared by every generated function: a call passes
 * `astra_frame + _fn_slot`, i.e. a pointer into the middle of it, which is how
 * the C backend mimics the VM's slot addressing. Declaring it here rather than
 * as a local of astra_module_main is what lets ASTRA_PUSH know where a frame
 * starts and therefore how much room is actually left. */
AstraValue astra_frame[ASTRA_FRAME_SIZE];

jmp_buf    astra_error_jmp;
int        astra_error_active;
AstraValue astra_error_value;

const char *astra_file = "<generated>";
unsigned    astra_line = 0;

/* User-function frames currently live, for the ASTRA_CALL_DEPTH guard. BSS
 * starts it at zero and the generated code bumps it around each user call
 * (codegen.c OPCODE_CALL); a runtime error longjmps out and the process
 * exits, so the counter never needs to unwind on the error path. */
int         astra_depth = 0;

/* ---------- Module init/cleanup ---------- */
static inline void astra_runtime_init(void) {
    /* nothing to init yet */
}

static inline void astra_runtime_cleanup(void) {
    /* nothing to cleanup yet */
}

#endif /* ASTRA_CODEGEN_RUNTIME_H */
