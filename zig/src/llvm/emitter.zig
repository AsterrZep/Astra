//! Emisor LLVM (Fase LLVM, LLVM_BACKEND_PLAN.md §6).
//!
//! Convierte el AST plano ya verificado por el typechecker en LLVM IR textual
//! para el subconjunto escalar: literales int/bool/float/string, identificadores,
//! `let`/`const` (locales y de módulo), asignación, aritmética i64 y f64 con
//! los mismos guards que el VM, `+` de strings (concat por contenido),
//! comparaciones, `&&`/`||`/`!`, `if` (sentencia y expresión vía phi), `while`,
//! funciones con recursión, `return`, `print`, Option/Result (`some`/`none`/
//! `ok`/`err`, `match` sobre variantes builtin/literales, `?`), `match` como
//! expresión (phi de brazos), closures (M1.d): lambdas `|x: i32| -> i32 { }`
//! como valores de primer orden con captura por valor, y arrays (M2.a) como
//! objetos homogéneos `{ i64 len; i32 elem_pty; i32 pad; <elems> }` con
//! identidad compartida, bounds check y lectura/escritura por índice.
//!
//! Modelo de valores: escalares sin boxing — `i64` para todos los tipos enteros
//! de Astra (el VM almacena int64 completo), `i8` 0/1 para bool, `f64` para
//! floats — más dos tipos con heap: `str_`, puntero al bloque
//! `{ i64 len; [len+1 x i8] data }` (longitud explícita como el par (str, len)
//! del VM, soporta NULs intercalados, §2.14), y `boxed_` (Option/Result),
//! puntero a `{ i32 tag; i32 ptype; i64 payload }` con `none` como NULL: tag y
//! payload se leen dinámicamente como en el VM, porque el typechecker admite
//! aliasing Tier-2 (ok/err donde se esperaba some/none).
//! El typechecker exige tipos de operandos idénticos (`type_eq`) en
//! aritmética/comparación/asignación/argumentos, así que el emisor no necesita
//! coerción int↔float: si ve operandos de distinto tipo es un bug del checker.
//! El boxing de arrays/structs/enums de usuario llega con M2. Los guards de
//! div/mod/shift se emiten en línea y delegan el error en `astra_llvm_fail`,
//! que reimprime `file:line: runtime error: msg` con el runtime compartido del
//! seed — así la ruta LLVM no deriva en un tercer formato de error.
//!
//! Todo lo que está fuera de alcance se rechaza con `diagnostics.emit` y sale
//! limpio (exit 1) sin escribir IR: el emisor nunca produce un módulo a medias.

const std = @import("std");
const ast = @import("../ast/ast.zig");
const diagnostics = @import("../diagnostics.zig");
const tc_types = @import("../typechecker/types.zig");
const c = @import("c_api.zig").c;
const target_mod = @import("target.zig");
const debug_mod = @import("debug.zig");

/// Tipos escalares que el subconjunto actual representa sin boxing, más los
/// tipos con heap: `i64` para todos los tipos enteros de Astra, `bool` como
/// `i8` 0/1, `f64` para floats, `str_` como puntero al bloque
/// `{ i64 len; [len+1 x i8] data }`, `boxed_` (Option/Result) como puntero a
/// `{ i32 tag; i32 ptype; i64 payload }` (M1), `fn_` (funciones de primer
/// orden, M1.d) como puntero al objeto `{ ptr code; ptr env }`, `arr_`
/// (M2.a) como puntero al objeto `{ i64 len; i32 elem_pty; i32 pad; <elems> }`
/// — identidad compartida, igual que el handle del VM — y `struct_` (M2.b)
/// como puntero al objeto `{ ptr def; <campos en slots de 8 bytes> }` y
/// `enum_` (M2.c) como puntero al objeto
/// `{ ptr def; i32 variant; i32 kind; <payload@16> }` (kind 0 = nombre sin
/// payload / patrón, kind 1 = data construido — los dos kinds del VM).
const Ty = enum { i64_, bool_, f64_, str_, boxed_, pair_, fn_, arr_, struct_, enum_ };

/// Un payload puede vivir dentro de un par Option/Result sin heap (M6.c):
/// escalares `i32`/`i64`/`f64`/`bool` y — c.2 — `string`, cuyo puntero
/// viaja como bits en el i64 del par (`toBits`/`fromBits`). El resto de
/// payloads puntero (arrays, structs, enums, funciones) siguen en la caja.
fn isPairPayload(ty: Ty) bool {
    return switch (ty) {
        .i64_, .f64_, .bool_, .str_ => true,
        else => false,
    };
}

/// Un valor emitido: su representación LLVM y su tipo. Las expresiones sin
/// valor (void: `print`, `while`, `let` de módulo…) devuelven `null`.
/// `payload_ty` es el tipo estático del contenido: para un `boxed_` es el `T`
/// de `T?`/`some(x)` (bindings de `match`, `?`); para un `fn_` el tipo de
/// retorno (null = void, lo que la llamada dinámica arma en el sitio); para
/// un `arr_` el tipo de sus elementos (índices, bounds y print).
/// `sname` es el nombre del struct cuando el valor es un `struct_` (también
/// cuando un `boxed_`/`fn_`/`arr_` lo transporta como payload/retorno): los
/// campos se resuelven contra el layout con ese nombre. Límite documentado:
/// los literales de array de structs y las lambdas con retorno struct anotado
/// sólo propagan el `Ty` (sin nombre), así que el acceso a campo sobre ellos
/// se rechaza honestamente.
/// `payload_inner` es el metadata de elemento del payload (M13): cuando un
/// `boxed_`/`pair_` transporta un array como payload, `payload_ty` es
/// `.arr_` y `payload_inner` el tipo de sus elementos — es lo que el binding
/// de `match some(x)` y `?` necesitan para que `x[0]` funcione. Sólo se
/// propaga UNA capa (a[0][1] sigue rechazado, como documenta AGENTS.md).
const Val = struct {
    ref: c.LLVMValueRef,
    ty: Ty,
    payload_ty: ?Ty = null,
    payload_inner: ?Ty = null,
    sname: ?[]const u8 = null,
    // DEC-056: Result<T, E> carries the E shape alongside the ok payload so
    // `match err(e)` can bind `e` with its declared type.
    err_payload_ty: ?Ty = null,
    err_payload_inner: ?Ty = null,
    err_sname: ?[]const u8 = null,
};

const FnInfo = struct {
    val: c.LLVMValueRef,
    /// Tipo de función LLVM, cacheado para `LLVMBuildCall2`.
    fty: c.LLVMTypeRef,
    /// `true` cuando la función devuelve un escalar (falso = void).
    returns_value: bool,
    ret_ty: ?Ty,
    /// Payload del retorno `T?` (el `T`), para `?` y match sobre su resultado.
    ret_payload: ?Ty = null,
    /// Elemento del retorno cuando el payload es un array (M13): el binding
    /// de `match some(x)`/`?` sobre el resultado de la llamada lo necesita
    /// para `x[0]`.
    ret_payload_inner: ?Ty = null,
    /// Nombre de struct si el retorno es `struct_` (resultado de una
    /// llamada dinámica vía `fn_` conserva su forma para el acceso a campo).
    ret_sname: ?[]const u8 = null,
    ret_err_ty: ?Ty = null,
    ret_err_payload_inner: ?Ty = null,
    ret_err_sname: ?[]const u8 = null,
    /// Tipos declarados de los parámetros (M6.c): el sitio de llamada coacciona
    /// cada argumento a la forma declarada — un par `T?` escalar viaja como par
    /// y una caja cargada de un contenedor se desempaqueta antes de entrar.
    params: []const ParamInfo = &.{},
};

const ParamInfo = struct { ty: Ty, payload: ?Ty = null, payload_inner: ?Ty = null };

const GlobalInfo = struct { val: c.LLVMValueRef, ty: Ty, payload_ty: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null, err_payload_ty: ?Ty = null, err_payload_inner: ?Ty = null, err_sname: ?[]const u8 = null };
const Local = struct { alloca: c.LLVMValueRef, ty: Ty, payload_ty: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null, err_payload_ty: ?Ty = null, err_payload_inner: ?Ty = null, err_sname: ?[]const u8 = null };
/// Local con dueño (parámetro, `let`, binding de match o variable de `for`):
/// su alloca guarda una referencia y el frame la libera al salir. Las allocas
/// se crean una vez por emisión; en bucles el store libera el valor anterior.
/// `payload` importa para pares (c.2): el refcount del slot es el de su
/// payload puntero, no el par.
const OwnedSlot = struct { alloca: c.LLVMValueRef, ty: Ty, payload: ?Ty = null };
/// Binding temporal para la inferencia de la firma de un `fn` sin `->`:
/// declareFn corre antes de emitir el cuerpo, así que los `let` de dentro no
/// están en el scope real. Se resuelven aquí solo para tipos (nunca para
/// valores), con la última declaración ganando (conservador).
const InferBinding = struct { ty: Ty, payload: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null };
const InferredRet = struct { ty: Ty, payload: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null };
const RetScan = struct { ty: ?Ty = null, node: ?u32 = null, conflict: bool = false, bare: bool = false };

/// Una llamada de un cuerpo genérico renombrada a su instancia (Phase 2.4
/// step 2b): el cuerpo es compartido por todas las instancias, así que el
/// callee se resuelve por nodo mientras se emite cada wrapper.
pub const Rewrite = struct { callee: u32, name: []const u8 };

/// Una instanciación materializada de una fn genérica, con sus rewrites.
pub const Instance = struct { wrapper: u32, rewrites: []const Rewrite };

/// Una instanciación de un struct genérico (Phase 2.4 step 3b): layout
/// propio por instancia (los ptypes de print/eq difieren), nombre de fuente
/// para el descriptor (el VM imprime `Box { ... }`, no `Box<i32> { ... }`).
pub const StructInstance = struct {
    name: []const u8,
    source_name: []const u8,
    /// Nodo de la declaración fuente (diagnósticos).
    decl: u32 = 0,
    fields: []const tc_types.Field,
};

/// Una captura de closure: su nombre, el tipo estático con el que se lee del
/// env (i64 bits) y su índice en el env de la lambda. Los closures capturan
/// por valor (ARCHITECTURE.md §30.5, audit §7.11): el sitio de creación
/// snapshota los valores actuales en un array heap que sobrevive al frame
/// que los produjo — ni el reasignar la variable después alcanza al closure,
/// ni la salida del frame rompe el env.
const CapSlot = struct { name: []const u8, ty: Ty, payload_ty: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null, index: u32 = 0 };
const CaptureScope = std.ArrayListUnmanaged(CapSlot);

/// Un campo en el layout de un struct.
const StructField = struct { name: []const u8, ty: Ty, payload: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null };

/// Layout de un struct (M2.b): campos en ORDEN DE DECLARACIÓN, cada uno en un
/// slot de 8 bytes desde offset 8 — offset 0 del objeto = puntero al
/// descriptor estático `AstraLLVMStructDef` del runtime, que es lo que
/// print/eq leen del propio objeto (como s->def en el VM). `def` es el
/// global LLVM del descriptor, emitido al registrar el layout.
const StructLayout = struct { fields: []StructField, def: c.LLVMValueRef, size: i64 };

/// Una variante de enum: nombre, sus slots de payload (tipos de la
/// anotación de la declaración) y la constante kind-0 de
/// `Enum.Variant` (objeto estático `{ def, idx, kind=0 }` — el VAL_ENUM del
/// VM para accesos unit y patrones de match).
const EnumVariantLayout = struct { name: []const u8, fields: []StructField, unit_const: c.LLVMValueRef };

/// Layout de un enum (M2.c): descriptor `AstraLLVMEnumDef` + variantes.
const EnumLayout = struct { name: []const u8, variants: []EnumVariantLayout, def: c.LLVMValueRef };

/// Dónde vive un nombre de variante (para el constructor pelón `Circle(x)`:
/// el seed busca en TODOS los enums y devuelve el primero — emitter.c
/// find_enum_by_variant —, así que guardamos sólo la primera aparición).
const VariantRef = struct { enum_name: []const u8, index: usize };

/// Contexto de loop activo para break/continue (M2.d): la salida y el
/// objetivo de `continue` (el incremento de un `for`, la condición de un
/// `while` — el seed: loop_start en NODE_WHILE, post-del-cuerpo en NODE_FOR).
const LoopCtx = struct { break_bb: c.LLVMBasicBlockRef, continue_bb: c.LLVMBasicBlockRef };

/// Análisis de variables libres para closures (réplica de collect_free_vars
/// del seed, emitter.c §347): recorre un cuerpo de lambda y recolecta los
/// nombres que resuelven al scope ENCLOSING (locales o capturas actuales) y
/// no están ligados dentro de la lambda. Las lambdas anidadas contribuyen
/// con sus propios nombres libres — un nombre libre a cualquier profundidad
/// debe ser alcanzable desde el env del lambda más externo, porque los
/// sitios de creación internos lo leen por GET_LOCAL/GET_CAPTURE del frame
/// que los contiene. Las `fn` declaradas se saltan: sólo las lambdas
/// capturan y un cuerpo de fn anidada resuelve sus nombres libres como
/// globales.
const FreeVars = struct {
    em: *Emitter,
    names: std.ArrayListUnmanaged([]const u8) = .empty,
    marks: std.ArrayListUnmanaged(usize) = .empty,
    caps: CaptureScope = .empty,
    overflow: bool = false,

    fn deinit(fv: *FreeVars) void {
        const a = fv.em.a;
        fv.names.deinit(a);
        fv.marks.deinit(a);
        fv.caps.deinit(a);
    }

    fn pushScope(fv: *FreeVars) void {
        fv.marks.append(fv.em.a, fv.names.items.len) catch @panic("OOM");
    }
    fn popScope(fv: *FreeVars) void {
        fv.names.items.len = fv.marks.pop().?;
    }
    fn bind(fv: *FreeVars, name: []const u8) void {
        fv.names.append(fv.em.a, name) catch @panic("OOM");
    }
    fn bound(fv: *FreeVars, name: []const u8) bool {
        var i = fv.names.items.len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, fv.names.items[i], name)) return true;
        }
        return false;
    }
    fn ref(fv: *FreeVars, name: []const u8) void {
        if (fv.bound(name)) return;
        // Una captura iff el scope enclosing puede suministrarla (local o
        // captura propia). Cualquier otro nombre es global y se queda global.
        const em = fv.em;
        var ty: ?Ty = null;
        var pty: ?Ty = null;
        var pin: ?Ty = null;
        var sn: ?[]const u8 = null;
        if (em.lookupLocal(name)) |l| {
            ty = l.ty;
            pty = l.payload_ty;
            pin = l.payload_inner;
            sn = l.sname;
        } else if (em.lookupCapture(name)) |cp| {
            ty = cp.ty;
            pty = cp.payload_ty;
            pin = cp.payload_inner;
            sn = cp.sname;
        } else return;
        for (fv.caps.items) |cp2| {
            if (std.mem.eql(u8, cp2.name, name)) return;
        }
        if (fv.caps.items.len >= 16) {
            fv.overflow = true;
            return;
        }
        fv.caps.append(em.a, .{ .name = name, .ty = ty.?, .payload_ty = pty, .payload_inner = pin, .sname = sn }) catch @panic("OOM");
    }

    fn walk(fv: *FreeVars, idx: u32) void {
        const em = fv.em;
        switch (em.tree.node(idx)) {
            .identifier => |nm| fv.ref(nm),
            .binary_expr => |b| {
                fv.walk(b.left);
                fv.walk(b.right);
            },
            .unary_expr => |u| fv.walk(u.operand),
            .call_expr => |cl| {
                fv.walk(cl.callee);
                for (em.tree.extraSlice(cl.args)) |ai| fv.walk(ai);
            },
            .index_expr => |ix| {
                fv.walk(ix.object);
                fv.walk(ix.index);
            },
            .array_literal => |list| for (em.tree.extraSlice(list)) |e| fv.walk(e),
            .range_expr => |r| {
                if (r.start_node) |s| fv.walk(s);
                if (r.end_node) |e| fv.walk(e);
            },
            .struct_literal => |sl| {
                for (em.tree.extraSlice(sl.fields)) |fi| fv.walk(em.tree.node(fi).struct_init_field.value);
            },
            .field_access => |fa| fv.walk(fa.object),
            .some_expr, .ok_expr, .err_expr, .try_expr => |inner| fv.walk(inner),
            .none_expr, .nil_literal, .int_literal, .float_literal, .string_literal, .bool_literal, .break_stmt, .continue_stmt => {},
            .block => |blk| {
                fv.pushScope();
                for (em.tree.extraSlice(blk.stmts)) |s| fv.walk(s);
                if (blk.tail) |t| fv.walk(t);
                fv.popScope();
            },
            .expr_stmt => |inner| fv.walk(inner),
            .if_expr => |ie| {
                fv.walk(ie.cond);
                fv.walk(ie.then_block);
                if (ie.else_block) |eb| fv.walk(eb);
            },
            .while_expr => |we| {
                fv.walk(we.cond);
                fv.walk(we.body);
            },
            .for_expr => |fe| {
                fv.walk(fe.iter);
                fv.pushScope();
                fv.bind(fe.var_name);
                fv.walk(fe.body);
                fv.popScope();
            },
            .match_expr => |me| {
                fv.walk(me.target);
                for (em.tree.extraSlice(me.arms)) |ai| {
                    const arm = em.tree.node(ai).match_arm;
                    fv.pushScope();
                    fv.walkPattern(arm.pattern);
                    if (arm.guard) |g| fv.walk(g);
                    fv.walk(arm.body);
                    fv.popScope();
                }
            },
            .return_stmt => |v| if (v) |vi| fv.walk(vi),
            .assignment => |as| {
                // El target es una escritura, pero se resuelve como lectura:
                // asignar a un nombre capturado debe diagnosticarse, y para
                // eso el body emitter lo encuentra en el set de capturas.
                switch (em.tree.node(as.target)) {
                    .identifier => |nm| fv.ref(nm),
                    else => fv.walk(as.target),
                }
                fv.walk(as.value);
            },
            .compound_assignment => |ca| {
                switch (em.tree.node(ca.target)) {
                    .identifier => |nm| fv.ref(nm),
                    else => fv.walk(ca.target),
                }
                fv.walk(ca.value);
            },
            .fn_decl => |fd| fv.bind(fd.name),
            .lambda_expr => |lm| {
                fv.pushScope();
                for (em.tree.extraSlice(lm.params)) |pi| fv.bind(em.tree.node(pi).param.name);
                fv.walk(lm.body);
                fv.popScope();
            },
            .var_decl, .const_decl => |vd| {
                if (vd.value) |v| fv.walk(v);
                fv.bind(vd.name);
            },
            else => {},
        }
    }

    fn walkPattern(fv: *FreeVars, pat: u32) void {
        const em = fv.em;
        switch (em.tree.node(pat)) {
            .pattern_bind => |nm| fv.bind(nm),
            .pattern_variant_bind => |vb| {
                for (em.tree.extraSlice(vb.bindings)) |bi| fv.bind(em.tree.node(bi).pattern_bind);
            },
            .pattern_builtin_variant => |bv| if (bv.payload) |p| fv.walkPattern(p),
            .pattern_or => |list| for (em.tree.extraSlice(list)) |sp| fv.walkPattern(sp),
            else => {},
        }
    }
};

/// Números de tag/ptype del contrato emisor↔runtime (astra_runtime_llvm.c):
/// el tag sigue la numeración de TAG_IS del VM y el `none` es NULL.
const TAG_OK: u32 = 0;
const TAG_ERR: u32 = 1;
const TAG_SOME: u32 = 2;
/// `none` es el VAL_NIL del VM: hoy la caja NULL y, en el par sin heap de
/// M6.c, `{ tag = 3, payload = 0 }` (el runtime no tiene cuarta variante de
/// impresión, así que una caja con tag 3 nunca se construye).
const TAG_NONE: u32 = 3;
/// Límite de globales de la VM (vm.zig VM_MAX_GLOBALS): una 257ª
/// declaración de nivel superior aborta en runtime — emitModuleMain emite el
/// mismo trap en el mismo orden de fuente.
const VM_MAX_GLOBALS: u32 = 256;
/// Límite de profundidad de llamada (vm.zig VM_CALL_DEPTH, espejo del
/// ASTRA_CALL_DEPTH del backend C): la llamada 1025 aborta con
/// `call depth exceeded` en el sitio de llamada (DEC-042).
const VM_CALL_DEPTH: u64 = 1024;
const PTY_BOOL: u32 = 1;
const PTY_I64: u32 = 2;
const PTY_F64: u32 = 3;
const PTY_STR: u32 = 4;
const PTY_BOXED: u32 = 5;
/// Elemento/contenido de array dentro de una caja o del header de otro array
/// (contrato con el runtime: 1=bool 2=i64 3=f64 4=str 5=boxed 6=array
/// 7=struct).
const PTY_ARRAY: u32 = 6;
const PTY_STRUCT: u32 = 7;
/// Valor de enum (payload dentro de cajas, slots de payload y elementos de
/// array) — contrato con el runtime (M2.c).
const PTY_ENUM: u32 = 8;
/// Valor-función (objeto `{ code, env }`) dentro de cajas, payloads y arrays:
/// el VM lo imprime `<fn>` y lo compara por identidad (value_eq VAL_FN).
const PTY_FN: u32 = 9;

/// Kind del header de refcount que precede a cada objeto heap (contrato con
/// astra_runtime_llvm.c): STR/BOX/ARR/STRUCT/ENUM/FN/ENV. Los objetos
/// estáticos (literales de string, constantes kind-0 de enum) llevan el mismo
/// header con rc = -1 (inmortal), así que liberarlos es un no-op uniforme.
const KIND_STR: u32 = 1;
const KIND_BOX: u32 = 2;
const KIND_ARR: u32 = 3;
const KIND_STRUCT: u32 = 4;
const KIND_ENUM: u32 = 5;
const KIND_FN: u32 = 6;
const KIND_ENV: u32 = 7;
/// Header inmortal: rc = -1 (i32) y kind = -1; `release`/`retain` lo ignoran.
const HDR_IMMORTAL: i64 = -1;
/// Tamaño del objeto closure con metadatos de capturas (`{ code, env,
/// cap_ptypes, ncaps }`): lo lee el destructor del runtime.
const FN_OBJ_SIZE: i64 = 32;

/// Offset de los elementos inline en un objeto array (`{ i64 len; i32
/// elem_pty; i32 pad; <elems> }`, M2.a).
const ARR_HDR: i64 = 16;

/// Espejo de VM_STACK_SIZE (vm.c) / ASTRA_FRAME_SIZE (codegen_runtime.h): el
/// operand stack de la VM es único (8192 slots compartidos entre frames —
/// DEC-042) y un literal con más elementos que el presupuesto lo desborda.
const VM_STACK_SIZE: usize = 8192;

pub const Emitter = struct {
    a: std.mem.Allocator,
    tree: *const ast.Tree,
    file: []const u8,
    /// Nombre de archivo terminado en '\0', para `LLVMBuildGlobalStringPtr`.
    file_z: [*:0]const u8,
    diag: ?*diagnostics.Sink = null,
    error_count: u32 = 0,

    ctx: c.LLVMContextRef,
    mod: c.LLVMModuleRef,
    builder: c.LLVMBuilderRef,

    /// DWARF (M4.c), sólo con `--debug-info`: `dbg_scope` es el DISubprogram
    /// de la función en curso y `dbg_in_fn` separa los cuerpos de función del
    /// código de nivel superior (declaraciones de globales, `@main`), que se
    /// emite sin location.
    dbg: ?*debug_mod.DebugInfo = null,
    dbg_scope: c.LLVMMetadataRef = undefined,
    dbg_in_fn: bool = false,
    debug_wanted: bool = false,
    debug_optimized: bool = false,

    /// `--fast-math` (M6.b): marcar toda aritmética FP con los flags
    /// fast-math. Opt-in; sin él el IR no cambia ni un byte.
    fast_math: bool = false,

    /// Sanitizer (M4.d), sólo con `--sanitize=TYPE`.
    sanitizer: ?Sanitizer = null,

    /// Triple de destino (M5), sólo con `--target=<triple>`: si está fijado,
    /// el módulo lleva ese triple y su datalayout en vez de los del host, y el
    /// objeto emitido apunta a ese target cruzado. Null = host (el default).
    target_triple: ?[:0]const u8 = null,
    /// TargetData del destino (creado en `setTarget`), para calcular offsets de
    /// struct según el datalayout real (p. ej. el puntero de 4 bytes en wasm32
    /// vs 8 en el host). Vive mientras el emisor (se libera en `deinit`).
    target_td: ?c.LLVMTargetDataRef = null,

    t_i1: c.LLVMTypeRef,
    t_i8: c.LLVMTypeRef,
    t_i32: c.LLVMTypeRef,
    t_i64: c.LLVMTypeRef,
    t_f64: c.LLVMTypeRef,
    t_ptr: c.LLVMTypeRef,
    t_void: c.LLVMTypeRef,
    /// `{ i8 tag; i64 payload }` (M6.c): Option/Result con payload escalar
    /// vive como par valor en SSA — sin heap — en params/rets/lets de las
    /// funciones nombradas.
    t_optpair: c.LLVMTypeRef,

    // Externos del runtime (astra_runtime_llvm.c).
    r_set_file: c.LLVMValueRef,
    r_init: c.LLVMValueRef,
    r_cleanup: c.LLVMValueRef,
    r_fail: c.LLVMValueRef,
    r_print_begin: c.LLVMValueRef,
    r_print_i64: c.LLVMValueRef,
    r_print_f64: c.LLVMValueRef,
    r_print_bool: c.LLVMValueRef,
    r_print_str: c.LLVMValueRef,
    r_print_fn: c.LLVMValueRef,
    r_print_end: c.LLVMValueRef,
    // Operaciones de string (M1): concat con `+` e igualdad por contenido.
    r_str_concat: c.LLVMValueRef,
    r_str_eq: c.LLVMValueRef,
    r_str_order_fail: c.LLVMValueRef,
    // Índice de string `s[i]` (DEC-013, PR1): bounds check + string de 1 byte.
    r_str_index: c.LLVMValueRef,
    // Option/Result boxed (M1): construcción, print, igualdad y el fallo
    // dinámico de ordenación ("cannot compare some and some").
    r_wrap: c.LLVMValueRef,
    r_print_boxed: c.LLVMValueRef,
    r_boxed_eq: c.LLVMValueRef,
    r_boxed_order_fail: c.LLVMValueRef,
    // Refcount (v1): toda asignación heap pasa por el runtime, que antepone
    // un header {rc, kind}; retain/release lo gestionan y tmp_* registra los
    // valores frescos para liberarlos al final de la sentencia.
    r_alloc: c.LLVMValueRef,
    r_retain: c.LLVMValueRef,
    r_release: c.LLVMValueRef,
    r_tmp_mark: c.LLVMValueRef,
    r_tmp_push: c.LLVMValueRef,
    r_tmp_clear: c.LLVMValueRef,
    r_print_array: c.LLVMValueRef,
    r_index_fail: c.LLVMValueRef,
    r_index_nil_fail: c.LLVMValueRef,
    r_print_struct: c.LLVMValueRef,
    r_struct_eq: c.LLVMValueRef,
    r_print_enum: c.LLVMValueRef,
    r_enum_eq: c.LLVMValueRef,
    r_array_eq: c.LLVMValueRef,
    // `len(x)` sobre una caja/par (DEC-013): nombre dinámico ok/err/some/nil
    // para el mensaje `cannot take length of <tipo>` del VM.
    r_len_fail: c.LLVMValueRef,
    // `to_string(x)` (DEC-014): entero → string fresco; el fallo dinámico
    // nombra el valor como el VM (`to_string expects an int, got <tipo>`).
    r_to_string: c.LLVMValueRef,
    r_to_string_fail: c.LLVMValueRef,
    // `read_file(path)` (DEC-014): abre y lee en un string fresco; el fallo
    // dinámico nombra el valor (`expected string path, got <tipo>`).
    r_read_file: c.LLVMValueRef,
    r_read_file_fail: c.LLVMValueRef,
    // `ord(s)` / `substr(s, start, len)` (DEC-018): primer byte y subcadena
    // en un valor fresco; los fallos dinámicos nombran el valor como el VM
    // (`ord expects a string, got <tipo>`, `substr expects an int, got …`).
    r_ord: c.LLVMValueRef,
    r_ord_fail: c.LLVMValueRef,
    r_substr: c.LLVMValueRef,
    r_substr_str_fail: c.LLVMValueRef,
    r_substr_int_fail: c.LLVMValueRef,
    // `push(arr, v)` / `str_to_int(s)` (DEC-019): array nuevo con el elemento
    // retenido y decimal → i64; los fallos nombran el valor como el VM
    // (`push expects an array, got <tipo>`, `push element has type <X>,
    // expected <Y>`, `str_to_int: invalid integer literal '<s>'`).
    r_push: c.LLVMValueRef,
    r_copy: c.LLVMValueRef,
    r_push_fail: c.LLVMValueRef,
    r_push_elem_fail: c.LLVMValueRef,
    r_str_to_int: c.LLVMValueRef,
    r_str_to_int_fail: c.LLVMValueRef,
    // `chr(i)` / `read_line()` (DEC-020): i64 → string de 1 byte (la inversa
    // de ord) y una línea de stdin; los fallos de rango/EOF viven en el runtime.
    r_chr: c.LLVMValueRef,
    r_chr_fail: c.LLVMValueRef,
    r_read_line: c.LLVMValueRef,

    fns: std.StringHashMap(FnInfo),
    globals: std.StringHashMap(GlobalInfo),
    /// Layouts de structs registrados (nivel superior; pasada previa al
    /// emit). Las anotaciones y los accesos a campo se resuelven aquí.
    structs: std.StringHashMap(StructLayout),
    /// Layouts de enums de usuario (M2.c): variantes, payloads y descriptores.
    enums: std.StringHashMap(EnumLayout),
    /// `type Name = Type` aliases, resolved when mapping AST annotations.
    aliases: std.StringHashMap(u32),
    /// Nombre de variante → enum + índice (constructores pelones `Circle(x)`).
    variant_map: std.StringHashMap(VariantRef),
    /// Contextos de loop activos (break/continue).
    loops: std.ArrayListUnmanaged(LoopCtx) = .empty,
    scopes: std.ArrayListUnmanaged(std.StringHashMap(Local)) = .empty,
    /// Pila de scopes de capturas: una entrada por lambda en cuyo cuerpo se
    /// esté compilando. Los nombres de un cuerpo se resuelven primero como
    /// locales (params/lets) y luego contra esta pila (§30.5).
    captures: std.ArrayListUnmanaged(CaptureScope) = .empty,
    lambda_seq: u32 = 0,

    // Función que se emite actualmente (para allocas y bloques).
    cur_fn: c.LLVMValueRef = undefined,
    cur_returns_value: bool = false,
    /// Forma del retorno de la función actual (`T?` → par o caja, con su
    /// payload): `return`, la cola del cuerpo y la propagación de `?` coaccionan
    /// el valor a esta forma. Una lambda guarda/restaura este campo.
    cur_ret: ?Annot = null,
    /// Locales con dueño del frame actual (parámetros y bindings incluidos):
    /// se liberan en cada return y al caer el cuerpo. Una lambda guarda y
    /// restaura estos dos campos como hace con `scopes`.
    frame_owned: std.ArrayListUnmanaged(OwnedSlot) = .empty,
    /// Mark de temporales tomado al entrar en el frame (SSA i64 dominante).
    frame_mark: ?c.LLVMValueRef = null,
    /// Scope temporal de `let` para la inferencia de firma de las fn sin `->`
    /// (ver `inferFnRet`). Solo lo consultan los `infer*`; nunca la emisión.
    infer_tmp: ?*const std.StringHashMapUnmanaged(InferBinding) = null,
    /// Instancias genéricas del checker (Phase 2.4 step 2b): mientras se
    /// emite el cuerpo de un wrapper, `current_instance` renombra los callees
    /// registrados en sus rewrites.
    instances: []const Instance = &.{},
    current_instance: ?*const Instance = null,
    /// Layouts por instancia de struct genérico (Phase 2.4 step 3b).
    struct_instances: []const StructInstance = &.{},
    /// Contador de llamadas de usuario anidadas (guard `VM_CALL_DEPTH`): el
    /// VM rechaza la llamada 1025 con `call depth exceeded` y el C backend
    /// replica el mismo límite (ASTRA_CALL_DEPTH); esta ruta también.
    depth_global: c.LLVMValueRef = undefined,
    /// Kind ID de la metadata `!prof` (pesos de rama de los traps).
    prof_kind: u32 = 0,
    /// Contador para nombrar los globales de literales de string únicos.
    str_seq: u32 = 0,
    // `astra_module_main`: el código de nivel superior, invocado desde @main.
    module_main: c.LLVMValueRef = undefined,

    pub fn init(a: std.mem.Allocator, tree: *const ast.Tree, file: []const u8) *Emitter {
        const self = a.create(Emitter) catch @panic("OOM");
        const ctx = c.LLVMContextCreate();
        const mod = c.LLVMModuleCreateWithNameInContext("astra_llvm", ctx);
        const builder = c.LLVMCreateBuilderInContext(ctx);
        const t_i1 = c.LLVMInt1TypeInContext(ctx);
        const t_i8 = c.LLVMInt8TypeInContext(ctx);
        const t_i32 = c.LLVMInt32TypeInContext(ctx);
        const t_i64 = c.LLVMInt64TypeInContext(ctx);
        const t_f64 = c.LLVMDoubleTypeInContext(ctx);
        const t_ptr = c.LLVMPointerTypeInContext(ctx, 0);
        const t_void = c.LLVMVoidTypeInContext(ctx);
        // Par Option/Result sin heap (M6.c): { i8 tag; i64 payload }.
        const t_optpair = blk: {
            var pf = [_]c.LLVMTypeRef{ t_i8, t_i64 };
            break :blk c.LLVMStructTypeInContext(ctx, &pf, 2, 0);
        };
        const file_z = a.allocSentinel(u8, file.len, 0) catch @panic("OOM");
        @memcpy(file_z[0..file.len], file);
        self.* = .{
            .a = a,
            .tree = tree,
            .file = file,
            .file_z = file_z.ptr,
            .ctx = ctx,
            .mod = mod,
            .builder = builder,
            .t_i1 = t_i1,
            .t_i8 = t_i8,
            .t_i32 = t_i32,
            .t_i64 = t_i64,
            .t_f64 = t_f64,
            .t_ptr = t_ptr,
            .t_void = t_void,
            .t_optpair = t_optpair,
            .fns = std.StringHashMap(FnInfo).init(a),
            .globals = std.StringHashMap(GlobalInfo).init(a),
            .structs = std.StringHashMap(StructLayout).init(a),
            .enums = std.StringHashMap(EnumLayout).init(a),
            .aliases = std.StringHashMap(u32).init(a),
            .variant_map = std.StringHashMap(VariantRef).init(a),
            .r_set_file = undefined,
            .r_init = undefined,
            .r_cleanup = undefined,
            .r_fail = undefined,
            .r_print_begin = undefined,
            .r_print_i64 = undefined,
            .r_print_f64 = undefined,
            .r_print_bool = undefined,
            .r_print_str = undefined,
            .r_print_fn = undefined,
            .r_print_end = undefined,
            .r_str_concat = undefined,
            .r_str_eq = undefined,
            .r_str_order_fail = undefined,
            .r_str_index = undefined,
            .r_wrap = undefined,
            .r_print_boxed = undefined,
            .r_boxed_eq = undefined,
            .r_boxed_order_fail = undefined,
            .r_alloc = undefined,
            .r_retain = undefined,
            .r_release = undefined,
            .r_tmp_mark = undefined,
            .r_tmp_push = undefined,
            .r_tmp_clear = undefined,
            .r_print_array = undefined,
            .r_index_fail = undefined,
            .r_index_nil_fail = undefined,
            .r_print_struct = undefined,
            .r_struct_eq = undefined,
            .r_print_enum = undefined,
            .r_enum_eq = undefined,
            .r_array_eq = undefined,
            .r_len_fail = undefined,
            .r_to_string = undefined,
            .r_to_string_fail = undefined,
            .r_read_file = undefined,
            .r_read_file_fail = undefined,
            .r_ord = undefined,
            .r_ord_fail = undefined,
            .r_substr = undefined,
            .r_substr_str_fail = undefined,
            .r_substr_int_fail = undefined,
            .r_push = undefined,
            .r_copy = undefined,
            .r_push_fail = undefined,
            .r_push_elem_fail = undefined,
            .r_str_to_int = undefined,
            .r_str_to_int_fail = undefined,
            .r_chr = undefined,
            .r_chr_fail = undefined,
            .r_read_line = undefined,
        };
        self.declareRuntime();
        return self;
    }

    pub fn deinit(self: *Emitter) void {
        if (self.dbg) |d| d.deinit();
        if (self.target_td) |td| c.LLVMDisposeTargetData(td);
        c.LLVMDisposeBuilder(self.builder);
        c.LLVMDisposeModule(self.mod);
        c.LLVMContextDispose(self.ctx);
        self.fns.deinit();
        self.globals.deinit();
        self.aliases.deinit();
        for (self.scopes.items) |*s| s.deinit();
        self.scopes.deinit(self.a);
        self.frame_owned.deinit(self.a);
    }

    fn declareRuntime(self: *Emitter) void {
        self.r_set_file = self.declVoid("astra_llvm_set_file", &.{self.t_ptr});
        self.r_init = self.declVoid("astra_llvm_runtime_init", &.{});
        self.r_cleanup = self.declVoid("astra_llvm_runtime_cleanup", &.{});
        self.r_fail = self.declVoid("astra_llvm_fail", &.{ self.t_i32, self.t_ptr });
        self.r_print_begin = self.declVoid("astra_llvm_print_begin", &.{});
        self.r_print_i64 = self.declVoid("astra_llvm_print_i64", &.{self.t_i64});
        self.r_print_f64 = self.declVoid("astra_llvm_print_f64", &.{self.t_f64});
        self.r_print_bool = self.declVoid("astra_llvm_print_bool", &.{self.t_i32});
        self.r_print_str = self.declVoid("astra_llvm_print_str", &.{self.t_ptr});
        self.r_print_fn = self.declVoid("astra_llvm_print_fn", &.{self.t_ptr});
        self.r_print_end = self.declVoid("astra_llvm_print_end", &.{});
        // concat(line, a, b) devuelve el bloque nuevo; eq(a, b) → i32 0/1.
        self.r_str_concat = self.declRet(self.t_ptr, "astra_llvm_str_concat", &.{ self.t_i32, self.t_ptr, self.t_ptr });
        self.r_str_eq = self.declRet(self.t_i32, "astra_llvm_str_eq", &.{ self.t_ptr, self.t_ptr });
        // Ordenación de strings: siempre falla, pero escribe los nombres de
        // los operandos reales (un string nil dice `nil`, no `string`).
        self.r_str_order_fail = self.declVoid("astra_llvm_str_order_fail", &.{ self.t_i32, self.t_ptr, self.t_ptr });
        // `s[i]` (DEC-013): bounds check con los mensajes del VM + string de
        // 1 byte fresco (tmp push como el resultado de str_concat).
        self.r_str_index = self.declRet(self.t_ptr, "astra_llvm_str_index", &.{ self.t_i32, self.t_ptr, self.t_i64 });
        // wrap(line, tag, ptype, payload) → caja; eq por contenido; el fallo
        // de ordenación lleva ambos operandos para nombrarlos dinámicamente.
        self.r_wrap = self.declRet(self.t_ptr, "astra_llvm_wrap", &.{ self.t_i32, self.t_i32, self.t_i32, self.t_i64 });
        self.r_print_boxed = self.declVoid("astra_llvm_print_boxed", &.{self.t_ptr});
        self.r_boxed_eq = self.declRet(self.t_i32, "astra_llvm_boxed_eq", &.{ self.t_ptr, self.t_ptr });
        self.r_boxed_order_fail = self.declVoid("astra_llvm_boxed_order_fail", &.{ self.t_i32, self.t_ptr, self.t_ptr });
        // alloc(line, size, kind) → payload tras el header {rc, kind}.
        self.r_alloc = self.declRet(self.t_ptr, "astra_llvm_alloc", &.{ self.t_i32, self.t_i64, self.t_i32 });
        self.r_retain = self.declVoid("astra_llvm_retain", &.{self.t_ptr});
        self.r_release = self.declVoid("astra_llvm_release", &.{self.t_ptr});
        self.r_tmp_mark = self.declRet(self.t_i64, "astra_llvm_tmp_mark", &.{});
        self.r_tmp_push = self.declVoid("astra_llvm_tmp_push", &.{self.t_ptr});
        self.r_tmp_clear = self.declVoid("astra_llvm_tmp_clear", &.{self.t_i64});
        self.r_print_array = self.declVoid("astra_llvm_print_array", &.{self.t_ptr});
        self.r_index_fail = self.declVoid("astra_llvm_index_fail", &.{ self.t_i32, self.t_i64, self.t_i64 });
        self.r_index_nil_fail = self.declVoid("astra_llvm_index_nil_fail", &.{self.t_i32});
        self.r_print_struct = self.declVoid("astra_llvm_print_struct", &.{self.t_ptr});
        self.r_struct_eq = self.declRet(self.t_i32, "astra_llvm_struct_eq", &.{ self.t_ptr, self.t_ptr });
        self.r_print_enum = self.declVoid("astra_llvm_print_enum", &.{self.t_ptr});
        self.r_enum_eq = self.declRet(self.t_i32, "astra_llvm_enum_eq", &.{ self.t_ptr, self.t_ptr });
        self.r_array_eq = self.declRet(self.t_i32, "astra_llvm_array_eq", &.{ self.t_ptr, self.t_ptr });
        // `len` sobre caja/par (DEC-013): falla nombrando el tipo como el VM.
        self.r_len_fail = self.declVoid("astra_llvm_len_fail", &.{ self.t_i32, self.t_ptr });
        // `to_string` (DEC-014): entero → bloque string fresco; el fallo
        // dinámico nombra ok/err/some/nil como el VM.
        self.r_to_string = self.declRet(self.t_ptr, "astra_llvm_to_string", &.{ self.t_i32, self.t_i64 });
        self.r_to_string_fail = self.declVoid("astra_llvm_to_string_fail", &.{ self.t_i32, self.t_ptr });
        // `read_file` (DEC-014): path → bloque string fresco (o error fatal
        // `cannot open file '<path>'` dentro del helper).
        self.r_read_file = self.declRet(self.t_ptr, "astra_llvm_read_file", &.{ self.t_i32, self.t_ptr });
        self.r_read_file_fail = self.declVoid("astra_llvm_read_file_fail", &.{ self.t_i32, self.t_ptr });
        // `ord` / `substr` (DEC-018): primer byte → i64 y subcadena → bloque
        // string fresco; los tres fallos nombran el valor como type_name.
        self.r_ord = self.declRet(self.t_i64, "astra_llvm_ord", &.{ self.t_i32, self.t_ptr });
        self.r_ord_fail = self.declVoid("astra_llvm_ord_fail", &.{ self.t_i32, self.t_ptr });
        self.r_substr = self.declRet(self.t_ptr, "astra_llvm_substr", &.{ self.t_i32, self.t_ptr, self.t_i64, self.t_i64 });
        self.r_substr_str_fail = self.declVoid("astra_llvm_substr_str_fail", &.{ self.t_i32, self.t_ptr });
        self.r_substr_int_fail = self.declVoid("astra_llvm_substr_int_fail", &.{ self.t_i32, self.t_ptr });
        // `push` / `str_to_int` (DEC-019): array nuevo con el elemento (slot
        // de 8 bytes) y decimal → i64; los tres fallos nombran el valor como
        // type_name del VM.
        self.r_push = self.declRet(self.t_ptr, "astra_llvm_array_push", &.{ self.t_i32, self.t_ptr, self.t_ptr });
        // `copy` (DEC-027): deep copy dirigido por el kind del header; la
        // profundidad y los fallos viven dentro del runtime C.
        self.r_copy = self.declRet(self.t_ptr, "astra_llvm_copy", &.{ self.t_i32, self.t_ptr });
        self.r_push_fail = self.declVoid("astra_llvm_push_fail", &.{ self.t_i32, self.t_ptr });
        self.r_push_elem_fail = self.declVoid("astra_llvm_push_elem_fail", &.{ self.t_i32, self.t_ptr, self.t_ptr, self.t_i32 });
        self.r_str_to_int = self.declRet(self.t_i64, "astra_llvm_str_to_int", &.{ self.t_i32, self.t_ptr });
        self.r_str_to_int_fail = self.declVoid("astra_llvm_str_to_int_fail", &.{ self.t_i32, self.t_ptr });
        // `chr` / `read_line` (DEC-020): i64 → string de 1 byte, y una línea
        // de stdin; los dos fallos de rango/EOF viven dentro del runtime C.
        self.r_chr = self.declRet(self.t_ptr, "astra_llvm_chr", &.{ self.t_i32, self.t_i64 });
        self.r_chr_fail = self.declVoid("astra_llvm_chr_fail", &.{ self.t_i32, self.t_ptr });
        self.r_read_line = self.declRet(self.t_ptr, "astra_llvm_read_line", &.{ self.t_i32 });

        // Contador de profundidad de llamada (guard VM_CALL_DEPTH): global
        // interno, cero-inicializado; el backend C usa `astra_depth` igual.
        self.depth_global = c.LLVMAddGlobal(self.mod, self.t_i64, "astra_llvm_depth");
        c.LLVMSetInitializer(self.depth_global, c.LLVMConstInt(self.t_i64, 0, 0));
        c.LLVMSetLinkage(self.depth_global, c.LLVMInternalLinkage);
        self.prof_kind = c.LLVMGetMDKindIDInContext(self.ctx, "prof", 4);

        // Atributos de los helpers del runtime (024 §2): el runtime C no lanza
        // excepciones (`nounwind`) y los de fallo no retornan (`noreturn`,
        // `cold`), así el optimizador puede borrar todo lo que sigue al trap y
        // mantener el camino de error fuera de la ruta caliente.
        const helpers = [_]c.LLVMValueRef{
            self.r_set_file,       self.r_init,           self.r_cleanup,
            self.r_fail,           self.r_print_begin,    self.r_print_i64,
            self.r_print_f64,      self.r_print_bool,     self.r_print_str,
            self.r_print_fn,       self.r_print_end,      self.r_str_concat,
            self.r_str_eq,         self.r_str_order_fail, self.r_str_index,
            self.r_wrap,
            self.r_print_boxed,    self.r_boxed_eq,       self.r_boxed_order_fail,
            self.r_alloc,          self.r_retain,         self.r_release,
            self.r_tmp_mark,       self.r_tmp_push,       self.r_tmp_clear,
            self.r_print_array,    self.r_index_fail,     self.r_index_nil_fail,
            self.r_print_struct,   self.r_struct_eq,      self.r_print_enum,
            self.r_enum_eq,        self.r_array_eq,       self.r_len_fail,
            self.r_to_string,      self.r_to_string_fail,
            self.r_read_file,      self.r_read_file_fail,
            self.r_ord,            self.r_substr,
            self.r_push,          self.r_copy,
            self.r_str_to_int,
            self.r_chr,           self.r_read_line,
        };
        for (helpers) |h| self.addFnAttr(h, "nounwind");
        const noreturn_helpers = [_]c.LLVMValueRef{
            self.r_fail,           self.r_boxed_order_fail, self.r_index_fail, self.r_index_nil_fail,
            self.r_str_order_fail, self.r_len_fail,
            self.r_to_string_fail, self.r_read_file_fail,
            self.r_ord_fail,       self.r_substr_str_fail, self.r_substr_int_fail,
            self.r_push_fail,      self.r_push_elem_fail,  self.r_str_to_int_fail,
            self.r_chr_fail,
        };
        for (noreturn_helpers) |h| {
            self.addFnAttr(h, "noreturn");
            self.addFnAttr(h, "cold");
        }
    }

    /// Atributo de función por nombre (se omite si la versión de LLVM no lo
    /// conoce: el rango soportado es 19..23).
    fn addFnAttr(self: *Emitter, f: c.LLVMValueRef, name: [*:0]const u8) void {
        const kind = c.LLVMGetEnumAttributeKindForName(name, std.mem.len(name));
        if (kind == 0) return;
        const attr = c.LLVMCreateEnumAttribute(self.ctx, kind, 0);
        // LLVMAttributeFunctionIndex es -1 en la API C pero el parámetro es
        // unsigned: el bitcast da el mismo valor que el enum del header.
        const fn_index: c.LLVMAttributeIndex = @bitCast(@as(i32, -1));
        c.LLVMAddAttributeAtIndex(f, fn_index, attr);
    }

    /// Adjunta `!prof !{!"branch_weights", i32 hot, i32 1}` al condicional:
    /// el edge de error pesa 1 frente a 2^20. Los traps de div/shift/bounds/
    /// nil/`?`/profundidad son caminos fríos, y sin el peso el optimizador
    /// trata el fallo como 50/50 (layout y inlineo dejan de ser realistas).
    fn coldBranch(self: *Emitter, br: c.LLVMValueRef, cold_on_true: bool) void {
        const hot = c.LLVMConstInt(self.t_i32, 1 << 20, 0);
        const cold = c.LLVMConstInt(self.t_i32, 1, 0);
        const w0 = if (cold_on_true) cold else hot;
        const w1 = if (cold_on_true) hot else cold;
        const name = c.LLVMMDStringInContext2(self.ctx, "branch_weights", 14);
        const m0 = c.LLVMValueAsMetadata(w0);
        const m1 = c.LLVMValueAsMetadata(w1);
        var vals = [_]c.LLVMMetadataRef{ name, m0, m1 };
        const node = c.LLVMMDNodeInContext2(self.ctx, &vals, 3);
        // La API C histórica pasa el nodo como LLVMValueRef.
        c.LLVMSetMetadata(br, self.prof_kind, c.LLVMMetadataAsValue(self.ctx, node));
    }

    fn declRet(self: *Emitter, ret: c.LLVMTypeRef, name: [*:0]const u8, params: []const c.LLVMTypeRef) c.LLVMValueRef {
        var pbuf: [8]c.LLVMTypeRef = undefined;
        for (params, 0..) |p, i| pbuf[i] = p;
        const fty = c.LLVMFunctionType(ret, if (params.len > 0) &pbuf else null, @intCast(params.len), 0);
        return c.LLVMAddFunction(self.mod, name, fty);
    }

    fn declVoid(self: *Emitter, name: [*:0]const u8, params: []const c.LLVMTypeRef) c.LLVMValueRef {
        return self.declRet(self.t_void, name, params);
    }

    // ── Punto de entrada público ────────────────────────────────────────────

    /// Instancias genéricas de fn materializadas por el checker (Phase 2.4
    /// step 2b). Llamar antes de `emit`.
    pub fn setInstances(self: *Emitter, instances: []const Instance) void {
        self.instances = instances;
    }

    /// Instancias de struct genérico (Phase 2.4 step 3b). Llamar antes de
    /// `emit`: `registerDecls` emite un layout por instancia.
    pub fn setStructInstances(self: *Emitter, instances: []const StructInstance) void {
        self.struct_instances = instances;
    }

    /// Activa DWARF (M4.c). Llamar antes de `emit`. `opt_level > 0` sólo marca
    /// el CU como optimizado (lldb lo refleja en la info de compilación).
    pub fn enableDebugInfo(self: *Emitter, opt_level: u8) void {
        self.debug_wanted = true;
        self.debug_optimized = opt_level > 0;
    }

    /// Sólo ASan: el rango soportado (LLVM 19..23) no expone la pasada `ubsan`
    /// en el new PM (`opt-19 --print-passes` no la lista), así que prometer
    /// `--sanitize=undefined` daría un error de pasada en todo build. El
    /// atributo `sanitize_undefined` y el enlace con `-fsanitize=undefined`
    /// quedan para cuando el new PM la publique.
    pub const Sanitizer = enum {
        address,
    };

    /// Activa instrumentación de sanitizers (M4.d). Sólo marca las funciones
    /// del usuario: la instrumentación real la hace la pasada `asan`/`ubsan`
    /// del new PM (`llvm.instrumentSanitizer`) antes de optimizar.
    pub fn enableSanitizer(self: *Emitter, s: Sanitizer) void {
        self.sanitizer = s;
    }

    /// Fija el triple de destino (M5). Llamar antes de `emit`. Con un triple,
    /// el módulo lo lleva a él y su datalayout (no los del host); sin él, el
    /// host como siempre. `triple` debe vivir mientras el emisor (arena).
    pub fn setTargetTriple(self: *Emitter, triple: ?[:0]const u8) void {
        self.target_triple = triple;
    }

    /// M6.b — `--fast-math`: la aritmética FP del módulo se marca con todos
    /// los flags fast-math («fast» en el IR textual). Opt-in; sin la marca el
    /// IR —y por tanto todos los gates— no cambia ni un byte.
    pub fn enableFastMath(self: *Emitter) void {
        self.fast_math = true;
    }

    /// Marca una instrucción FP con todos los flags fast-math. El C API los
    /// tipa como `unsigned` sin nombres en LLVM 19 y como enum
    /// LLVMFastMathFlags en 22+, con el mismo mapa de bits:
    /// reassoc|nnan|ninf|nsz|arcp|contract|afn = 0x7F (el «fast» del IR).
    /// Sólo en instrucciones FP: el FCmp del guard de división cero no se
    /// marca, así que dividir entre cero sigue siendo el error del VM.
    fn setFastMath(self: *Emitter, inst: c.LLVMValueRef) void {
        if (self.fast_math) c.LLVMSetFastMathFlags(inst, 0x7F);
    }

    /// ¿El destino es un triple wasm? (M5) Sólo con `--target=<triple>` explícito:
    /// sin él el destino es el host y esto es false. Se usa para las piezas de
    /// arranque que la ABI wasm exige (el `.hidden` del `main` del crt1).
    fn targetIsWasm(self: *const Emitter) bool {
        const t = self.target_triple orelse return false;
        return std.mem.startsWith(u8, t, "wasm");
    }

    /// Atributo de función que pide a la pasada instrumentar esa función.
    fn sanitizerAttr(s: Sanitizer) [*:0]const u8 {
        return switch (s) {
            .address => "sanitize_address",
        };
    }

    /// Fija línea/columna del nodo como "current debug location": el IRBuilder
    /// la adjunta a cada instrucción que cree a partir de aquí (no hay que
    /// tocar las llamadas a LLVMBuild*).
    fn setLoc(self: *Emitter, idx: u32) void {
        const d = self.dbg orelse return;
        if (!self.dbg_in_fn) return;
        const l = self.tree.loc(idx);
        c.LLVMSetCurrentDebugLocation2(self.builder, d.location(l.line, l.col, self.dbg_scope));
    }

    pub fn emit(self: *Emitter, root: u32) void {
        const items = self.tree.extraSlice(self.tree.node(root).source_file);
        // DWARF (M4.c): el DIBuilder necesita el módulo ya creado (init) y
        // debe finalizar después de emitir todos los cuerpos (paso 6).
        if (self.debug_wanted) {
            const d = self.a.create(debug_mod.DebugInfo) catch @panic("OOM");
            d.* = debug_mod.DebugInfo.init(self.ctx, self.mod, self.file, self.debug_optimized);
            self.dbg = d;
        }
        // M5 (movido al inicio): fija triple y datalayout del destino ANTES de
        // registrar layouts. Los literales estáticos de enum calculan su
        // padding con el tamaño del puntero del datalayout, así que el
        // TargetData debe existir ya.
        self.setTarget();
        // 0: registra los layouts de structs y enums (los annotations, los
        // accesos a campo y los constructores de variantes se resuelven
        // contra estos mapas, y los descriptores del runtime se emiten aquí
        // como constantes).
        self.registerDecls(items);
        if (self.error_count > 0) return;
        // 1: declara todas las funciones (recursión y mutua recursión).
        // Las de un `impl` también: el checker ya las renombró a globales
        // manglados (`Point.add`, `Point.Math.add`) y los call-sites las
        // referencian por ese nombre. `trait_decl` es inerte (solo firmas).
        for (items) |it| {
            switch (self.tree.node(it)) {
                .fn_decl => |fd| {
                    // La declaración genérica fuente nunca llega a codegen: el
                    // checker ya añadió un wrapper por instancia con nombre
                    // manglado (espejo del emitter bytecode).
                    if (fd.generics.len == 0) self.declareFn(it);
                },
                .impl_decl => |im| {
                    if (im.generics.len > 0) continue; // inert (espejo del emitter bytecode)
                    for (self.tree.extraSlice(im.items)) |sub| {
                        if (std.meta.activeTag(self.tree.node(sub)) == .fn_decl) self.declareFn(sub);
                    }
                },
                else => {},
            }
            if (self.error_count > 0) return;
        }
        // 2: crea los globales de módulo (los tipos ya se pueden inferir).
        for (items) |it| {
            switch (self.tree.node(it)) {
                .var_decl, .const_decl => self.declareGlobal(it),
                else => {},
            }
            if (self.error_count > 0) return;
        }
        // 3: emite los cuerpos de las funciones (también las de `impl`).
        for (items) |it| {
            switch (self.tree.node(it)) {
                .fn_decl => |fd| {
                    if (fd.generics.len == 0) self.emitFn(it);
                },
                .impl_decl => |im| {
                    if (im.generics.len > 0) continue;
                    for (self.tree.extraSlice(im.items)) |sub| {
                        if (std.meta.activeTag(self.tree.node(sub)) == .fn_decl) self.emitFn(sub);
                    }
                },
                else => {},
            }
            if (self.error_count > 0) return;
        }
        // 4: el código de módulo (sentencias de nivel superior + llama a main).
        self.emitModuleMain(items);
        if (self.error_count > 0) return;
        // 5: el entry point C (`@main`) que fija el archivo y llama a módulo+init.
        self.emitCMain();
        // 6: triple y datalayout ya fijados al inicio (setTarget); aquí sólo
        // se cierra el CU.
        // 7: cierra el CU (lo engancha a !llvm.dbg.cu y pone los module flags).
        if (self.dbg) |d| d.finalize();
    }

    // ── Firma de funciones y globales ───────────────────────────────────────

    fn declareFn(self: *Emitter, idx: u32) void {
        const fd = self.tree.node(idx).fn_decl;
        if (fd.generics.len > 0) return self.unsupported(idx, "generic function");
        // La inferencia de retorno de un wrapper resuelve sus callees por los
        // rewrites de la instancia (declareFn corre antes de emitFn, que es
        // quien normalmente fija current_instance).
        const saved_inst = self.current_instance;
        for (self.instances) |*inst| {
            if (inst.wrapper == idx) {
                self.current_instance = inst;
                break;
            }
        }
        defer self.current_instance = saved_inst;
        const param_items = self.tree.extraSlice(fd.params);
        var pbuf: [16]c.LLVMTypeRef = undefined;
        if (param_items.len + 1 > pbuf.len) return self.unsupported(idx, "too many parameters");
        // Convención uniforme de las funciones Astra: el parámetro 0 es el
        // env del closure (las funciones nombradas no capturan y lo ignoran;
        // las lambdas leen sus capturas de ahí). Uniformidad = un objeto
        // { code, env } basta para llamar a cualquiera de las dos.
        pbuf[0] = self.t_ptr;
        const panns = self.a.alloc(ParamInfo, param_items.len) catch @panic("OOM");
        for (param_items, 0..) |pi, i| {
            const p = self.tree.node(pi).param;
            const at = self.annotTy(p.type_node) orelse
                return self.unsupported(pi, "parameter without a scalar type annotation (i32/i64/u32/u64/f64/bool/string/T?)");
            pbuf[i + 1] = self.llvmTy(at.ty);
            // La forma declarada viaja al sitio de llamada (M6.c): un `T?`
            // de par (escalar o string, c.2) entra como par y una caja
            // cargada se desempaqueta.
            panns[i] = .{ .ty = at.ty, .payload = at.payload, .payload_inner = at.payload_inner };
        }
        var ret_ty: c.LLVMTypeRef = self.t_void;
        var ret_m0: ?Ty = null;
        var ret_payload: ?Ty = null;
        var ret_payload_inner: ?Ty = null;
        var ret_sname: ?[]const u8 = null;
        var ret_err_ty: ?Ty = null;
        var ret_err_payload_inner: ?Ty = null;
        var ret_err_sname: ?[]const u8 = null;
        if (fd.ret) |ri| {
            const at = self.annotTy(ri) orelse
                return self.unsupported(ri, "non-scalar return type");
            ret_ty = self.llvmTy(at.ty);
            ret_m0 = at.ty;
            ret_payload = at.payload;
            ret_payload_inner = at.payload_inner;
            ret_sname = at.sname;
            ret_err_ty = at.err_ty;
            ret_err_payload_inner = at.err_payload_inner;
            ret_err_sname = at.err_sname;
        } else if (self.inferFnRet(fd)) |inf| {
            // El checker tipa void un `fn` sin `->`, pero el VM devuelve el
            // valor de `return`/tail: la firma LLVM tiene que reflejarlo para
            // que `print(g())` reproduzca la VM.
            ret_ty = self.llvmTy(inf.ty);
            ret_m0 = inf.ty;
            ret_payload = inf.payload;
            ret_payload_inner = inf.payload_inner;
            ret_sname = inf.sname;
        }
        const fty = c.LLVMFunctionType(ret_ty, &pbuf, @intCast(param_items.len + 1), 0);
        const mangled = std.fmt.allocPrintSentinel(self.a, "astra_fn_{s}", .{fd.name}, 0) catch @panic("OOM");
        const fnv = c.LLVMAddFunction(self.mod, mangled, fty);
        self.fns.put(fd.name, .{ .val = fnv, .fty = fty, .returns_value = ret_m0 != null, .ret_ty = ret_m0, .ret_payload = ret_payload, .ret_payload_inner = ret_payload_inner, .ret_sname = ret_sname, .ret_err_ty = ret_err_ty, .ret_err_payload_inner = ret_err_payload_inner, .ret_err_sname = ret_err_sname, .params = panns }) catch @panic("OOM");
    }

    fn declareGlobal(self: *Emitter, idx: u32) void {
        const vd = self.varDeclOf(idx);
        const ann = self.annotTy(vd.type_node);
        const ty: Ty = if (ann) |at| at.ty else if (vd.value) |vi|
            self.inferStaticTy(vi) orelse return self.unsupported(idx, "cannot infer the scalar type of a top-level binding")
        else
            return self.unsupported(idx, "top-level binding without an initializer");
        const payload: ?Ty = if (ann) |at| at.payload else if (vd.value) |vi| self.inferBoxPayload(vi) else null;
        const payload_inner: ?Ty = if (ann) |at| at.payload_inner else if (vd.value) |vi| self.inferBoxPayloadInner(vi) else null;
        const sname: ?[]const u8 = if (ann) |at| at.sname else if (vd.value) |vi| self.inferStaticSName(vi) else null;
        const gname = std.fmt.allocPrintSentinel(self.a, "astra_g_{s}", .{vd.name}, 0) catch @panic("OOM");
        const gv = c.LLVMAddGlobal(self.mod, self.llvmTy(ty), gname);
        c.LLVMSetInitializer(gv, self.zeroInit(ty));
        self.globals.put(vd.name, .{ .val = gv, .ty = ty, .payload_ty = payload, .payload_inner = payload_inner, .sname = sname }) catch @panic("OOM");
    }

    fn emitFn(self: *Emitter, idx: u32) void {
        const fd = self.tree.node(idx).fn_decl;
        const info = self.fns.get(fd.name) orelse return; // la firma ya falló
        // Wrapper de instancia genérica: su cuerpo es el de la declaración
        // fuente (compartido), así que los callees registrados en los
        // rewrites se renombran a los globals manglados de ESTA instancia.
        const saved_inst = self.current_instance;
        for (self.instances) |*inst| {
            if (inst.wrapper == idx) {
                self.current_instance = inst;
                break;
            }
        }
        defer self.current_instance = saved_inst;
        self.cur_fn = info.val;
        self.cur_returns_value = info.returns_value;
        // Forma del retorno (M6.c): `return`, la cola y la propagación de `?`
        // coaccionan a par o caja según la firma declarada/inferida.
        self.cur_ret = if (info.returns_value)
            .{ .ty = info.ret_ty.?, .payload = info.ret_payload, .payload_inner = info.ret_payload_inner, .sname = info.ret_sname, .err_ty = info.ret_err_ty, .err_payload_inner = info.ret_err_payload_inner, .err_sname = info.ret_err_sname }
        else
            null;
        const entry = c.LLVMAppendBasicBlockInContext(self.ctx, info.val, "entry");
        c.LLVMPositionBuilderAtEnd(self.builder, entry);
        if (self.dbg) |d| {
            self.dbg_scope = d.subprogram(info.val, fd.name, self.tree.loc(idx).line);
            self.dbg_in_fn = true;
            self.setLoc(idx);
        }
        if (self.sanitizer) |s| self.addFnAttr(info.val, sanitizerAttr(s));
        self.frame_owned.clearRetainingCapacity();
        self.frame_mark = self.emitTmpMark();
        self.pushScope();
        defer self.popScope();
        const param_items = self.tree.extraSlice(fd.params);
        for (param_items, 0..) |pi, i| {
            const p = self.tree.node(pi).param;
            const at = self.annotTy(p.type_node) orelse return;
            const alloca = self.buildAlloca(self.llvmTy(at.ty));
            const parg = c.LLVMGetParam(info.val, @intCast(i + 1));
            _ = c.LLVMBuildStore(self.builder, parg, alloca);
            // El callee posee una referencia a cada parámetro (el caller no
            // transfiere): así asignar a un parámetro y liberarlo al salir es
            // seguro aunque el argumento fuese un local prestado. Para un par
            // (c.2) la referencia poseída es la de su payload.
            if (self.rcRef(parg, at.ty, at.payload)) |pr| self.emitRetainRef(pr);
            self.trackOwned(alloca, at.ty, at.payload);
            self.addLocal(p.name, alloca, at.ty, at.payload, at.payload_inner, at.sname, at.err_ty, at.err_payload_inner, at.err_sname);
        }
        const body_val = self.emitBlockValue(fd.body);
        if (!self.isTerminated()) {
            if (info.returns_value) {
                if (body_val) |bv0| {
                    // Cola implícita: coacciona a la forma del retorno (M6.c).
                    const bv = self.coerceRet(bv0, idx) orelse return;
                    self.emitFrameCleanup(bv);
                } else {
                    self.emitFrameRelease();
                    _ = c.LLVMBuildUnreachable(self.builder);
                }
            } else {
                self.emitFrameCleanup(null);
            }
        }
    }

    // ── Closures (M1.d, §30.5) ─────────────────────────────────────────────

    /// Una lambda es un objeto heap `{ ptr code; ptr env }` cuyo `code` es una
    /// función LLVM con la convención uniforme `(env, params...) -> ret`. El
    /// env es un array de slots i64 (toBits del valor capturado) malloc'd en
    /// el SITIO DE CREACIÓN — snapshot por valor que sobrevive al frame, que
    /// es lo que separa a los closures de un préstamo de slots (audit §7.11:
    /// `saved = |x| { x + base }` debe seguir devolviendo 8 tras salir
    /// `store`, y `f(1)` tras reasignar `n` debe seguir devolviendo 6).
    fn emitLambda(self: *Emitter, idx: u32) ?Val {
        const l = self.tree.node(idx).lambda_expr;
        const params = self.tree.extraSlice(l.params);

        // 1: análisis de variables libres contra el scope ACTUAL (locales y
        //    capturas del frame que contiene la creación).
        var fv = FreeVars{ .em = self };
        defer fv.deinit();
        for (params) |pi| fv.bind(self.tree.node(pi).param.name);
        fv.walk(l.body);
        if (fv.overflow) {
            self.unsupported(idx, "too many captured variables");
            return null;
        }
        // El env son slots de 8 bytes (M6.c): una captura con forma de par se
        // captura como caja — el cuerpo la lee como puntero.
        for (fv.caps.items) |*cp| {
            if (cp.ty == .pair_) cp.ty = .boxed_;
        }

        // 2: firma — env + params anotados, retorno anotado o inferido.
        var pbuf: [17]c.LLVMTypeRef = undefined;
        if (params.len + 1 > pbuf.len) {
            self.unsupported(idx, "too many parameters");
            return null;
        }
        pbuf[0] = self.t_ptr;
        for (params, 0..) |pi, i| {
            const p = self.tree.node(pi).param;
            const at = self.annotTy(p.type_node) orelse {
                self.unsupported(pi, "lambda parameter without a scalar type annotation");
                return null;
            };
            // ABI dinámica (M6.c): los opcionales de una lambda viajan como
            // caja — el sitio de llamada no conoce la firma real del callee.
            pbuf[i + 1] = self.llvmTy(boxForm(at).ty);
        }
        const ret_raw = self.lambdaRetTy(l) orelse {
            self.unsupported(idx, "lambda requires a known return type");
            return null;
        };
        const ret_ty = boxForm(.{ .ty = ret_raw }).ty;
        const fty = c.LLVMFunctionType(self.llvmTy(ret_ty), &pbuf, @intCast(params.len + 1), 0);

        // 3: función LLVM única por lambda.
        const seq = self.lambda_seq;
        self.lambda_seq += 1;
        const lname = std.fmt.allocPrintSentinel(self.a, "astra_lambda_{d}", .{seq}, 0) catch @panic("OOM");
        const fnv = c.LLVMAddFunction(self.mod, lname, fty);

        // 4: env y objeto en el sitio de creación (builder todavía aquí). El
        //    env no es un temporal: lo posee el objeto closure y su destructor
        //    lo libera (junto con las capturas, por eso guarda sus ptypes).
        var env_ptr = c.LLVMConstPointerNull(self.t_ptr);
        var cap_ptypes = c.LLVMConstPointerNull(self.t_ptr);
        const ncaps: u32 = @intCast(fv.caps.items.len);
        if (ncaps > 0) {
            env_ptr = self.emitAllocRaw(self.tree.loc(idx).line, c.LLVMConstInt(self.t_i64, 8 * ncaps, 0), KIND_ENV);
            const pty_arr = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i32, @intCast(ncaps)), "");
            const pv = self.a.alloc(c.LLVMValueRef, ncaps) catch @panic("OOM");
            for (fv.caps.items, 0..) |cp, i| pv[i] = c.LLVMConstInt(self.t_i32, boxPTy(cp.ty) orelse PTY_BOOL, 0);
            c.LLVMSetInitializer(pty_arr, c.LLVMConstArray(self.t_i32, pv.ptr, @intCast(ncaps)));
            c.LLVMSetLinkage(pty_arr, c.LLVMPrivateLinkage);
            cap_ptypes = pty_arr;
            for (fv.caps.items, 0..) |cp, i| {
                var cv = self.captureValue(cp, idx) orelse return null;
                // Un par se captura como caja (slots de 8 bytes del env).
                if (cv.ty == .pair_) cv = self.coerceToBox(cv, idx) orelse return null;
                // El env posee una referencia (snapshot por valor); liberarla
                // es responsabilidad del destructor del closure.
                if (isPtrTy(cv.ty)) self.emitRetainRef(cv.ref);
                var sidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8 * i, 0)};
                const slot = c.LLVMBuildGEP2(self.builder, self.t_i8, env_ptr, &sidxs, 1, "");
                _ = c.LLVMBuildStore(self.builder, self.toBits(cv.ref, cv.ty), slot);
            }
        }
        const obj = self.buildFnObject(fnv, env_ptr, cap_ptypes, ncaps, self.tree.loc(idx).line);

        // 5: cuerpo de la lambda, compilado con su scope de capturas. Los
        //    scopes y las capturas del frame que contiene la creación se
        //    guardan aparte: el cuerpo sólo ve sus propios params/lets y su
        //    env — resolver un nombre libre contra los allocas del frame
        //    ajeno produciría loads de otra función (IR inválido), y el
        //    análisis de free vars ya puso todo lo libre en fv.caps.
        const saved_block = c.LLVMGetInsertBlock(self.builder);
        const prev_fn = self.cur_fn;
        const prev_ret = self.cur_returns_value;
        const prev_ret_form = self.cur_ret;
        const prev_scope = self.dbg_scope;
        const prev_in_fn = self.dbg_in_fn;
        const saved_scopes = self.scopes;
        const saved_captures = self.captures;
        const saved_owned = self.frame_owned;
        const saved_mark = self.frame_mark;
        self.scopes = .empty;
        self.captures = .empty;
        self.frame_owned = .empty;
        self.frame_mark = null;
        self.cur_fn = fnv;
        self.cur_returns_value = true;
        // El retorno de una lambda es caja (ABI dinámica); la cola coacciona.
        self.cur_ret = .{ .ty = ret_ty };
        const entry = c.LLVMAppendBasicBlockInContext(self.ctx, fnv, "entry");
        c.LLVMPositionBuilderAtEnd(self.builder, entry);
        if (self.dbg) |d| {
            const dbg_name = std.fmt.allocPrint(self.a, "lambda@{d}", .{self.tree.loc(idx).line}) catch @panic("OOM");
            self.dbg_scope = d.subprogram(fnv, dbg_name, self.tree.loc(idx).line);
            self.dbg_in_fn = true;
            self.setLoc(idx);
        }
        if (self.sanitizer) |s| self.addFnAttr(fnv, sanitizerAttr(s));
        self.frame_mark = self.emitTmpMark();
        self.pushScope();
        self.pushCaptures(fv.caps.items);
        for (params, 0..) |pi, i| {
            const p = self.tree.node(pi).param;
            const at = boxForm(self.annotTy(p.type_node) orelse return null);
            const alloca = self.buildAlloca(self.llvmTy(at.ty));
            const parg = c.LLVMGetParam(fnv, @intCast(i + 1));
            _ = c.LLVMBuildStore(self.builder, parg, alloca);
            if (self.rcRef(parg, at.ty, at.payload)) |pr| self.emitRetainRef(pr);
            self.trackOwned(alloca, at.ty, at.payload);
            self.addLocal(p.name, alloca, at.ty, at.payload, at.payload_inner, at.sname, at.err_ty, at.err_payload_inner, at.err_sname);
        }
        const body_val = self.emitBlockValue(l.body);
        if (!self.isTerminated()) {
            if (body_val) |bv0| {
                const bv = self.coerceRet(bv0, idx) orelse return null;
                self.emitFrameCleanup(bv);
            } else {
                self.emitFrameRelease();
                _ = c.LLVMBuildUnreachable(self.builder);
            }
        }
        self.frame_owned.deinit(self.a);
        self.frame_owned = saved_owned;
        self.frame_mark = saved_mark;
        self.popCaptures();
        self.popScope();
        self.cur_fn = prev_fn;
        self.cur_returns_value = prev_ret;
        self.cur_ret = prev_ret_form;
        self.dbg_scope = prev_scope;
        self.dbg_in_fn = prev_in_fn;
        // Reaplica la location del builder en el scope del frame exterior: el
        // IRBuilder guarda su "current debug location" como estado global y la
        // emisión de la lambda la dejó apuntando al subprograma de la lambda.
        // Sin esto, el `ret`/cleanup que sigue en el frame exterior se queda con
        // la location de la lambda y el verificador rechaza el módulo
        // ("!dbg attachment points at wrong subprogram for function"). `setLoc`
        // es no-op si DWARF está apagado o el frame exterior no es un cuerpo de
        // función.
        self.setLoc(idx);
        self.scopes = saved_scopes;
        self.captures = saved_captures;
        c.LLVMPositionBuilderAtEnd(self.builder, saved_block);

        return .{ .ref = obj, .ty = .fn_, .payload_ty = ret_ty };
    }

    /// Tipo de retorno de una lambda: la anotación `-> T`, o inferido del
    /// tail del body (el typechecker infiere el retorno cuando no hay
    /// anotación y el body produce valor).
    fn lambdaRetTy(self: *Emitter, l: ast.Lambda) ?Ty {
        if (l.ret) |r| return (self.annotTy(r) orelse return null).ty;
        return switch (self.tree.node(l.body)) {
            .block => |blk| if (blk.tail) |t| self.inferStaticTy(t) else null,
            else => self.inferStaticTy(l.body),
        };
    }

    /// Objeto `{ ptr code; ptr env; ptr cap_ptypes; i32 ncaps }` (32 bytes).
    /// `cap_ptypes`/`ncaps` son lo que el destructor del runtime necesita para
    /// liberar las capturas del env; una fn nombrada pasa NULL/0.
    fn buildFnObject(self: *Emitter, code: c.LLVMValueRef, env: c.LLVMValueRef, cap_ptypes: c.LLVMValueRef, ncaps: u32, line: u32) c.LLVMValueRef {
        const obj = self.emitAlloc(line, c.LLVMConstInt(self.t_i64, FN_OBJ_SIZE, 0), KIND_FN);
        _ = c.LLVMBuildStore(self.builder, code, self.fieldSlotAddr(obj, 0));
        _ = c.LLVMBuildStore(self.builder, env, self.fieldSlotAddr(obj, 8));
        _ = c.LLVMBuildStore(self.builder, cap_ptypes, self.fieldSlotAddr(obj, 16));
        var nidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 24, 0)};
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i32, ncaps, 0), c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &nidxs, 1, ""));
        return obj;
    }

    /// Carga el slot i del env actual (array de i64 bits).
    fn loadEnvSlot(self: *Emitter, env: c.LLVMValueRef, idx: u32) c.LLVMValueRef {
        var sidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8 * idx, 0)};
        const pp = c.LLVMBuildGEP2(self.builder, self.t_i8, env, &sidxs, 1, "");
        return c.LLVMBuildLoad2(self.builder, self.t_i64, pp, "");
    }

    /// Valor ACTUAL de una captura en el sitio de creación: una local del
    /// frame (alloca) o un slot del env de la lambda que lo contiene.
    fn captureValue(self: *Emitter, cap: CapSlot, idx: u32) ?Val {
        if (self.lookupLocal(cap.name)) |l|
            return .{ .ref = c.LLVMBuildLoad2(self.builder, self.llvmTy(l.ty), l.alloca, ""), .ty = l.ty, .payload_ty = l.payload_ty, .payload_inner = l.payload_inner, .sname = l.sname };
        if (self.lookupCapture(cap.name)) |cp| {
            const env = c.LLVMGetParam(self.cur_fn, 0);
            const bits = self.loadEnvSlot(env, cp.index);
            return .{ .ref = self.fromBits(bits, cp.ty), .ty = cp.ty, .payload_ty = cp.payload_ty, .payload_inner = cp.payload_inner, .sname = cp.sname };
        }
        self.unsupported(idx, "capture of a variable that no longer resolves");
        return null;
    }

    fn pushCaptures(self: *Emitter, slots: []const CapSlot) void {
        var scope: CaptureScope = .empty;
        for (slots, 0..) |cp, i| {
            var with_idx = cp;
            with_idx.index = @intCast(i);
            scope.append(self.a, with_idx) catch @panic("OOM");
        }
        self.captures.append(self.a, scope) catch @panic("OOM");
    }

    fn popCaptures(self: *Emitter) void {
        var scope = self.captures.pop().?;
        scope.deinit(self.a);
    }

    /// Índice de captura de un nombre en la pila de envs, o null.
    fn lookupCapture(self: *Emitter, name: []const u8) ?CapSlot {
        var s = self.captures.items.len;
        while (s > 0) {
            s -= 1;
            for (self.captures.items[s].items) |cp| {
                if (std.mem.eql(u8, cp.name, name)) return cp;
            }
        }
        return null;
    }

    // ── Arrays (M2.a) ──────────────────────────────────────────────────────

    /// Literal `[a, b, c]` → objeto heap `{ i64 len; i32 elem_pty; i32 pad;
    /// <elems> }` con elementos en su tipo LLVM estático. Homogéneo por el
    /// typechecker ("array element 2 has type string, expected …"), así que
    /// el tipo del primer elemento es el del array entero (payload_ty).
    /// Comparte identidad como el handle del VM: `let mut b = a` copia el
    /// puntero y una escritura a través de `b` se ve en `a`
    /// (arrays/alias_write — la semántica ARC/ORC de Hallazgo G).
    fn emitArrayLit(self: *Emitter, idx: u32) ?Val {
        const list = self.tree.node(idx).array_literal;
        const elems = self.tree.extraSlice(list);
        if (elems.len == 0) {
            self.unsupported(idx, "empty array literal (element type unknown)");
            return null;
        }
        // Presupuesto del operand stack (VM_STACK_SIZE / ASTRA_FRAME_SIZE,
        // 8192 compartidos — DEC-042): vm_push falla con `sp >= 8192` ANTES
        // de pushar, o sea en el elemento 8193 → "stack overflow" en la línea 0
        // (expressions/stack_overflow_limit, que pinza el ASTRA_PUSH del
        // backend C). El emisor no modela el sp global de la VM, así que este
        // guard es exacto en profundidad de expresión 0 — la forma que el
        // caso pinza — y no dispara en profundidades exóticas (presupuesto
        // conservador: la VM fallaría antes con menos elementos). La
        // emisión posterior sigue en el bloque inalcanzable y es IR válido.
        if (elems.len >= VM_STACK_SIZE + 1) self.emitFailMsg(0, "stack overflow");
        var ev0 = self.emitExpr(elems[0]) orelse return null;
        // M6.c: los elementos viven en slots de 8 bytes — un par se baja a
        // caja antes de entrar al array (el literal es homogéneo boxed_).
        if (ev0.ty == .pair_) ev0 = self.coerceToBox(ev0, idx) orelse return null;
        const ev = ev0;
        const ety = ev.ty;
        const pty = boxPTy(ety) orelse {
            self.unsupported(idx, "array of function values");
            return null;
        };
        const slot = elemSlotSize(ety);
        const obj = self.emitAlloc(
            self.tree.loc(idx).line,
            c.LLVMConstInt(self.t_i64, @intCast(ARR_HDR + slot * @as(i64, @intCast(elems.len))), 0),
            KIND_ARR,
        );
        // header: len @0, elem_pty @8 (los elementos en @16, 8-alineados).
        var lidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
        const lp = c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &lidxs, 1, "");
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i64, elems.len, 0), lp);
        var hidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8, 0)};
        const hp = c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &hidxs, 1, "");
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i32, pty, 0), hp);
        // elementos, en orden de evaluación del literal
        for (elems, 0..) |ei, i| {
            var v = if (i == 0) ev else (self.emitExpr(ei) orelse return null);
            if (v.ty == .pair_) v = self.coerceToBox(v, idx) orelse return null; // slots de 8 bytes
            if (v.ty != ety) {
                self.unsupported(idx, "heterogeneous array literal");
                return null;
            }
            const ep = self.elemSlotAddr(obj, c.LLVMConstInt(self.t_i64, i, 0), ety);
            self.emitStoreOwned(ep, v);
        }
        return .{ .ref = obj, .ty = .arr_, .payload_ty = ety };
    }

    /// Dirección del elemento i: `arr + ARR_HDR + i * slot_size`.
    fn elemSlotAddr(self: *Emitter, arr: c.LLVMValueRef, i: c.LLVMValueRef, ety: Ty) c.LLVMValueRef {
        const slot = elemSlotSize(ety);
        var off = i;
        if (slot != 1) off = c.LLVMBuildMul(self.builder, i, c.LLVMConstInt(self.t_i64, @intCast(slot), 0), "");
        off = c.LLVMBuildAdd(self.builder, off, c.LLVMConstInt(self.t_i64, @intCast(ARR_HDR), 0), "");
        var idxs = [_]c.LLVMValueRef{off};
        return c.LLVMBuildGEP2(self.builder, self.t_i8, arr, &idxs, 1, "");
    }

    /// `0 <= i && i < len`: el arm de fallo llama a `astra_llvm_index_fail`
    /// (noreturn — mensaje del VM OPCODE_INDEX: `index i out of bounds (len
    /// n)`) y el arm ok queda abierto para el load/store siguiente.
    fn emitBoundsCheck(self: *Emitter, i: c.LLVMValueRef, arr: c.LLVMValueRef, line: u32) void {
        // Receptor nil: el VM rechaza `a[i]` con `cannot index nil` antes de
        // mirar bounds (audit §5.3 en el backend C); un GEP sobre NULL
        // segfaultea, así que el guard va primero. `let a: [i32]` sin
        // inicializador es el nil del modelo (NULL).
        const is_nil = c.LLVMBuildIsNull(self.builder, arr, "");
        const nil_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "idx_nil");
        const arr_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "idx_arr");
        const nil_br = c.LLVMBuildCondBr(self.builder, is_nil, nil_bb, arr_bb);
        self.coldBranch(nil_br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, nil_bb);
        var nargs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i32, line, 0)};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_index_nil_fail), self.r_index_nil_fail, &nargs, 1, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, arr_bb);
        var lidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
        const lp = c.LLVMBuildGEP2(self.builder, self.t_i8, arr, &lidxs, 1, "");
        const len = c.LLVMBuildLoad2(self.builder, self.t_i64, lp, "");
        const ge = c.LLVMBuildICmp(self.builder, c.LLVMIntSGE, i, c.LLVMConstInt(self.t_i64, 0, 0), "");
        const lt = c.LLVMBuildICmp(self.builder, c.LLVMIntSLT, i, len, "");
        const inb = c.LLVMBuildAnd(self.builder, ge, lt, "");
        const ok_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "idx_ok");
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "idx_fail");
        const bnd_br = c.LLVMBuildCondBr(self.builder, inb, ok_bb, fail_bb);
        self.coldBranch(bnd_br, false);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), i, len };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_index_fail), self.r_index_fail, &fargs, 3, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
    }

    /// `xs[i]` — bounds check + carga GEP con el tipo del elemento.
    fn emitIndex(self: *Emitter, idx: u32) ?Val {
        const ix = self.tree.node(idx).index_expr;
        const ov = self.emitExpr(ix.object) orelse return null;
        if (ov.ty == .str_) {
            // DEC-013: `s[i]` — byte i como string de 1 byte. El runtime hace
            // el nil/bounds check con los mensajes exactos del VM (`cannot
            // index nil`, `index i out of bounds (len n)`); el typechecker ya
            // garantiza el receptor string y el índice entero.
            const iv = self.emitExpr(ix.index) orelse return null;
            if (iv.ty != .i64_) {
                self.unsupported(idx, "array index must be an integer");
                return null;
            }
            var sargs = [_]c.LLVMValueRef{
                c.LLVMConstInt(self.t_i32, self.tree.loc(idx).line, 0), ov.ref, iv.ref,
            };
            const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_index), self.r_str_index, &sargs, 3, "");
            self.emitTmpPush(rp);
            return .{ .ref = rp, .ty = .str_ };
        }
        if (ov.ty != .arr_) {
            self.unsupported(idx, "indexing a non-array value");
            return null;
        }
        const ety = ov.payload_ty orelse {
            self.unsupported(idx, "array without an element type");
            return null;
        };
        const iv = self.emitExpr(ix.index) orelse return null;
        if (iv.ty != .i64_) {
            self.unsupported(idx, "array index must be an integer");
            return null;
        }
        self.emitBoundsCheck(iv.ref, ov.ref, self.tree.loc(idx).line);
        const ep = self.elemSlotAddr(ov.ref, iv.ref, ety);
        return .{ .ref = c.LLVMBuildLoad2(self.builder, self.llvmTy(ety), ep, ""), .ty = ety, .payload_ty = null };
    }

    /// `xs[i] = v` — mismo bounds check que la lectura, luego store; la
    /// asignación produce su valor (es expresión: `let y = { xs[1] = 42 }`).
    fn emitElemAssign(self: *Emitter, idx: u32) ?Val {
        const as = self.tree.node(idx).assignment;
        const val0 = self.emitExpr(as.value) orelse return null;
        const ix = self.tree.node(as.target).index_expr;
        const ov = self.emitExpr(ix.object) orelse return null;
        if (ov.ty != .arr_) {
            self.unsupported(idx, "assignment into a non-array value");
            return null;
        }
        const ety = ov.payload_ty orelse {
            self.unsupported(idx, "array without an element type");
            return null;
        };
        // M6.c: un opcional escalar que entra al array baja a caja (slots
        // de 8 bytes, elem_pty del header).
        const val = self.coerceVal(val0, ety, null, idx) orelse return null;
        if (val.ty != ety) {
            self.unsupported(idx, "array element type mismatch");
            return null;
        }
        const iv = self.emitExpr(ix.index) orelse return null;
        if (iv.ty != .i64_) {
            self.unsupported(idx, "array index must be an integer");
            return null;
        }
        self.emitBoundsCheck(iv.ref, ov.ref, self.tree.loc(idx).line);
        const ep = self.elemSlotAddr(ov.ref, iv.ref, ety);
        self.emitStoreOwned(ep, val);
        return val;
    }

    // ── Structs (M2.b) ─────────────────────────────────────────────────────

    /// `P { x: 1, y: 2 }` → objeto heap `{ ptr def; x@8; y@16; … }`. Los
    /// campos se guardan en ORDEN DE DECLARACIÓN (el orden del literal es
    /// irrelevante — busca por nombre) y todos en slots de 8 bytes, que es
    /// lo que el descriptor del runtime espera al recorrerlos. Manejo como
    /// el handle del VM (aliasing, Hallazgo G): `let mut q = p` copia el
    /// puntero.
    fn emitStructLit(self: *Emitter, idx: u32) ?Val {
        const sl = self.tree.node(idx).struct_literal;
        // Literal de un struct genérico: el checker anotó la instancia
        // concreta (`Box<i32>`); su layout tiene los tipos de campo reales.
        const layout_name = if (sl.inst_name.len > 0) sl.inst_name else sl.name;
        const layout = self.structs.get(layout_name) orelse {
            self.unsupported(idx, "struct literal of an undeclared struct");
            return null;
        };
        if (layout.def == null) { // placeholder sin registrar (inconsistencia interna)
            self.unsupported(idx, "struct literal of an unregistered struct");
            return null;
        }
        const init_items = self.tree.extraSlice(sl.fields);
        const obj = self.emitAlloc(
            self.tree.loc(idx).line,
            c.LLVMConstInt(self.t_i64, @intCast(layout.size), 0),
            KIND_STRUCT,
        );
        // offset 0: puntero al descriptor (lo que print/eq leen del objeto).
        var didxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
        const dp = c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &didxs, 1, "");
        _ = c.LLVMBuildStore(self.builder, layout.def, dp);
        // Campos inicializados, en orden de evaluación del literal.
        for (init_items) |fi| {
            const f = self.tree.node(fi).struct_init_field;
            var slot: ?usize = null;
            for (layout.fields, 0..) |lf, i| {
                if (std.mem.eql(u8, lf.name, f.name)) slot = i;
            }
            const si = slot orelse {
                self.unsupported(idx, "struct literal field not in the declaration");
                return null;
            };
            var fv = self.emitExpr(f.value) orelse return null;
            // M6.c: campos en slots de 8 bytes — un par baja a caja.
            if (fv.ty == .pair_ and layout.fields[si].ty == .boxed_)
                fv = self.coerceToBox(fv, idx) orelse return null;
            if (fv.ty != layout.fields[si].ty) {
                self.unsupported(idx, "struct literal field type mismatch");
                return null;
            }
            const fp = self.fieldSlotAddr(obj, 8 + 8 * si);
            self.emitStoreOwned(fp, fv);
        }
        // Campos sin inicializar quedan en cero (el typechecker ya exige la
        // lista completa; esto sólo evita basura si alguien relaja esa regla).
        for (layout.fields, 0..) |lf, i| {
            var seen = false;
            for (init_items) |fi| {
                if (std.mem.eql(u8, self.tree.node(fi).struct_init_field.name, lf.name)) seen = true;
            }
            if (seen) continue;
            var zidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8 + 8 * i, 0)};
            const zp = c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &zidxs, 1, "");
            _ = c.LLVMBuildStore(self.builder, self.zeroInit(lf.ty), zp);
        }
        return .{ .ref = obj, .ty = .struct_, .sname = layout_name };
    }

    /// Dirección de un slot a byte offset fijo (campos de struct: `obj + 8 +
    /// 8 * i`; payload de enum: `obj + 16 + 8 * i`).
    fn fieldSlotAddr(self: *Emitter, obj: c.LLVMValueRef, byte_off: usize) c.LLVMValueRef {
        var idxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, byte_off, 0)};
        return c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &idxs, 1, "");
    }

    /// `Enum.Variant` → (enum, índice de variante) si el objeto es un
    /// identificador que nombra un enum declarado.
    fn resolveVariantPath(self: *Emitter, path: u32) ?VariantRef {
        const fa = self.tree.node(path).field_access;
        switch (self.tree.node(fa.object)) {
            .identifier => |enm| {
                const el = self.enums.get(enm) orelse return null;
                for (el.variants, 0..) |v, i| {
                    if (std.mem.eql(u8, v.name, fa.field)) return .{ .enum_name = enm, .index = i };
                }
                return null;
            },
            else => return null,
        }
    }

    /// El valor `Enum.Variant` (constante kind-0) — el VAL_ENUM del VM.
    fn variantConstVal(self: *Emitter, path: u32) ?Val {
        const vr = self.resolveVariantPath(path) orelse {
            self.unsupported(path, "pattern must be a literal, `_` or Enum.Variant");
            return null;
        };
        const el = self.enums.get(vr.enum_name).?;
        return .{ .ref = el.variants[vr.index].unit_const, .ty = .enum_ };
    }

    /// `p.x` — lectura de campo contra el layout del struct (cadena anidada
    /// `p.n.x` funciona: el objeto del campo es otro struct handle).
    fn emitFieldRead(self: *Emitter, idx: u32) ?Val {
        const fa = self.tree.node(idx).field_access;
        // `Enum.Variant` como valor → constante kind-0 (el VAL_ENUM del VM:
        // nombres sin payload, sirve tanto para accesos unit como para el
        // acceso pelón de una variante con payload).
        if (self.resolveVariantPath(idx)) |_| return self.variantConstVal(idx);
        const ov = self.emitExpr(fa.object) orelse return null;
        if (ov.ty != .struct_ or ov.sname == null) {
            self.unsupported(idx, "field access on a non-struct value");
            return null;
        }
        // Receptor nil (`let p: P` sin inicializador): el VM falla con
        // `cannot access field on nil` en la línea del acceso; sin guard el
        // GEP/load desreferencia NULL (SEGV).
        self.emitGuardTrue(
            c.LLVMBuildIsNull(self.builder, ov.ref, ""),
            self.tree.loc(idx).line,
            "cannot access field on nil",
        );
        const layout = self.structs.get(ov.sname.?) orelse {
            self.unsupported(idx, "field access on an unknown struct");
            return null;
        };
        var slot: ?usize = null;
        for (layout.fields, 0..) |lf, i| {
            if (std.mem.eql(u8, lf.name, fa.field)) slot = i;
        }
        const si = slot orelse {
            self.unsupported(idx, "unknown struct field");
            return null;
        };
        const fty = layout.fields[si].ty;
        const fp = self.fieldSlotAddr(ov.ref, 8 + 8 * si);
        return .{
            .ref = c.LLVMBuildLoad2(self.builder, self.llvmTy(fty), fp, ""),
            .ty = fty,
            .payload_ty = layout.fields[si].payload,
            .sname = layout.fields[si].sname, // struct field: cadena `p.q.x`
        };
    }

    /// `p.x = v` — escritura de campo; el objeto comparte identidad, así que
    /// la escritura se ve a través de todos los bindings (aliasing).
    fn emitFieldAssign(self: *Emitter, idx: u32) ?Val {
        const as = self.tree.node(idx).assignment;
        const val = self.emitExpr(as.value) orelse return null;
        const fa = self.tree.node(as.target).field_access;
        const ov = self.emitExpr(fa.object) orelse return null;
        if (ov.ty != .struct_ or ov.sname == null) {
            self.unsupported(idx, "field assignment on a non-struct value");
            return null;
        }
        // Misma guarda que la lectura: escribir `p.x` con `p` nil no debe
        // desreferenciar NULL (VM: `cannot access field on nil`).
        self.emitGuardTrue(
            c.LLVMBuildIsNull(self.builder, ov.ref, ""),
            self.tree.loc(idx).line,
            "cannot access field on nil",
        );
        const layout = self.structs.get(ov.sname.?) orelse {
            self.unsupported(idx, "field assignment on an unknown struct");
            return null;
        };
        var slot: ?usize = null;
        for (layout.fields, 0..) |lf, i| {
            if (std.mem.eql(u8, lf.name, fa.field)) slot = i;
        }
        const si = slot orelse {
            self.unsupported(idx, "unknown struct field");
            return null;
        };
        // M6.c: campos en slots de 8 bytes — un par baja a caja.
        var fv = val;
        if (fv.ty == .pair_ and layout.fields[si].ty == .boxed_)
            fv = self.coerceToBox(fv, idx) orelse return null;
        if (fv.ty != layout.fields[si].ty) {
            self.unsupported(idx, "struct field type mismatch");
            return null;
        }
        const fp = self.fieldSlotAddr(ov.ref, 8 + 8 * si);
        self.emitStoreOwned(fp, val);
        return val;
    }

    /// `Circle(2.5)` — construcción de variante con payload (constructor
    /// pelón, como el seed): objeto data (kind 1)
    /// `{ def; variant; kind=1; <payload@16> }`. Una variante sin payload
    /// construida con `()` devuelve la constante kind-0 (el VM sólo tiene
    /// VAL_ENUM para las unitarias).
    fn emitEnumConstruct(self: *Emitter, idx: u32, vr: VariantRef) ?Val {
        const el = self.enums.get(vr.enum_name) orelse return null; // registro falló
        const vl = el.variants[vr.index];
        const args = self.tree.extraSlice(self.tree.node(idx).call_expr.args);
        if (args.len != vl.fields.len) {
            self.unsupported(idx, "wrong number of payload arguments");
            return null;
        }
        if (args.len == 0) return .{ .ref = vl.unit_const, .ty = .enum_ };
        const size: i64 = 16 + 8 * @as(i64, @intCast(args.len));
        const obj = self.emitAlloc(self.tree.loc(idx).line, c.LLVMConstInt(self.t_i64, @intCast(size), 0), KIND_ENUM);
        var didxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
        _ = c.LLVMBuildStore(self.builder, el.def, c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &didxs, 1, ""));
        var vidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8, 0)};
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i32, @intCast(vr.index), 0), c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &vidxs, 1, ""));
        var kidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 12, 0)};
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i32, 1, 0), c.LLVMBuildGEP2(self.builder, self.t_i8, obj, &kidxs, 1, ""));
        for (args, 0..) |ai, i| {
            var av = self.emitExpr(ai) orelse return null;
            // Slots de 8 bytes del payload: un par baja a caja (M6.c).
            if (av.ty == .pair_ and vl.fields[i].ty == .boxed_)
                av = self.coerceToBox(av, idx) orelse return null;
            if (av.ty != vl.fields[i].ty) {
                self.unsupported(idx, "enum payload type mismatch");
                return null;
            }
            const sp = self.fieldSlotAddr(obj, 16 + 8 * i);
            self.emitStoreOwned(sp, av);
        }
        return .{ .ref = obj, .ty = .enum_ };
    }

    /// Trap del límite de globales del VM (`too many global variables`) en la
    /// línea del declarante que lo desborda; el resto del módulo es
    /// inalcanzable, como en el VM.
    fn reportGlobalLimit(self: *Emitter, idx: u32) void {
        self.ensureOpenBlock();
        const linev = c.LLVMConstInt(self.t_i32, self.tree.loc(idx).line, 0);
        const msgp = c.LLVMBuildGlobalStringPtr(self.builder, "too many global variables", "");
        var fargs = [_]c.LLVMValueRef{ linev, msgp };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_fail), self.r_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
    }

    fn emitModuleMain(self: *Emitter, items: []const u32) void {
        const mty = c.LLVMFunctionType(self.t_void, null, 0, 0);
        const mm = c.LLVMAddFunction(self.mod, "astra_module_main", mty);
        self.module_main = mm;
        const entry = c.LLVMAppendBasicBlockInContext(self.ctx, mm, "entry");
        self.cur_fn = mm;
        self.cur_returns_value = false;
        self.cur_ret = null;
        c.LLVMPositionBuilderAtEnd(self.builder, entry);
        if (self.dbg) |d| {
            const line: u32 = if (items.len > 0) self.tree.loc(items[0]).line else 1;
            self.dbg_scope = d.subprogram(mm, "main", line);
            self.dbg_in_fn = true;
            if (items.len > 0) self.setLoc(items[0]);
        }
        if (self.sanitizer) |s| self.addFnAttr(mm, sanitizerAttr(s));
        self.frame_owned.clearRetainingCapacity();
        self.frame_mark = self.emitTmpMark();
        self.pushScope();
        defer self.popScope();
        // Espejo del límite de globales del VM (vm.zig: VM_MAX_GLOBALS = 256):
        // las declaraciones fn/var/const de nivel superior consumen slot en
        // orden de fuente vía SET_GLOBAL, y definir la 257ª aborta con esa
        // línea y "too many global variables". El backend cuenta igual y emite
        // el mismo trap en runtime — los ficheros de límite casan byte a byte
        // y un programa que la VM rechaza no corre aquí en silencio.
        var vm_globals: u32 = 0;
        for (items) |it| {
            switch (self.tree.node(it)) {
                .fn_decl => |fd| {
                    // Una declaración genérica fuente no emite SET_GLOBAL en
                    // el VM (solo sus wrappers), así que no consume slot.
                    if (fd.generics.len > 0) continue;
                    if (vm_globals >= VM_MAX_GLOBALS) {
                        self.reportGlobalLimit(it);
                        return;
                    }
                    vm_globals += 1;
                },
                .var_decl, .const_decl => {
                    if (vm_globals >= VM_MAX_GLOBALS) {
                        self.reportGlobalLimit(it);
                        return;
                    }
                    vm_globals += 1;
                },
                // Los métodos de un impl son fn_decls de scope 0 con nombre
                // manglado: el VM emite su SET_GLOBAL en orden de fuente, así
                // que también consumen slot del límite de 256.
                .impl_decl => |im| {
                    if (im.generics.len > 0) continue;
                    for (self.tree.extraSlice(im.items)) |sub| {
                        if (std.meta.activeTag(self.tree.node(sub)) != .fn_decl) continue;
                        if (vm_globals >= VM_MAX_GLOBALS) {
                            self.reportGlobalLimit(sub);
                            return;
                        }
                        vm_globals += 1;
                    }
                },
                else => {},
            }
            switch (self.tree.node(it)) {
                .fn_decl => {},
                .var_decl, .const_decl => {
                    self.ensureOpenBlock();
                    self.emitGlobalDecl(it);
                },
                .struct_decl, .enum_decl, .type_alias => {}, // layout ya registrado en la pasada 0 (M2.b/M2.c)
                // `trait_decl` es solo firmas; `impl_decl` ya emitió sus
                // métodos en la pasada 3 (espejo del emitter bytecode).
                .trait_decl, .impl_decl => {},
                // Las declaraciones de módulo no tienen semántica en el
                // fichero único: el driver sólo llega aquí sin imports o con
                // `--single-file` (semántica del seed), y el emitter de
                // bytecode también las ignora. Rechazarlas aquí obligaba a
                // saltar los 3 fixtures de `module/`, que precisamente fijan
                // que el frontend las parsea y las descarta.
                .use_decl, .import_decl, .from_decl => {},
                else => {
                    self.ensureOpenBlock();
                    const m = self.emitTmpMark();
                    _ = self.emitExpr(it);
                    if (!self.isTerminated()) self.emitTmpClear(m);
                },
            }
            if (self.error_count > 0) return;
        }
        if (self.fns.get("main")) |mi| {
            self.ensureOpenBlock();
            var eargs = [_]c.LLVMValueRef{c.LLVMConstPointerNull(self.t_ptr)};
            _ = c.LLVMBuildCall2(self.builder, mi.fty, mi.val, &eargs, 1, "");
        }
        self.ensureOpenBlock();
        self.emitFrameCleanup(null);
    }

    fn emitCMain(self: *Emitter) void {
        const imty = c.LLVMFunctionType(c.LLVMInt32TypeInContext(self.ctx), null, 0, 0);
        const mf = c.LLVMAddFunction(self.mod, "main", imty);
        // wasm: el crt1 de wasi llama a `main` a través de un weak alias
        // (`undefined_weak:main`) que wasm-ld sólo resuelve con un símbolo
        // `.hidden`. Con visibilidad por defecto el alias queda colgando en el
        // stub `unreachable` y el módulo truena en `RuntimeError` al arrancar
        // (clang marca `main` `.hidden` exactamente por esto).
        if (self.targetIsWasm()) {
            c.LLVMSetVisibility(mf, c.LLVMHiddenVisibility);
            // El crt1 de wasi arranca llamando a `__main_void` (símbolo débil,
            // undefined en crt1.o). clang emite para wasm el alias oculto
            // `@__main_void = hidden alias i32(), ptr @main`; sin él el weak
            // alias queda colgando en el stub `unreachable` y el módulo truena
            // en `RuntimeError` al arrancar. Lo replicamos aquí.
            // local unnamed_addr no es necesario: el alias hereda la visibilidad
            // oculta del `main` al que apunta vía la resolución de wasm-ld.
            _ = c.LLVMAddAlias2(self.mod, imty, 0, mf, "__main_void");
        }
        if (self.sanitizer) |s| self.addFnAttr(mf, sanitizerAttr(s));
        const entry = c.LLVMAppendBasicBlockInContext(self.ctx, mf, "entry");
        self.cur_fn = mf;
        c.LLVMPositionBuilderAtEnd(self.builder, entry);
        // `@main` es sintético (sin línea Astra): se emite sin !dbg para no
        // atribuir sus instrucciones al último cuerpo emitido.
        if (self.dbg != null) {
            self.dbg_in_fn = false;
            c.LLVMSetCurrentDebugLocation(self.builder, null);
        }
        const fp = c.LLVMBuildGlobalStringPtr(self.builder, self.file_z, "");
        var fargs = [_]c.LLVMValueRef{fp};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_set_file), self.r_set_file, &fargs, 1, "");
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_init), self.r_init, null, 0, "");
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.module_main), self.module_main, null, 0, "");
        // Los globales son dueños de su referencia: se liberan antes de
        // astra_llvm_runtime_cleanup (que a su vez libera el buffer de
        // temporales). Iterar el mapa no exige orden: los refcounts son
        // independientes y `release(NULL)` es no-op.
        var git = self.globals.valueIterator();
        while (git.next()) |g| {
            if (!ownsRc(g.ty, g.payload_ty)) continue;
            const cur = c.LLVMBuildLoad2(self.builder, self.llvmTy(g.ty), g.val, "");
            if (self.rcRef(cur, g.ty, g.payload_ty)) |rr| self.emitReleaseRef(rr);
        }
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_cleanup), self.r_cleanup, null, 0, "");
        _ = c.LLVMBuildRet(self.builder, c.LLVMConstInt(c.LLVMInt32TypeInContext(self.ctx), 0, 0));
    }

    fn emitGlobalDecl(self: *Emitter, idx: u32) void {
        const vd = self.varDeclOf(idx);
        const vi = vd.value orelse return self.unsupported(idx, "top-level binding without an initializer");
        const val = self.emitExpr(vi) orelse {
            if (self.error_count == 0) self.unsupported(idx, "initializer produces no value");
            return;
        };
        const g = self.globals.get(vd.name) orelse return self.unsupported(idx, "unknown top-level binding");
        // M6.c: el inicializador coacciona a la forma del global (par o caja).
        const gv = self.coerceVal(val, g.ty, g.payload_ty, idx) orelse return;
        self.emitStoreOwned(g.val, gv);
    }

    // ── Bloques y sentencias ────────────────────────────────────────────────

    fn emitBlockValue(self: *Emitter, idx: u32) ?Val {
        const blk = self.tree.node(idx).block;
        self.pushScope();
        defer self.popScope();
        const stmts = self.tree.extraSlice(blk.stmts);
        for (stmts) |si| {
            self.ensureOpenBlock();
            self.emitStmt(si);
            if (self.error_count > 0) return null;
        }
        if (blk.tail) |ti| {
            self.ensureOpenBlock();
            return self.emitExpr(ti);
        }
        return null;
    }

    fn emitStmt(self: *Emitter, idx: u32) void {
        self.setLoc(idx);
        // Mark de temporales de la sentencia: todo objeto fresco que no acabe
        // almacenado (o retornado) se libera al terminarla. Las sentencias que
        // terminan el bloque (return/break/continue) limpian en su propio
        // camino; el `if` evita emitir código tras un terminador.
        const stmt_mark: ?c.LLVMValueRef = if (self.frame_mark != null) self.emitTmpMark() else null;
        switch (self.tree.node(idx)) {
            .expr_stmt => |e| _ = self.emitExpr(e),
            .var_decl, .const_decl => self.emitLocalDecl(idx),
            .if_expr => _ = self.emitIf(idx),
            .while_expr => self.emitWhile(idx),
            .for_expr => self.emitFor(idx),
            .break_stmt => self.emitBreak(idx),
            .continue_stmt => self.emitContinue(idx),
            .return_stmt => self.emitReturn(idx),
            .block => _ = self.emitBlockValue(idx),
            .match_expr => _ = self.emitMatch(idx),
            .struct_decl, .enum_decl, .type_alias => {}, // sin efecto en runtime; sólo se registran layouts de nivel superior
            else => _ = self.emitExpr(idx),
        }
        if (!self.isTerminated()) {
            if (stmt_mark) |m| self.emitTmpClear(m);
        }
    }

    fn emitLocalDecl(self: *Emitter, idx: u32) void {
        const vd = self.varDeclOf(idx);
        if (vd.value == null) {
            // `let a: [i32]` sin inicializador: la VM guarda nil y falla en el
            // primer uso (`cannot index nil`, `cannot access field on nil`…).
            // Los tipos con representación puntero lo modelan como NULL; un
            // escalar no tiene nil en el modelo LLVM (i64 0 mentiría sobre el
            // tipo), así que se rechaza limpio y el caso queda skip.
            const ann = self.annotTy(vd.type_node) orelse
                return self.unsupported(idx, "let without an initializer needs a type annotation");
            switch (ann.ty) {
                .i64_, .bool_, .f64_ => return self.unsupported(idx, "let without an initializer for a scalar type"),
                else => {},
            }
            const alloca = self.buildAlloca(self.llvmTy(ann.ty));
            // `let x: T?` sin valor: caja NULL / par `none` — el nil del VM.
            _ = c.LLVMBuildStore(self.builder, self.zeroInit(ann.ty), alloca);
            self.trackOwned(alloca, ann.ty, ann.payload);
            self.addLocal(vd.name, alloca, ann.ty, ann.payload, ann.payload_inner, ann.sname, ann.err_ty, ann.err_payload_inner, ann.err_sname);
            return;
        }
        const vi = vd.value.?;
        const val0 = self.emitExpr(vi) orelse {
            if (self.error_count == 0) self.unsupported(idx, "initializer produces no value");
            return;
        };
        // La anotación `T?` fija el tipo y su payload; sin anotación, el del
        // valor inferido (un `some(x)` lleva el tipo de x). El elemento del
        // payload (arrays, M13) viaja igual.
        const ann = self.annotTy(vd.type_node);
        const ty = if (ann) |at| at.ty else val0.ty;
        const payload = if (ann) |at| (at.payload orelse val0.payload_ty) else val0.payload_ty;
        const payload_inner = if (ann) |at| (at.payload_inner orelse val0.payload_inner) else val0.payload_inner;
        const sname = if (ann) |at| (at.sname orelse val0.sname) else val0.sname;
        const err_payload_ty = if (ann) |at| (at.err_ty orelse val0.err_payload_ty) else val0.err_payload_ty;
        const err_payload_inner = if (ann) |at| (at.err_payload_inner orelse val0.err_payload_inner) else val0.err_payload_inner;
        const err_sname = if (ann) |at| (at.err_sname orelse val0.err_sname) else val0.err_sname;
        const alloca = self.buildAlloca(self.llvmTy(ty));
        // M6.c: `let x: i32? = none` (caja NULL) y `let x: i32? = arr[0]`
        // coaccionan a la forma del slot; un `let x = some(1)` sin anotación
        // guarda el par tal cual.
        const val = self.coerceVal(val0, ty, payload, idx) orelse return;
        self.emitStoreOwned(alloca, val);
        self.trackOwned(alloca, ty, payload);
        self.addLocal(vd.name, alloca, ty, payload, payload_inner, sname, err_payload_ty, err_payload_inner, err_sname);
    }

    fn emitReturn(self: *Emitter, idx: u32) void {
        const rv = self.tree.node(idx).return_stmt;
        if (self.cur_returns_value) {
            const vi = rv orelse return self.unsupported(idx, "return without a value");
            const v0 = self.emitExpr(vi) orelse return;
            const v = self.coerceRet(v0, idx) orelse return;
            self.emitFrameCleanup(v);
        } else {
            if (rv) |vi| _ = self.emitExpr(vi); // evalúa por efectos y descarta
            self.emitFrameCleanup(null);
        }
    }

    fn emitWhile(self: *Emitter, idx: u32) void {
        const we = self.tree.node(idx).while_expr;
        const cond_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "wh_cond");
        const body_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "wh_body");
        const exit_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "wh_exit");
        _ = c.LLVMBuildBr(self.builder, cond_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, cond_bb);
        // Los temporales de la condición se liberan en cada iteración (el
        // clear de la sentencia `while` no llega hasta salir del loop).
        const cond_mark = if (self.frame_mark != null) self.emitTmpMark() else null;
        const cond = self.emitExpr(we.cond) orelse return;
        const cond_i1 = self.truthyI1(cond);
        if (cond_mark) |m| self.emitTmpClear(m);
        _ = c.LLVMBuildCondBr(self.builder, cond_i1, body_bb, exit_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, body_bb);
        // `continue` re-evalúa la condición (loop_start del seed es el
        // continue_target de NODE_WHILE); `break` sale directo al join.
        self.loops.append(self.a, .{ .break_bb = exit_bb, .continue_bb = cond_bb }) catch @panic("OOM");
        _ = self.emitBlockValue(we.body);
        _ = self.loops.pop();
        if (!self.isTerminated()) _ = c.LLVMBuildBr(self.builder, cond_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, exit_bb);
    }

    /// `for x in 0..n` / `for x in 1..=n` / `for x in arr` — replica el
    /// lowering del seed (NODE_FOR): almacen oculto de índice + límite/arr
    /// (los hidden_local del seed), la condición al frente, `x = i` al entrar
    /// al cuerpo y el incremento como objetivo de `continue`. El iterador se
    /// evalúa una sola vez y el alcance del loop (índice, límite y `x`) es
    /// propio.
    fn emitFor(self: *Emitter, idx: u32) void {
        const fe = self.tree.node(idx).for_expr;
        const is_range = std.meta.activeTag(self.tree.node(fe.iter)) == .range_expr;
        var inclusive = false;

        const cond_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "for_cond");
        const body_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "for_body");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "for_next");
        const exit_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "for_exit");

        self.pushScope();
        defer self.popScope();
        const i_alloca = self.buildAlloca(self.t_i64);
        var bound_alloca: c.LLVMValueRef = undefined; // for_end (i64) o for_arr (ptr)
        var elem_ty: Ty = .i64_; // tipo de la variable del loop

        if (is_range) {
            const rg = self.tree.node(fe.iter).range_expr;
            inclusive = rg.inclusive;
            const sv = if (rg.start_node) |sn| (self.emitExpr(sn) orelse return) else Val{ .ref = c.LLVMConstInt(self.t_i64, 0, 0), .ty = .i64_ };
            const en = rg.end_node orelse return self.unsupported(idx, "open-ended range is not supported in Astra-0");
            const ev = self.emitExpr(en) orelse return;
            if (sv.ty != .i64_ or ev.ty != .i64_) {
                self.unsupported(idx, "range bounds must be integers");
                return;
            }
            bound_alloca = self.buildAlloca(self.t_i64);
            self.emitStoreOwned(i_alloca, sv);
            self.emitStoreOwned(bound_alloca, ev);
        } else {
            const av = self.emitExpr(fe.iter) orelse return;
            if (av.ty != .arr_ and av.ty != .str_) {
                self.unsupported(idx, "for..in expects an array, a string or a range");
                return;
            }
            if (av.ty == .str_) {
                // Un string itera BYTE a BYTE: `c` es un string de 1 byte,
                // idéntico a `s[i]` (DEC-013). El mismo camino LEN+INDEX que el
                // array — el índice corre de 0 a len(s) y `astra_llvm_str_index`
                // recorta un byte — pero la variable del loop es `.str_`.
                elem_ty = .str_;
            } else {
                // `Val.payload_ty` del array es su tipo de elemento (M2.a): la
                // variable del loop se tipa con él (`for s in strs`, enums, …).
                elem_ty = av.payload_ty orelse return self.unsupported(idx, "array without an element type");
            }
            bound_alloca = self.buildAlloca(self.t_ptr);
            self.emitStoreOwned(bound_alloca, av);
            self.trackOwned(bound_alloca, av.ty, null);
            _ = c.LLVMBuildStore(self.builder, c.LLVMConstInt(self.t_i64, 0, 0), i_alloca);
        }
        _ = c.LLVMBuildBr(self.builder, cond_bb);

        // Condición: `i < end` (`<=` en rangos inclusivos) o `i < len(arr)`
        // — el len vive en el offset 0 del objeto (M2.a).
        c.LLVMPositionBuilderAtEnd(self.builder, cond_bb);
        const iv = c.LLVMBuildLoad2(self.builder, self.t_i64, i_alloca, "");
        const cmp = if (is_range) blk: {
            const bv = c.LLVMBuildLoad2(self.builder, self.t_i64, bound_alloca, "");
            break :blk c.LLVMBuildICmp(self.builder, if (inclusive) c.LLVMIntSLE else c.LLVMIntSLT, iv, bv, "");
        } else blk: {
            const ap = c.LLVMBuildLoad2(self.builder, self.t_ptr, bound_alloca, "");
            // Array nil (`let a: [i32]`): el VM falla con `cannot take length
            // of nil` al evaluar la condición; cargar `len` de NULL es SEGV.
            self.emitGuardTrue(
                c.LLVMBuildIsNull(self.builder, ap, ""),
                self.tree.loc(idx).line,
                "cannot take length of nil",
            );
            var lidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
            const lp = c.LLVMBuildGEP2(self.builder, self.t_i8, ap, &lidxs, 1, "");
            const len = c.LLVMBuildLoad2(self.builder, self.t_i64, lp, "");
            break :blk c.LLVMBuildICmp(self.builder, c.LLVMIntSLT, iv, len, "");
        };
        _ = c.LLVMBuildCondBr(self.builder, cmp, body_bb, exit_bb);

        // Cuerpo: la variable del loop toma el elemento actual (índice en
        // rangos, `arr[i]` sin bounds check en arrays — la condición ya
        // garantiza el rango).
        c.LLVMPositionBuilderAtEnd(self.builder, body_bb);
        const cur = if (is_range) iv else blk: {
            const ap = c.LLVMBuildLoad2(self.builder, self.t_ptr, bound_alloca, "");
            if (elem_ty == .str_) {
                // String: `s[i]` vía el helper, que recorta un byte y devuelve
                // un string FRESH con rc=1 — hay que registrarlo como temporal
                // para que el clear del frame pareje su alloc.
                var sargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, self.tree.loc(idx).line, 0), ap, iv };
                const sp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_index), self.r_str_index, &sargs, 3, "");
                self.emitTmpPush(sp);
                break :blk sp;
            }
            const ep = self.elemSlotAddr(ap, iv, elem_ty);
            break :blk c.LLVMBuildLoad2(self.builder, self.llvmTy(elem_ty), ep, "");
        };
        const var_alloca = self.buildAlloca(self.llvmTy(elem_ty));
        self.emitStoreOwned(var_alloca, .{ .ref = cur, .ty = elem_ty });
        self.trackOwned(var_alloca, elem_ty, null);
        self.addLocal(fe.var_name, var_alloca, elem_ty, null, null, null, null, null, null);
        self.loops.append(self.a, .{ .break_bb = exit_bb, .continue_bb = cont_bb }) catch @panic("OOM");
        _ = self.emitBlockValue(fe.body);
        _ = self.loops.pop();
        if (!self.isTerminated()) _ = c.LLVMBuildBr(self.builder, cont_bb);

        // Incremento (objetivo de `continue`) → de vuelta a la condición.
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
        const inxt = c.LLVMBuildAdd(self.builder, iv, c.LLVMConstInt(self.t_i64, 1, 0), "");
        _ = c.LLVMBuildStore(self.builder, inxt, i_alloca);
        _ = c.LLVMBuildBr(self.builder, cond_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, exit_bb);
    }

    fn emitBreak(self: *Emitter, idx: u32) void {
        if (self.loops.items.len == 0) return self.unsupported(idx, "`break` outside a loop");
        // La rama salta sin pasar por el clear de la sentencia: los temporales
        // de la iteración se liberan aquí. Los locales viven hasta el return
        // del frame (su alloca se reutiliza y el store libera el anterior).
        if (self.frame_mark) |m| self.emitTmpClear(m);
        _ = c.LLVMBuildBr(self.builder, self.loops.items[self.loops.items.len - 1].break_bb);
    }

    fn emitContinue(self: *Emitter, idx: u32) void {
        if (self.loops.items.len == 0) return self.unsupported(idx, "`continue` outside a loop");
        if (self.frame_mark) |m| self.emitTmpClear(m);
        _ = c.LLVMBuildBr(self.builder, self.loops.items[self.loops.items.len - 1].continue_bb);
    }

    fn emitIf(self: *Emitter, idx: u32) ?Val {
        const ie = self.tree.node(idx).if_expr;
        const cond = self.emitExpr(ie.cond) orelse return null;
        const has_else = ie.else_block != null;
        const then_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "if_then");
        const merge_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "if_merge");
        const else_bb: ?c.LLVMBasicBlockRef = if (has_else) c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "if_else") else null;
        _ = c.LLVMBuildCondBr(self.builder, self.truthyI1(cond), then_bb, else_bb orelse merge_bb);

        c.LLVMPositionBuilderAtEnd(self.builder, then_bb);
        const tval = self.emitBlockValue(ie.then_block);
        const t_term = self.isTerminated();
        var t_end = c.LLVMGetInsertBlock(self.builder);

        var eval: ?Val = null;
        var e_term = true;
        var e_end = then_bb;
        if (has_else) {
            c.LLVMPositionBuilderAtEnd(self.builder, else_bb.?);
            eval = self.emitBlockValue(ie.else_block.?);
            e_term = self.isTerminated();
            e_end = c.LLVMGetInsertBlock(self.builder);
        }

        // Los `br` a merge se posponen hasta aquí (M6.c): la unificación de
        // un par y una caja (`if c { some(1) } else { none }`) se emite en el
        // bloque MISMO del brazo que necesita convertirse — si se emitiera ya
        // en merge, el bloque-unión de la conversión no sería predecesor del
        // merge y el phi recibiría de bloques que no lo alcanzan.
        const unify = tval != null and eval != null and !t_term and !e_term;
        var tv: Val = tval orelse .{ .ref = c.LLVMConstNull(self.t_ptr), .ty = .boxed_ };
        var ev: Val = eval orelse tv;
        if (unify) {
            const Conv = enum { none, box_to_pair, pair_to_box };
            var conv_t: Conv = .none;
            var conv_e: Conv = .none;
            if (tv.ty != ev.ty) {
                if (tv.ty == .pair_ or ev.ty == .pair_) {
                    // Sube la caja a par si su payload es de par (escalar o
                    // string, c.2) — o si es la caja NULL de `none`, que
                    // toma prestado el payload del otro brazo; si no, baja
                    // el par a caja.
                    if (tv.ty == .boxed_) {
                        if (tv.payload_ty == null) tv.payload_ty = ev.payload_ty;
                        if (tv.payload_inner == null) tv.payload_inner = ev.payload_inner;
                        conv_t = if (tv.payload_ty) |pty| (if (isPairPayload(pty)) .box_to_pair else .pair_to_box) else .pair_to_box;
                    } else {
                        if (ev.payload_ty == null) ev.payload_ty = tv.payload_ty;
                        if (ev.payload_inner == null) ev.payload_inner = tv.payload_inner;
                        conv_e = if (ev.payload_ty) |pty| (if (isPairPayload(pty)) .box_to_pair else .pair_to_box) else .pair_to_box;
                    }
                } else {
                    self.unsupported(idx, "if branches have different types");
                    return null;
                }
            }
            if (conv_t != .none) {
                c.LLVMPositionBuilderAtEnd(self.builder, t_end);
                tv = if (conv_t == .box_to_pair) (self.coerceToPair(tv, idx) orelse return null) else (self.coerceToBox(tv, idx) orelse return null);
                t_end = c.LLVMGetInsertBlock(self.builder);
            }
            if (conv_e != .none) {
                c.LLVMPositionBuilderAtEnd(self.builder, e_end);
                ev = if (conv_e == .box_to_pair) (self.coerceToPair(ev, idx) orelse return null) else (self.coerceToBox(ev, idx) orelse return null);
                e_end = c.LLVMGetInsertBlock(self.builder);
            }
            if (tv.ty != ev.ty) {
                self.unsupported(idx, "if branches have different types");
                return null;
            }
        }
        if (!t_term) {
            c.LLVMPositionBuilderAtEnd(self.builder, t_end);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
        }
        if (!e_term) {
            c.LLVMPositionBuilderAtEnd(self.builder, e_end);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
        }

        c.LLVMPositionBuilderAtEnd(self.builder, merge_bb);
        if (unify) {
            const phi = c.LLVMBuildPhi(self.builder, self.llvmTy(tv.ty), "");
            var vals = [_]c.LLVMValueRef{ tv.ref, ev.ref };
            var bbs = [_]c.LLVMBasicBlockRef{ t_end, e_end };
            c.LLVMAddIncoming(phi, &vals, &bbs, 2);
            // El phi hereda el payload (y el sname) del brazo fijado: sin él,
            // un `let c = if … { some(1) } else { none }` guarda un par sin
            // payload estático y su print ulterior revienta en coerceToBox.
            return .{ .ref = phi, .ty = tv.ty, .payload_ty = tv.payload_ty, .payload_inner = tv.payload_inner, .sname = tv.sname };
        }
        return null;
    }

    // ── Expresiones ─────────────────────────────────────────────────────────

    fn emitExpr(self: *Emitter, idx: u32) ?Val {
        self.setLoc(idx);
        switch (self.tree.node(idx)) {
            .int_literal => |v| return .{ .ref = c.LLVMConstInt(self.t_i64, @as(u64, @bitCast(v)), 0), .ty = .i64_ },
            .float_literal => |v| return .{ .ref = c.LLVMConstReal(self.t_f64, v), .ty = .f64_ },
            .string_literal => |s| return self.emitStringLit(s),
            .bool_literal => |b| return .{ .ref = c.LLVMConstInt(self.t_i8, @intFromBool(b), 0), .ty = .bool_ },
            // none y nil son el mismo VAL_NIL del VM: la caja NULL, que
            // imprime "nil" (types/…, enums/option_basic).
            .none_expr, .nil_literal => return .{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .boxed_ },
            .some_expr => |inner| {
                const v = self.emitExpr(inner) orelse return null;
                return self.emitWrap(idx, TAG_SOME, v);
            },
            .ok_expr => |inner| {
                const v = self.emitExpr(inner) orelse return null;
                return self.emitWrap(idx, TAG_OK, v);
            },
            .err_expr => |inner| {
                const v = self.emitExpr(inner) orelse return null;
                return self.emitWrap(idx, TAG_ERR, v);
            },
            .try_expr => return self.emitTry(idx),
            .match_expr => return self.emitMatch(idx),
            .lambda_expr => return self.emitLambda(idx),
            .array_literal => return self.emitArrayLit(idx),
            .index_expr => return self.emitIndex(idx),
            .struct_literal => return self.emitStructLit(idx),
            .field_access => return self.emitFieldRead(idx),
            .identifier => |name| return self.emitIdent(idx, name),
            .binary_expr => return self.emitBinary(idx),
            .unary_expr => return self.emitUnary(idx),
            .call_expr => return self.emitCall(idx),
            .if_expr => return self.emitIf(idx),
            .assignment => return self.emitAssign(idx),
            .while_expr => {
                self.emitWhile(idx);
                return null;
            },
            .block => return self.emitBlockValue(idx),
            else => {
                self.unsupported(idx, "this expression form");
                return null;
            },
        }
    }

    /// Literal de string → global constante `{ i64 len; [len+1 x i8] data }`
    /// y su puntero como valor. La longitud va explícita (no un string C):
    /// el literal puede llevar NULs intercalados — `"a\0b"` del caso
    /// types/string_nul — y un puntero a C truncaría en el NUL (audit §2.14).
    fn emitStringLit(self: *Emitter, bytes: []const u8) Val {
        const len: u64 = bytes.len;
        const data_ty = c.LLVMArrayType(self.t_i8, @intCast(len + 1));
        // { header inmortal; len; data }: el valor es un puntero al campo len
        // (header+8). Así release/retain sobre un literal son no-ops y el
        // runtime sigue leyendo len en payload+0 sin casos especiales.
        var ftypes = [_]c.LLVMTypeRef{ self.t_i64, self.t_i64, data_ty };
        const s_ty = c.LLVMStructTypeInContext(self.ctx, &ftypes, 3, 0);
        const data_c = c.LLVMConstStringInContext2(self.ctx, bytes.ptr, len, 0);
        var elts = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i64, @bitCast(HDR_IMMORTAL), 0), c.LLVMConstInt(self.t_i64, len, 0), data_c };
        const sinit = c.LLVMConstNamedStruct(s_ty, &elts, 3);
        self.str_seq += 1;
        const name = std.fmt.allocPrintSentinel(self.a, "astrstr.{d}", .{self.str_seq}, 0) catch @panic("OOM");
        const g = c.LLVMAddGlobal(self.mod, s_ty, name);
        c.LLVMSetInitializer(g, sinit);
        c.LLVMSetLinkage(g, c.LLVMPrivateLinkage);
        c.LLVMSetUnnamedAddress(g, c.LLVMGlobalUnnamedAddr);
        var idxs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, 0, 0), c.LLVMConstInt(self.t_i32, 1, 0) };
        const payload = c.LLVMConstGEP2(s_ty, g, &idxs, 2);
        return .{ .ref = payload, .ty = .str_ };
    }

    /// `expr?` — con `ok`/`some` produce el payload; con `err` o `none` (NULL)
    /// devuelve la propia caja desde la función actual. El typechecker exige
    /// que la función devuelva un opcional, así que la propagación es un `ret`
    /// local con el mismo efecto que el frame-pop del TRY_UNWRAP del VM, sin
    /// setjmp/longjmp: cada `?` cruza exactamente un nivel de marco, y el
    /// caller ve la caja como resultado de la llamada — igual que el VM.
    fn emitTry(self: *Emitter, idx: u32) ?Val {
        const v0 = self.emitExpr(self.tree.node(idx).try_expr) orelse return null;
        if (v0.payload_ty == null or (v0.ty != .boxed_ and v0.ty != .pair_)) {
            self.unsupported(idx, "? operator requires a value with a known payload");
            return null;
        }
        const v = v0;
        const pty = v.payload_ty.?;
        const err_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "try_err");
        const ok_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "try_ok");
        if (v.ty == .pair_) {
            // M6.c: el par vive en SSA — el tag decide sin cargar nada. none
            // (3) o err (1) → propagar el par; ok/some → payload.
            const tag8 = c.LLVMBuildExtractValue(self.builder, v.ref, 0, "");
            const iserr = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tag8, c.LLVMConstInt(self.t_i8, TAG_ERR, 0), "");
            const isnone = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tag8, c.LLVMConstInt(self.t_i8, TAG_NONE, 0), "");
            const bad = c.LLVMBuildOr(self.builder, iserr, isnone, "");
            const bad_br = c.LLVMBuildCondBr(self.builder, bad, err_bb, ok_bb);
            self.coldBranch(bad_br, true);
            c.LLVMPositionBuilderAtEnd(self.builder, err_bb);
            if (!self.propagateTry(v, idx)) return null;
            c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
            const bits = c.LLVMBuildExtractValue(self.builder, v.ref, 1, "");
            return .{ .ref = self.fromBits(bits, pty), .ty = pty, .payload_ty = v.payload_inner, .sname = v.sname };
        }
        const tag_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "try_tag");
        const isnull = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, v.ref, c.LLVMConstPointerNull(self.t_ptr), "");
        const null_br = c.LLVMBuildCondBr(self.builder, isnull, err_bb, tag_bb);
        self.coldBranch(null_br, true);

        // none (NULL) o err (tag 1) → propagar; ok/some → payload.
        c.LLVMPositionBuilderAtEnd(self.builder, tag_bb);
        const tag = self.loadBoxTag(v.ref);
        const iserr = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tag, c.LLVMConstInt(self.t_i32, TAG_ERR, 0), "");
        const err_br = c.LLVMBuildCondBr(self.builder, iserr, err_bb, ok_bb);
        self.coldBranch(err_br, true);

        c.LLVMPositionBuilderAtEnd(self.builder, err_bb);
        if (!self.propagateTry(v, idx)) return null;

        c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
        return .{ .ref = self.loadBoxPayload(v.ref, pty), .ty = pty, .payload_ty = v.payload_inner, .sname = v.sname };
    }

    /// Camino de propagación de `?` (abierto en `err_bb`): coacciona el valor
    /// a la forma del retorno de la función (M6.c: par o caja), retiene si es
    /// puntero y hace el `ret` local — el mismo efecto que el frame-pop del
    /// TRY_UNWRAP del VM, sin setjmp/longjmp.
    fn propagateTry(self: *Emitter, v: Val, idx: u32) bool {
        const ret_lty = c.LLVMGetReturnType(c.LLVMGlobalGetValueType(self.cur_fn));
        if (self.cur_returns_value and (ret_lty == self.t_ptr or ret_lty == self.t_optpair)) {
            // El camino de propagación también sale del frame: retiene la
            // caja (si la hay) antes de liberar locales/temporales, igual que
            // un `return`.
            const pv = self.coerceRet(v, idx) orelse return false;
            self.emitFrameCleanup(pv);
            return true;
        } else if (!self.cur_returns_value) {
            // Módulo: el VM dice "try operator outside function" (frame_count
            // == 0); el typechecker zig lo rechaza antes, defensivo igual.
            self.emitFailMsg(self.tree.loc(idx).line, "try operator outside function");
            return true;
        } else {
            self.unsupported(idx, "? operator in a function that does not return an optional");
            return false;
        }
    }

    /// Llama a `astra_llvm_fail` sin condición y deja el bloque abierto tras
    /// él (la llamada no retorna; el bloque siguiente es el camino vivo).
    fn emitFailMsg(self: *Emitter, line: u32, msg: [*:0]const u8) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "fail_cont");
        _ = c.LLVMBuildBr(self.builder, fail_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        const linev = c.LLVMConstInt(self.t_i32, line, 0);
        const msgp = c.LLVMBuildGlobalStringPtr(self.builder, msg, "");
        var fargs = [_]c.LLVMValueRef{ linev, msgp };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_fail), self.r_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `match` sobre Option/Result, literales y booleanos (los enums de usuario
    /// llegan en M2). Réplica la bajada del emitter del seed: por brazo, test
    /// de patrón → bindings en el scope del brazo → guard → cuerpo; un guard
    /// que falla sale del scope (el binding se reclama, audit §4.3) y sigue el
    /// brazo siguiente. Sin brazo total (`_`/bind a secas), el backstop es el
    /// runtime error "no match arm matched" (OPCODE_MATCH_NONE).
    fn emitMatch(self: *Emitter, idx: u32) ?Val {
        const m = self.tree.node(idx).match_expr;
        const tv = self.emitExpr(m.target) orelse return null;
        const line = self.tree.loc(idx).line;
        const arms = self.tree.extraSlice(m.arms);
        if (arms.len > 32) {
            self.unsupported(idx, "more than 32 match arms");
            return null;
        }

        const merge_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "match_merge");
        const nomatch_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "match_none");

        var end_bbs: [32]c.LLVMBasicBlockRef = undefined;
        var end_vals: [32]c.LLVMValueRef = undefined;
        var n_ends: usize = 0; // brazos que caen en merge (no terminados)
        var all_valued = true; // todos esos brazos aportan valor
        var value_ty: ?Ty = null;
        var first_val: ?Val = null; // primer brazo valorado (forma fijada)

        for (arms) |ai| {
            const arm = self.tree.node(ai).match_arm;
            // Total sin guard: `_` o un bind a secas (el test no puede fallar).
            const total = if (arm.guard != null) false else switch (self.tree.node(arm.pattern)) {
                .pattern_wildcard, .pattern_bind => true,
                else => false,
            };

            var next_bb: ?c.LLVMBasicBlockRef = null;
            self.pushScope();
            if (total) {
                self.bindArmBinding(arm.pattern, tv);
                if (self.error_count > 0) return null;
            } else {
                // Brazo refutable: test → bind (sólo si coincide) → guard.
                const matched = self.patternTest(arm.pattern, tv) orelse return null;
                next_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "arm_next");
                const bind_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "arm_bind");
                const body_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "arm_body");
                _ = c.LLVMBuildCondBr(self.builder, matched, bind_bb, next_bb.?);

                c.LLVMPositionBuilderAtEnd(self.builder, bind_bb);
                self.bindArmBinding(arm.pattern, tv);
                if (self.error_count > 0) return null;

                if (arm.guard) |gi| {
                    const g = self.emitExpr(gi) orelse return null;
                    _ = c.LLVMBuildCondBr(self.builder, self.truthyI1(g), body_bb, next_bb.?);
                } else {
                    _ = c.LLVMBuildBr(self.builder, body_bb);
                }
                c.LLVMPositionBuilderAtEnd(self.builder, body_bb);
            }

            const av0 = self.emitExpr(arm.body);
            if (!self.isTerminated()) {
                var av = av0;
                if (av) |v0| {
                    var v = v0;
                    if (value_ty) |vt| {
                        if (vt != v.ty) {
                            // M6.c: par/caja mixtos entre brazos — el brazo
                            // posterior se coacciona a la forma ya fijada por
                            // el primero (domina su propio bloque); si no es
                            // convertible, rechazo honesto. La conversión
                            // puede abrir bloques (box_none/box_load/box_join),
                            // así que va ANTES de registrar el origen del phi
                            // y de ramificar a merge.
                            const u = self.unifyWithFixed(first_val.?, v, idx);
                            if (u == null or u.?.ty != vt) {
                                self.unsupported(idx, "match arms have different types");
                                return null;
                            }
                            v = u.?;
                        }
                    } else {
                        value_ty = v.ty;
                        first_val = v;
                    }
                    av = v;
                }
                end_bbs[n_ends] = c.LLVMGetInsertBlock(self.builder);
                _ = c.LLVMBuildBr(self.builder, merge_bb);
                if (av) |v| end_vals[n_ends] = v.ref else all_valued = false;
                n_ends += 1;
            }
            self.popScope();
            if (total) break; // los brazos siguientes son inalcanzables
            c.LLVMPositionBuilderAtEnd(self.builder, next_bb.?);
        }

        // El `next_bb` del último brazo refutable cae aquí (y un match sin
        // brazos entra directo): este es el backstop MATCH_NONE del VM.
        if (!self.isTerminated()) _ = c.LLVMBuildBr(self.builder, nomatch_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, nomatch_bb);
        const linev = c.LLVMConstInt(self.t_i32, line, 0);
        const msgp = c.LLVMBuildGlobalStringPtr(self.builder, "no match arm matched", "");
        var fargs = [_]c.LLVMValueRef{ linev, msgp };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_fail), self.r_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);

        c.LLVMPositionBuilderAtEnd(self.builder, merge_bb);
        if (n_ends > 0 and all_valued) {
            if (value_ty) |vt| {
                const phi = c.LLVMBuildPhi(self.builder, self.llvmTy(vt), "");
                c.LLVMAddIncoming(phi, &end_vals, &end_bbs, @intCast(n_ends));
                // Mismo contrato que el phi de emitIf: el resultado del match
                // conserva payload/sname del brazo que fijó la forma.
                return .{ .ref = phi, .ty = vt, .payload_ty = first_val.?.payload_ty, .payload_inner = first_val.?.payload_inner, .sname = first_val.?.sname };
            }
        }
        return null;
    }

    /// Vínculos del patrón en el scope del brazo: el nombre a secas (cualquier
    /// valor), o el payload de una variante builtin — `some(v)` carga los bits
    /// con el tipo estático del objetivo (sólo en el camino coincidente: la
    /// caja puede ser NULL). `_` no vincula nada; los literales no vinculan.
    fn bindArmBinding(self: *Emitter, pat: u32, tv: Val) void {
        switch (self.tree.node(pat)) {
            .pattern_bind => |name| {
                const alloca = self.buildAlloca(self.llvmTy(tv.ty));
                self.emitStoreOwned(alloca, tv);
                self.trackOwned(alloca, tv.ty, tv.payload_ty);
                self.addLocal(name, alloca, tv.ty, tv.payload_ty, tv.payload_inner, tv.sname, tv.err_payload_ty, tv.err_payload_inner, tv.err_sname);
            },
            .pattern_wildcard => {},
            .pattern_builtin_variant => |bv| {
                const pi = bv.payload orelse return;
                switch (self.tree.node(pi)) {
                    .pattern_wildcard => {},
                    .pattern_bind => |name| {
                        if (tv.ty != .boxed_ and tv.ty != .pair_) {
                            self.unsupported(pi, "payload pattern requires an Option/Result target");
                            return;
                        }
                        const is_err_arm = bv.kind == .err and tv.err_payload_ty != null;
                        const pty = (if (is_err_arm) tv.err_payload_ty else tv.payload_ty) orelse {
                            self.unsupported(pi, "cannot infer the payload type of this pattern");
                            return;
                        };
                        const p_inner = if (is_err_arm) tv.err_payload_inner else tv.payload_inner;
                        const p_sname = if (is_err_arm) tv.err_sname else tv.sname;
                        // Par (M6.c): el payload sale del extractvalue; caja:
                        // load del slot 8 — sólo en el camino coincidente.
                        // M13: el elemento del payload (arrays) viaja en
                        // tv.payload_inner — es lo que `x[0]` necesita.
                        const pv: Val = if (tv.ty == .pair_)
                            .{ .ref = self.fromBits(c.LLVMBuildExtractValue(self.builder, tv.ref, 1, ""), pty), .ty = pty, .payload_ty = p_inner }
                        else
                            .{ .ref = self.loadBoxPayload(tv.ref, pty), .ty = pty, .payload_ty = p_inner };
                        const alloca = self.buildAlloca(self.llvmTy(pty));
                        self.emitStoreOwned(alloca, pv);
                        self.trackOwned(alloca, pty, null);
                        self.addLocal(name, alloca, pty, p_inner, null, p_sname, null, null, null);
                    },
                    // Literal (`some(1)`): no vincula nada — el test ya
                    // comparó el payload. Anidados siguen sin soporte.
                    else => if (!self.isLiteralPat(pi)) self.unsupported(pi, "nested payload pattern"),
                }
            },
            // Vínculos de variante de enum: slots de payload del objetivo
            // (posiciónales, como la declaración) — sólo en el camino
            // coincidente, tras el test.
            .pattern_variant_bind => |vb| {
                if (tv.ty != .enum_) {
                    self.unsupported(pat, "variant pattern requires an enum target");
                    return;
                }
                const vr = self.resolveVariantPath(vb.variant) orelse {
                    self.unsupported(pat, "pattern must be Enum.Variant");
                    return;
                };
                const vl = self.enums.get(vr.enum_name).?.variants[vr.index];
                const binds = self.tree.extraSlice(vb.bindings);
                if (binds.len != vl.fields.len) {
                    self.unsupported(pat, "wrong number of payload bindings");
                    return;
                }
                for (binds, 0..) |bn, i| {
                    switch (self.tree.node(bn)) {
                        .pattern_wildcard => {},
                        .pattern_bind => |name| {
                            const ft = vl.fields[i].ty;
                            const sp = self.fieldSlotAddr(tv.ref, 16 + 8 * i);
                            const pv = c.LLVMBuildLoad2(self.builder, self.llvmTy(ft), sp, "");
                            const alloca = self.buildAlloca(self.llvmTy(ft));
                            self.emitStoreOwned(alloca, .{ .ref = pv, .ty = ft });
                            self.trackOwned(alloca, ft, vl.fields[i].payload);
                            self.addLocal(name, alloca, ft, vl.fields[i].payload, vl.fields[i].payload_inner, vl.fields[i].sname, null, null, null);
                        },
                        else => {
                            self.unsupported(bn, "nested payload pattern");
                            return;
                        },
                    }
                }
            },
            else => {},
        }
    }

    /// Test de patrón puro → i1 (los bindings los hace bindArmBinding, que
    /// corre sólo en el camino coincidente). Puede partir bloques — el test de
    /// tag carga de la caja y NULL no es dereferenceable —; el i1 devuelto es
    /// válido en la posición actual del builder.
    fn patternTest(self: *Emitter, pat: u32, tv: Val) ?c.LLVMValueRef {
        switch (self.tree.node(pat)) {
            // `_` y el bind a secas siempre coinciden (el guard refina luego).
            .pattern_wildcard, .pattern_bind => return c.LLVMConstInt(self.t_i1, 1, 0),
            .pattern_builtin_variant => |bv| {
                if (tv.ty != .boxed_ and tv.ty != .pair_) {
                    self.unsupported(pat, "variant pattern requires an Option/Result target");
                    return null;
                }
                const kind: u32 = switch (bv.kind) {
                    .ok => TAG_OK,
                    .err => TAG_ERR,
                    .some => TAG_SOME,
                    .none => TAG_NONE, // none es nil en el VM
                };
                if (tv.ty == .pair_) {
                    // M6.c: el tag vive en el par — sin NULL ni loads, y el
                    // test de payload literal compara el extractvalue.
                    const tag8 = c.LLVMBuildExtractValue(self.builder, tv.ref, 0, "");
                    var test_v = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tag8, c.LLVMConstInt(self.t_i8, kind, 0), "");
                    if (bv.payload) |pl| {
                        if (self.isLiteralPat(pl)) {
                            const pty = tv.payload_ty orelse {
                                self.unsupported(pat, "literal payload pattern without a known payload type");
                                return null;
                            };
                            const pv = Val{ .ref = self.fromBits(c.LLVMBuildExtractValue(self.builder, tv.ref, 1, ""), pty), .ty = pty };
                            const lit = self.emitExpr(pl) orelse return null;
                            const peq = self.emitEqI1(pl, pv, lit) orelse return null;
                            test_v = c.LLVMBuildAnd(self.builder, test_v, peq, "");
                        }
                    }
                    return test_v;
                }
                if (kind == 3) {
                    return c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tv.ref, c.LLVMConstPointerNull(self.t_ptr), "");
                }
                // non-NULL && tag == k; el load del tag sólo en el camino no-NULL.
                const isnull = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tv.ref, c.LLVMConstPointerNull(self.t_ptr), "");
                const tag_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pat_tag");
                const null_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pat_null");
                const join_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pat_join");
                _ = c.LLVMBuildCondBr(self.builder, isnull, null_bb, tag_bb);
                c.LLVMPositionBuilderAtEnd(self.builder, tag_bb);
                const isk = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, self.loadBoxTag(tv.ref), c.LLVMConstInt(self.t_i32, kind, 0), "");
                // Payload literal (`some(1)`): el test exige también la
                // igualdad del payload — SÓLO aquí, en tag_bb, el único
                // camino no-NULL (en null_bb la caja es NULL y leer el
                // payload sería OOB).
                var test_v = isk;
                if (bv.payload) |pl| {
                    if (self.isLiteralPat(pl)) {
                        const pty = tv.payload_ty orelse {
                            self.unsupported(pat, "literal payload pattern without a known payload type");
                            return null;
                        };
                        const pv = Val{ .ref = self.loadBoxPayload(tv.ref, pty), .ty = pty };
                        const lit = self.emitExpr(pl) orelse return null;
                        const peq = self.emitEqI1(pl, pv, lit) orelse return null;
                        test_v = c.LLVMBuildAnd(self.builder, isk, peq, "");
                    }
                }
                _ = c.LLVMBuildBr(self.builder, join_bb);
                c.LLVMPositionBuilderAtEnd(self.builder, null_bb);
                _ = c.LLVMBuildBr(self.builder, join_bb);
                c.LLVMPositionBuilderAtEnd(self.builder, join_bb);
                const phi = c.LLVMBuildPhi(self.builder, self.t_i1, "");
                var vals = [_]c.LLVMValueRef{ test_v, c.LLVMConstInt(self.t_i1, 0, 0) };
                var bbs = [_]c.LLVMBasicBlockRef{ tag_bb, null_bb };
                c.LLVMAddIncoming(phi, &vals, &bbs, 2);
                return phi;
            },
            .pattern_or => |list| {
                var acc: ?c.LLVMValueRef = null;
                for (self.tree.extraSlice(list)) |sp| {
                    const t = self.patternTest(sp, tv) orelse return null;
                    acc = if (acc) |a| c.LLVMBuildOr(self.builder, a, t, "") else t;
                }
                return acc orelse c.LLVMConstInt(self.t_i1, 1, 0);
            },
            .pattern_variant_bind => |vb| {
                // Mismo test que el patrón unit: la constante kind-0 contra
                // el objetivo — enum_eq con un lado kind-0 compara SÓLO por
                // nombres (el OPCODE_EQ del VM entre VAL_ENUM y
                // VAL_ENUM_DATA), así que el payload no participa en el test.
                const cv = self.variantConstVal(vb.variant) orelse return null;
                return self.emitEqI1(pat, tv, cv);
            },
            else => {
                // Literales (int/float/string/bool/nil) y `Enum.Variant` unit
                // (field_access): igualdad con el objetivo, la misma máquina
                // que `==` — para enums, consciente de los kinds del VM.
                const lit = self.emitExpr(pat) orelse return null;
                return self.emitEqI1(pat, tv, lit);
            },
        }
    }

    /// ¿El nodo de un payload de patrón es un literal (`some(1)`)? El test
    /// compara el payload y el binding no vincula nada en ese caso.
    fn isLiteralPat(self: *Emitter, n: u32) bool {
        return switch (std.meta.activeTag(self.tree.node(n))) {
            .int_literal, .float_literal, .string_literal, .bool_literal, .nil_literal, .unary_expr => true,
            else => false,
        };
    }

    /// `==`/`!=` como i1, compartido con los tests de patrón del match.
    fn emitEqI1(self: *Emitter, idx: u32, a: Val, b: Val) ?c.LLVMValueRef {
        // M6.c: par vs caja (p.ej. `a[0] == some(1)`) — el par baja a caja y
        // la igualdad sigue por el runtime, como el VM.
        var av = a;
        var bv = b;
        if (av.ty == .pair_ and bv.ty == .boxed_) av = self.coerceToBox(av, idx) orelse return null;
        if (bv.ty == .pair_ and av.ty == .boxed_) bv = self.coerceToBox(bv, idx) orelse return null;
        if (av.ty != bv.ty) {
            self.unsupported(idx, "comparison of mixed types");
            return null;
        }
        return switch (av.ty) {
            .str_ => blk: {
                var sargs = [_]c.LLVMValueRef{ av.ref, bv.ref };
                const eqv = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_eq), self.r_str_eq, &sargs, 2, "");
                break :blk c.LLVMBuildTrunc(self.builder, eqv, self.t_i1, "");
            },
            .boxed_ => blk: {
                var sargs = [_]c.LLVMValueRef{ av.ref, bv.ref };
                const eqv = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_boxed_eq), self.r_boxed_eq, &sargs, 2, "");
                break :blk c.LLVMBuildTrunc(self.builder, eqv, self.t_i1, "");
            },
            // Par vs par (M6.c): tag igual && payload igual, sin heap. El
            // payload compara como el boxed_eq del runtime: f64 por valor
            // (NaN != NaN), string por contenido, el resto por bits.
            .pair_ => blk: {
                const ta = c.LLVMBuildExtractValue(self.builder, av.ref, 0, "");
                const tb = c.LLVMBuildExtractValue(self.builder, bv.ref, 0, "");
                const teq = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, ta, tb, "");
                const ba = c.LLVMBuildExtractValue(self.builder, av.ref, 1, "");
                const bb = c.LLVMBuildExtractValue(self.builder, bv.ref, 1, "");
                const pty = av.payload_ty orelse bv.payload_ty;
                const peq = if (pty == .f64_)
                    c.LLVMBuildFCmp(self.builder, c.LLVMRealOEQ, self.fromBits(ba, .f64_), self.fromBits(bb, .f64_), "")
                else if (pty == .str_)
                    // c.2: contenido, no bits — dos copias distintas del
                    // mismo texto son iguales en boxed_eq y en value_eq.
                    blk2: {
                        var sargs = [_]c.LLVMValueRef{ self.fromBits(ba, .str_), self.fromBits(bb, .str_) };
                        const se = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_eq), self.r_str_eq, &sargs, 2, "");
                        break :blk2 c.LLVMBuildTrunc(self.builder, se, self.t_i1, "");
                    }
                else
                    c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, ba, bb, "");
                break :blk c.LLVMBuildAnd(self.builder, teq, peq, "");
            },
            .f64_ => c.LLVMBuildFCmp(self.builder, c.LLVMRealOEQ, av.ref, bv.ref, ""),
            .i64_, .bool_ => c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, av.ref, bv.ref, ""),
            // VM value_eq: estructural por elemento con el ptype del objeto
            // (la rama identidad del switch de vm.c es código muerto para dos
            // arrays; la temprana de value_eq compara elemento a elemento) —
            // en runtime, porque recursa por ptype.
            .arr_ => blk: {
                var aargs = [_]c.LLVMValueRef{ a.ref, b.ref };
                const r = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_array_eq), self.r_array_eq, &aargs, 2, "");
                break :blk c.LLVMBuildTrunc(self.builder, r, self.t_i1, "");
            },
            // VM value_eq de structs: estructural por def + campos (dos
            // objetos distintos con campos iguales son ==) — en runtime,
            // porque recorre los slots por ptype.
            .struct_ => blk: {
                var sargs = [_]c.LLVMValueRef{ a.ref, b.ref };
                const r = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_struct_eq), self.r_struct_eq, &sargs, 2, "");
                break :blk c.LLVMBuildTrunc(self.builder, r, self.t_i1, "");
            },
            // VM value_eq de enums: consciente de los dos kinds del VM
            // (VAL_ENUM por nombres, VAL_ENUM_DATA estructural) — el runtime
            // decide según el `kind` de cada objeto.
            .enum_ => blk: {
                var eargs = [_]c.LLVMValueRef{ a.ref, b.ref };
                const r = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_enum_eq), self.r_enum_eq, &eargs, 2, "");
                break :blk c.LLVMBuildTrunc(self.builder, r, self.t_i1, "");
            },
            // VM value_eq: los valores-función se comparan por identidad del
            // objeto `{ code, env }` (vm.c value_eq VAL_FN).
            .fn_ => c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, a.ref, b.ref, ""),
        };
    }
    fn emitIdent(self: *Emitter, idx: u32, name: []const u8) ?Val {
        if (self.lookupLocal(name)) |l| {
            return .{ .ref = c.LLVMBuildLoad2(self.builder, self.llvmTy(l.ty), l.alloca, ""), .ty = l.ty, .payload_ty = l.payload_ty, .payload_inner = l.payload_inner, .sname = l.sname, .err_payload_ty = l.err_payload_ty, .err_payload_inner = l.err_payload_inner, .err_sname = l.err_sname };
        }
        // Captura de closure: los parámetros siempre sombrean (el scope de
        // locales se busca primero), luego la pila de envs de las lambdas.
        if (self.lookupCapture(name)) |cp| {
            const env = c.LLVMGetParam(self.cur_fn, 0);
            const bits = self.loadEnvSlot(env, cp.index);
            return .{ .ref = self.fromBits(bits, cp.ty), .ty = cp.ty, .payload_ty = cp.payload_ty, .payload_inner = cp.payload_inner, .sname = cp.sname };
        }
        if (self.globals.get(name)) |g| {
            return .{ .ref = c.LLVMBuildLoad2(self.builder, self.llvmTy(g.ty), g.val, ""), .ty = g.ty, .payload_ty = g.payload_ty, .payload_inner = g.payload_inner, .sname = g.sname, .err_payload_ty = g.err_payload_ty, .err_payload_inner = g.err_payload_inner, .err_sname = g.err_sname };
        }
        // Función nombrada usada como valor (argumento, asignación…): se
        // empaqueta en el mismo objeto { code, env = NULL } que una lambda.
        if (self.fns.get(name)) |fi| {
            // M6.c: la ABI dinámica sólo sabe armar su firma con los tipos
            // reales del sitio de llamada (todo puntero para heap); una firma
            // con pares no es representable como valor — rechazo honesto.
            for (fi.params) |pp| {
                if (pp.ty == .pair_) {
                    self.unsupported(idx, "function with an unboxed optional parameter cannot be used as a value");
                    return null;
                }
            }
            if (fi.ret_ty == .pair_) {
                self.unsupported(idx, "function with an unboxed optional return cannot be used as a value");
                return null;
            }
            const obj = self.buildFnObject(fi.val, c.LLVMConstPointerNull(self.t_ptr), c.LLVMConstPointerNull(self.t_ptr), 0, self.tree.loc(idx).line);
            return .{ .ref = obj, .ty = .fn_, .payload_ty = fi.ret_ty, .sname = fi.ret_sname };
        }
        self.unsupported(idx, "unknown identifier");
        return null;
    }

    fn emitBinary(self: *Emitter, idx: u32) ?Val {
        const b = self.tree.node(idx).binary_expr;
        if (b.op == .and_and) return self.emitShortCircuit(idx, true);
        if (b.op == .or_or) return self.emitShortCircuit(idx, false);
        var lhs = self.emitExpr(b.left) orelse return null;
        var rhs = self.emitExpr(b.right) orelse return null;
        const line = self.tree.loc(idx).line;
        switch (b.op) {
            .eq_eq, .neq => {
                const e1 = self.emitEqI1(idx, lhs, rhs) orelse return null;
                var e8 = c.LLVMBuildZExt(self.builder, e1, self.t_i8, "");
                if (b.op == .neq) e8 = c.LLVMBuildXor(self.builder, e8, c.LLVMConstInt(self.t_i8, 1, 0), "");
                return .{ .ref = e8, .ty = .bool_ };
            },
            .lt, .gt, .le, .ge => {
                // M6.c: los pares no se ordenan — el runtime aborta con el
                // nombre del tag ("cannot compare some and some"), así que
                // bajan a caja y siguen su camino boxed de siempre.
                var lv = lhs;
                var rv = rhs;
                if (lv.ty == .pair_) lv = self.coerceToBox(lv, idx) orelse return null;
                if (rv.ty == .pair_) rv = self.coerceToBox(rv, idx) orelse return null;
                lhs = lv;
                rhs = rv;
                if (lhs.ty != rhs.ty) {
                    self.unsupported(idx, "comparison of mixed types");
                    return null;
                }
                if (lhs.ty == .str_) {
                    // Sólo los números se ordenan; `type_eq` deja pasar el caso
                    // y el runtime dice no (types/string_order_rejected). El
                    // runtime nombra los operandos reales, así que un string
                    // nil da `cannot compare nil and string` como el VM.
                    var oargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), lhs.ref, rhs.ref };
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_order_fail), self.r_str_order_fail, &oargs, 3, "");
                    return .{ .ref = c.LLVMConstInt(self.t_i8, 0, 0), .ty = .bool_ }; // inalcanzable: fail es noreturn
                }
                if (lhs.ty == .arr_ or lhs.ty == .fn_ or lhs.ty == .struct_ or lhs.ty == .enum_) {
                    // VM value_lt: aggregates no se ordenan, message con el
                    // nombre del tipo vía type_name (vm.c:933).
                    const msg: [*:0]const u8 = switch (lhs.ty) {
                        .arr_ => "cannot compare array and array",
                        .struct_ => "cannot compare struct and struct",
                        .enum_ => "cannot compare enum and enum",
                        else => "cannot compare function and function",
                    };
                    self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, msg);
                    return .{ .ref = c.LLVMConstInt(self.t_i8, 0, 0), .ty = .bool_ };
                }
                if (lhs.ty == .boxed_) {
                    // Igual que con strings, pero los nombres de tipo salen de
                    // los tags en runtime: "cannot compare some and some".
                    const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "cmp_fail");
                    const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "cmp_cont");
                    _ = c.LLVMBuildBr(self.builder, fail_bb);
                    c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
                    var sargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), lhs.ref, rhs.ref };
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_boxed_order_fail), self.r_boxed_order_fail, &sargs, 3, "");
                    _ = c.LLVMBuildUnreachable(self.builder);
                    c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
                    return .{ .ref = c.LLVMConstInt(self.t_i8, 0, 0), .ty = .bool_ }; // inalcanzable
                }
                if (lhs.ty == .f64_) {
                    const pred: c.LLVMRealPredicate = switch (b.op) {
                        .lt => c.LLVMRealOLT,
                        .gt => c.LLVMRealOGT,
                        .le => c.LLVMRealOLE,
                        .ge => c.LLVMRealOGE,
                        else => unreachable,
                    };
                    const cmp = c.LLVMBuildFCmp(self.builder, pred, lhs.ref, rhs.ref, "");
                    return .{ .ref = c.LLVMBuildZExt(self.builder, cmp, self.t_i8, ""), .ty = .bool_ };
                }
                if (lhs.ty != .i64_) {
                    self.unsupported(idx, "ordered comparison requires numbers");
                    return null;
                }
                const pred: c.LLVMIntPredicate = switch (b.op) {
                    .lt => c.LLVMIntSLT,
                    .gt => c.LLVMIntSGT,
                    .le => c.LLVMIntSLE,
                    .ge => c.LLVMIntSGE,
                    else => unreachable,
                };
                const cmp = c.LLVMBuildICmp(self.builder, pred, lhs.ref, rhs.ref, "");
                return .{ .ref = c.LLVMBuildZExt(self.builder, cmp, self.t_i8, ""), .ty = .bool_ };
            },
            .plus, .minus, .star, .slash, .percent => {
                if (lhs.ty != rhs.ty) {
                    self.unsupported(idx, "arithmetic of mixed types");
                    return null;
                }
                if (lhs.ty == .str_ and b.op == .plus) {
                    // Concatenación (typechecker: string + string -> string).
                    var sargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), lhs.ref, rhs.ref };
                    const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_concat), self.r_str_concat, &sargs, 3, "");
                    self.emitTmpPush(rp);
                    return .{ .ref = rp, .ty = .str_ };
                }
                if (lhs.ty == .f64_) {
                    const r = switch (b.op) {
                        .plus => c.LLVMBuildFAdd(self.builder, lhs.ref, rhs.ref, ""),
                        .minus => c.LLVMBuildFSub(self.builder, lhs.ref, rhs.ref, ""),
                        .star => c.LLVMBuildFMul(self.builder, lhs.ref, rhs.ref, ""),
                        .slash => self.emitDivRem(lhs.ref, rhs.ref, line, false, .f64_),
                        .percent => self.emitDivRem(lhs.ref, rhs.ref, line, true, .f64_),
                        else => unreachable,
                    };
                    self.setFastMath(r);
                    return .{ .ref = r, .ty = .f64_ };
                }
                if (lhs.ty != .i64_) {
                    self.unsupported(idx, "arithmetic requires numbers");
                    return null;
                }
                const r = switch (b.op) {
                    .plus => c.LLVMBuildAdd(self.builder, lhs.ref, rhs.ref, ""),
                    .minus => c.LLVMBuildSub(self.builder, lhs.ref, rhs.ref, ""),
                    .star => c.LLVMBuildMul(self.builder, lhs.ref, rhs.ref, ""),
                    .slash => self.emitDivRem(lhs.ref, rhs.ref, line, false, .i64_),
                    .percent => self.emitDivRem(lhs.ref, rhs.ref, line, true, .i64_),
                    else => unreachable,
                };
                return .{ .ref = r, .ty = .i64_ };
            },
            .amp, .pipe, .caret, .shl, .shr => {
                if (lhs.ty != .i64_ or rhs.ty != .i64_) {
                    self.unsupported(idx, "bitwise operation requires integers");
                    return null;
                }
                const r = switch (b.op) {
                    .amp => c.LLVMBuildAnd(self.builder, lhs.ref, rhs.ref, ""),
                    .pipe => c.LLVMBuildOr(self.builder, lhs.ref, rhs.ref, ""),
                    .caret => c.LLVMBuildXor(self.builder, lhs.ref, rhs.ref, ""),
                    .shl => self.emitShift(lhs.ref, rhs.ref, line, true),
                    .shr => self.emitShift(lhs.ref, rhs.ref, line, false),
                    else => unreachable,
                };
                return .{ .ref = r, .ty = .i64_ };
            },
            else => {
                self.unsupported(idx, "binary operator");
                return null;
            },
        }
    }

    fn emitUnary(self: *Emitter, idx: u32) ?Val {
        const u = self.tree.node(idx).unary_expr;
        const v = self.emitExpr(u.operand) orelse return null;
        switch (u.op) {
            .minus => {
                if (v.ty == .f64_) {
                    const neg = c.LLVMBuildFNeg(self.builder, v.ref, "");
                    self.setFastMath(neg);
                    return .{ .ref = neg, .ty = .f64_ };
                }
                if (v.ty != .i64_) {
                    self.unsupported(idx, "negation requires a number");
                    return null;
                }
                const zero = c.LLVMConstInt(self.t_i64, 0, 0);
                return .{ .ref = c.LLVMBuildSub(self.builder, zero, v.ref, ""), .ty = .i64_ };
            },
            .tilde => {
                if (v.ty != .i64_) {
                    self.unsupported(idx, "bitwise not requires an integer");
                    return null;
                }
                const allones = c.LLVMConstInt(self.t_i64, std.math.maxInt(u64), 0);
                return .{ .ref = c.LLVMBuildXor(self.builder, v.ref, allones, ""), .ty = .i64_ };
            },
            .bang => {
                const t = self.truthyI1(v);
                const f = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, t, c.LLVMConstInt(self.t_i1, 0, 0), "");
                return .{ .ref = c.LLVMBuildZExt(self.builder, f, self.t_i8, ""), .ty = .bool_ };
            },
            else => {
                self.unsupported(idx, "unary operator");
                return null;
            },
        }
    }

    fn emitShortCircuit(self: *Emitter, idx: u32, is_and: bool) ?Val {
        const b = self.tree.node(idx).binary_expr;
        const lhs = self.emitExpr(b.left) orelse return null;
        const lcond = self.truthyI1(lhs);
        const rhs_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "sc_rhs");
        const short_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "sc_short");
        const merge_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "sc_merge");
        if (is_and) {
            _ = c.LLVMBuildCondBr(self.builder, lcond, rhs_bb, short_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, rhs_bb);
            const rhs = self.emitExpr(b.right) orelse return null;
            const rcond = self.truthyI1(rhs);
            const rhs_end = c.LLVMGetInsertBlock(self.builder);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, short_bb);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, merge_bb);
            const phi = c.LLVMBuildPhi(self.builder, self.t_i1, "");
            var vals = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i1, 0, 0), rcond };
            var bbs = [_]c.LLVMBasicBlockRef{ short_bb, rhs_end };
            c.LLVMAddIncoming(phi, &vals, &bbs, 2);
            return .{ .ref = c.LLVMBuildZExt(self.builder, phi, self.t_i8, ""), .ty = .bool_ };
        } else {
            _ = c.LLVMBuildCondBr(self.builder, lcond, short_bb, rhs_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, short_bb);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, rhs_bb);
            const rhs = self.emitExpr(b.right) orelse return null;
            const rcond = self.truthyI1(rhs);
            const rhs_end = c.LLVMGetInsertBlock(self.builder);
            _ = c.LLVMBuildBr(self.builder, merge_bb);
            c.LLVMPositionBuilderAtEnd(self.builder, merge_bb);
            const phi = c.LLVMBuildPhi(self.builder, self.t_i1, "");
            var vals = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i1, 1, 0), rcond };
            var bbs = [_]c.LLVMBasicBlockRef{ short_bb, rhs_end };
            c.LLVMAddIncoming(phi, &vals, &bbs, 2);
            return .{ .ref = c.LLVMBuildZExt(self.builder, phi, self.t_i8, ""), .ty = .bool_ };
        }
    }

    fn emitAssign(self: *Emitter, idx: u32) ?Val {
        const as = self.tree.node(idx).assignment;
        // Escritura en LValue más allá de los identificadores: elementos de
        // array (Hallazgo B) y campos de struct.
        switch (self.tree.node(as.target)) {
            .index_expr => return self.emitElemAssign(idx),
            .field_access => return self.emitFieldAssign(idx),
            else => {},
        }
        const val = self.emitExpr(as.value) orelse return null;
        const target_name = switch (self.tree.node(as.target)) {
            .identifier => |nm| nm,
            else => {
                self.unsupported(idx, "assignment target must be a variable");
                return null;
            },
        };
        if (self.lookupLocal(target_name)) |l| {
            // M6.c: la forma del slot manda (par ↔ caja) — `x = arr[0]` sobre
            // un local par desempaqueta; `x = some(1)` sobre un slot caja
            // empaqueta.
            const sv = self.coerceVal(val, l.ty, l.payload_ty, idx) orelse return null;
            self.emitStoreOwned(l.alloca, sv);
        } else if (self.lookupCapture(target_name) != null) {
            // §30.5: los closures capturan por valor — no hay ninguna celda
            // a la que escribir, el env es un snapshot (el typechecker zig ya
            // lo rechaza antes; defensivo como el emitter del seed).
            self.unsupported(idx, "cannot assign to a captured variable (closures capture by value)");
            return null;
        } else if (self.globals.get(target_name)) |g| {
            const sv = self.coerceVal(val, g.ty, g.payload_ty, idx) orelse return null;
            self.emitStoreOwned(g.val, sv);
        } else {
            self.unsupported(idx, "assignment to an unknown variable");
            return null;
        }
        return val; // la asignación produce su valor
    }

    fn emitCall(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        // Static method dispatch (Phase 2.3 step 4, espejo de emitter.zig):
        // el checker anotó el callee con el global manglado (`Point.add`,
        // `Point.Math.add`), así que se llama a esa fn con el receptor como
        // argumento 0 — después del env, igual que el frame del VM.
        const callee_node = self.tree.node(call.callee);
        if (std.meta.activeTag(callee_node) == .field_access and callee_node.field_access.method.len > 0) {
            return self.emitMethodCall(idx, callee_node.field_access.method, callee_node.field_access.object);
        }
        // DEC-027 (fase E2): `x.copy()` — the receiver is the callee's
        // object (never in call.args). Sits before the variant/dynamic
        // paths, which would lower it as a field READ and fail.
        if (std.meta.activeTag(callee_node) == .field_access and
            callee_node.field_access.method.len == 0 and
            callee_node.field_access.field.len == 4 and
            std.mem.eql(u8, callee_node.field_access.field, "copy"))
        {
            return self.emitCopy(idx);
        }
        switch (callee_node) {
            .identifier => |name0| {
                // Phase 2.4 step 2b: dentro del cuerpo de una instancia, el
                // callee genérico se resuelve a la instancia concreta
                // (`identity` → `identity<i32>`) por el nodo del callee.
                const name = self.instanceCallee(call.callee, name0);
                // DEC-022/026: `transfer(x);` — nil-red, no call (see
                // emitTransfer). Sits before the fn/variant tables.
                if (std.mem.eql(u8, name, "transfer")) return self.emitTransfer(idx);
                if (std.mem.eql(u8, name, "print")) return self.emitPrint(idx);
                if (std.mem.eql(u8, name, "len")) return self.emitLen(idx);
                if (std.mem.eql(u8, name, "to_string")) return self.emitToString(idx);
                if (std.mem.eql(u8, name, "read_file")) return self.emitReadFile(idx);
                if (std.mem.eql(u8, name, "ord")) return self.emitOrd(idx);
                if (std.mem.eql(u8, name, "substr")) return self.emitSubstr(idx);
                if (std.mem.eql(u8, name, "push")) return self.emitPush(idx);
                if (std.mem.eql(u8, name, "str_to_int")) return self.emitStrToInt(idx);
                if (std.mem.eql(u8, name, "chr")) return self.emitChr(idx);
                if (std.mem.eql(u8, name, "read_line")) return self.emitReadLine(idx);
                const info = self.fns.get(name) orelse {
                    // Constructor pelón de variante de enum: `Circle(x)`
                    // (el seed resuelve la variante en cualquier enum).
                    if (self.variant_map.get(name)) |vr| return self.emitEnumConstruct(idx, vr);
                    // No es una fn nombrada: puede ser un valor de función en
                    // un local/global (lambda o referencia a fn) — llamada
                    // dinámica vía el objeto { code, env }.
                    return self.emitDynamicCall(idx, call.callee);
                };
                const args = self.tree.extraSlice(call.args);
                var abuf: [17]c.LLVMValueRef = undefined;
                if (args.len + 1 > abuf.len) {
                    self.unsupported(idx, "too many arguments");
                    return null;
                }
                // Convención uniforme: las funciones nombradas no capturan,
                // así que su env es NULL (parámetro 0 ignorado en el callee).
                abuf[0] = c.LLVMConstPointerNull(self.t_ptr);
                for (args, 0..) |ai, i| {
                    const av0 = self.emitExpr(ai) orelse return null;
                    // M6.c: coacciona a la forma declarada del parámetro —
                    // `f(arr[0])` desempaqueta la caja cargada; `f(none)`
                    // sube la caja NULL a par sin tocar memoria.
                    const av = if (i < info.params.len)
                        (self.coerceVal(av0, info.params[i].ty, info.params[i].payload, ai) orelse return null)
                    else
                        av0;
                    abuf[i + 1] = av.ref;
                }
                self.emitDepthGuard(self.tree.loc(idx).line);
                const rv = c.LLVMBuildCall2(self.builder, info.fty, info.val, &abuf, @intCast(args.len + 1), "");
                self.emitDepthPop();
                if (info.returns_value) {
                    if (self.rcRef(rv, info.ret_ty.?, info.ret_payload)) |tr| self.emitTmpPush(tr);
                    return .{ .ref = rv, .ty = info.ret_ty.?, .payload_ty = info.ret_payload, .payload_inner = info.ret_payload_inner, .sname = info.ret_sname, .err_payload_ty = info.ret_err_ty, .err_payload_inner = info.ret_err_payload_inner, .err_sname = info.ret_err_sname };
                }
                return null;
            },
            else => {
                // `Enum.Variant(args)` — construcción calificada (DEC-008,
                // research/027 §4): única ortografía legal de una variante
                // de usuario; el constructor pelón sigue resolviendo arriba
                // para cualquier cosa que el checker haya dejado pasar.
                if (std.meta.activeTag(callee_node) == .field_access) {
                    if (self.resolveVariantPath(call.callee)) |vr| return self.emitEnumConstruct(idx, vr);
                }
                return self.emitDynamicCall(idx, call.callee);
            },
        }
    }

    /// Guard de profundidad (espejo de VM OPCODE_CALL / C OPCODE_CALL): con
    /// 256 llamadas de usuario ya vivas, la siguiente aborta con
    /// `call depth exceeded` en la línea del call site. Sin esto la ruta
    /// nativa corre hasta el límite del stack del SO y muere por señal
    /// (frame_overflow), donde el VM da un diagnóstico limpio.
    fn emitDepthGuard(self: *Emitter, line: u32) void {
        const cur = c.LLVMBuildLoad2(self.builder, self.t_i64, self.depth_global, "");
        const limit = c.LLVMConstInt(self.t_i64, VM_CALL_DEPTH, 0);
        const over = c.LLVMBuildICmp(self.builder, c.LLVMIntUGE, cur, limit, "");
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "depth_fail");
        const ok_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "depth_ok");
        const depth_br = c.LLVMBuildCondBr(self.builder, over, fail_bb, ok_bb);
        self.coldBranch(depth_br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        const linev = c.LLVMConstInt(self.t_i32, line, 0);
        const msgp = c.LLVMBuildGlobalStringPtr(self.builder, "call depth exceeded", "");
        var fargs = [_]c.LLVMValueRef{ linev, msgp };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_fail), self.r_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, ok_bb);
        const inc = c.LLVMBuildAdd(self.builder, cur, c.LLVMConstInt(self.t_i64, 1, 0), "");
        _ = c.LLVMBuildStore(self.builder, inc, self.depth_global);
    }

    /// Sale del frame de usuario recién llamado (el error es fatal y termina
    /// el proceso, así que el contador nunca necesita deshacerse por longjmp).
    fn emitDepthPop(self: *Emitter) void {
        const cur = c.LLVMBuildLoad2(self.builder, self.t_i64, self.depth_global, "");
        const dec = c.LLVMBuildSub(self.builder, cur, c.LLVMConstInt(self.t_i64, 1, 0), "");
        _ = c.LLVMBuildStore(self.builder, dec, self.depth_global);
    }

    /// Nombre efectivo de un callee: dentro del wrapper de una instancia, el
    /// ident registrado en los rewrites apunta al global de esa instancia.
    fn instanceCallee(self: *Emitter, callee_idx: u32, name: []const u8) []const u8 {
        const inst = self.current_instance orelse return name;
        for (inst.rewrites) |rw| {
            if (rw.callee == callee_idx) return rw.name;
        }
        return name;
    }

    /// `receiver.m(args)` con dispatch estático: el checker ya resolvió el
    /// global manglado (`Point.add`) y el receptor viaja como argumento 0.
    /// La firma del callee incluye `self` en `params[0]`, así que el buffer es
    /// env + receptor + args.
    fn emitMethodCall(self: *Emitter, idx: u32, method: []const u8, recv_node: u32) ?Val {
        const info = self.fns.get(method) orelse {
            self.unsupported(idx, "method not declared");
            return null;
        };
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        var abuf: [17]c.LLVMValueRef = undefined;
        if (args.len + 2 > abuf.len) {
            self.unsupported(idx, "too many arguments");
            return null;
        }
        abuf[0] = c.LLVMConstPointerNull(self.t_ptr);
        const recv = self.emitExpr(recv_node) orelse return null;
        abuf[1] = recv.ref;
        for (args, 0..) |ai, i| {
            const av0 = self.emitExpr(ai) orelse return null;
            // info.params[0] es el receptor; los reales empiezan en 1 (M6.c).
            const pi = i + 1;
            const av = if (pi < info.params.len)
                (self.coerceVal(av0, info.params[pi].ty, info.params[pi].payload, ai) orelse return null)
            else
                av0;
            abuf[i + 2] = av.ref;
        }
        self.emitDepthGuard(self.tree.loc(idx).line);
        const rv = c.LLVMBuildCall2(self.builder, info.fty, info.val, &abuf, @intCast(args.len + 2), "");
        self.emitDepthPop();
        if (info.returns_value) {
            if (self.rcRef(rv, info.ret_ty.?, info.ret_payload)) |tr| self.emitTmpPush(tr);
            return .{ .ref = rv, .ty = info.ret_ty.?, .payload_ty = info.ret_payload, .payload_inner = info.ret_payload_inner, .sname = info.ret_sname, .err_payload_ty = info.ret_err_ty, .err_payload_inner = info.ret_err_payload_inner, .err_sname = info.ret_err_sname };
        }
        return null;
    }

    /// Llamada a un valor de función (lambda o referencia a fn pasada como
    /// argumento): `code(env, args...)` a través del objeto { code, env }.
    /// La firma LLVM se arma en el sitio de llamada con los tipos reales de
    /// los argumentos y el retorno estático del callee (payload_ty), que el
    /// typechecker garantiza compatibles.
    fn emitDynamicCall(self: *Emitter, idx: u32, callee: u32) ?Val {
        const fv = self.emitExpr(callee) orelse return null;
        if (fv.ty != .fn_) {
            self.unsupported(idx, "call of a non-function value");
            return null;
        }
        // `let f: fn(...)` sin inicializador es nil: el VM falla con `cannot
        // call non-function value`; cargar code/env de NULL es SEGV.
        self.emitGuardTrue(
            c.LLVMBuildIsNull(self.builder, fv.ref, ""),
            self.tree.loc(idx).line,
            "cannot call non-function value",
        );
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        var abuf: [17]c.LLVMValueRef = undefined;
        var fbuf: [17]c.LLVMTypeRef = undefined;
        if (args.len + 1 > abuf.len) {
            self.unsupported(idx, "too many arguments");
            return null;
        }
        fbuf[0] = self.t_ptr; // env
        for (args, 0..) |ai, i| {
            var av = self.emitExpr(ai) orelse return null;
            // ABI dinámica (M6.c): el callee puede ser cualquier lambda o
            // fn-value, así que un opcional viaja siempre como caja.
            if (av.ty == .pair_) av = self.coerceToBox(av, ai) orelse return null;
            abuf[i + 1] = av.ref;
            fbuf[i + 1] = self.llvmTy(av.ty);
        }
        // El objeto: { ptr code; ptr env } — code en el offset 0, env en 8.
        var cidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
        const codep = c.LLVMBuildGEP2(self.builder, self.t_i8, fv.ref, &cidxs, 1, "");
        const code = c.LLVMBuildLoad2(self.builder, self.t_ptr, codep, "");
        var eidxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8, 0)};
        const envp = c.LLVMBuildGEP2(self.builder, self.t_i8, fv.ref, &eidxs, 1, "");
        const env = c.LLVMBuildLoad2(self.builder, self.t_ptr, envp, "");
        abuf[0] = env;
        const ret_lty = if (fv.payload_ty) |rt| self.llvmTy(rt) else self.t_void;
        const fty = c.LLVMFunctionType(ret_lty, &fbuf, @intCast(args.len + 1), 0);
        self.emitDepthGuard(self.tree.loc(idx).line);
        const rv = c.LLVMBuildCall2(self.builder, fty, code, &abuf, @intCast(args.len + 1), "");
        self.emitDepthPop();
        if (fv.payload_ty) |rt| {
            if (isPtrTy(rt)) self.emitTmpPush(rv);
            return .{ .ref = rv, .ty = rt, .sname = fv.sname };
        }
        return null;
    }

    /// DEC-026 nil-red (R4): `transfer(x);` stores the nil-for-type into the
    /// binding through emitStoreOwned (so the replaced aggregate is released
    /// — the LLVM route owns rc) and produces no value, exactly like print.
    /// Scalars cannot reach here: typecheck rejects them (DEC-026 §2) —
    /// zeroInit has no scalar nil by design.
    fn emitTransfer(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            self.unsupported(idx, "transfer expects one variable");
            return null;
        }
        const name = switch (self.tree.node(args[0])) {
            .identifier => |nm| nm,
            else => {
                self.unsupported(idx, "transfer expects a variable");
                return null;
            },
        };
        if (self.lookupLocal(name)) |l| {
            self.emitStoreOwned(l.alloca, .{ .ref = self.zeroInit(l.ty), .ty = l.ty, .payload_ty = l.payload_ty, .sname = l.sname });
            return null;
        }
        if (self.lookupCapture(name) != null) {
            // Unreachable: a captured binding is aliased, so S2 rejects the
            // transfer before emit (defensive, mirroring emitAssign).
            self.unsupported(idx, "cannot transfer a captured variable");
            return null;
        }
        if (self.globals.get(name)) |g| {
            self.emitStoreOwned(g.val, .{ .ref = self.zeroInit(g.ty), .ty = g.ty, .payload_ty = g.payload_ty, .sname = g.sname });
            return null;
        }
        self.unsupported(idx, "transfer of an unknown variable");
        return null;
    }

    fn emitPrint(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        // Evaluar los argumentos ANTES de `print_begin`: una llamada dentro del
        // argumento puede imprimir por su cuenta y dejar el separador en 1, lo
        // que hacía que el print externo empezara con un espacio (`print(f())`
        // con `f` imprimiendo → " 2" en vez de "2").
        const vals = self.a.alloc(Val, args.len) catch @panic("OOM");
        for (args, 0..) |ai, i| {
            vals[i] = self.emitExpr(ai) orelse {
                if (self.error_count == 0) self.unsupported(idx, "print argument without a scalar value");
                return null;
            };
        }
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_begin), self.r_print_begin, null, 0, "");
        for (vals) |av| {
            switch (av.ty) {
                .i64_ => {
                    var iargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_i64), self.r_print_i64, &iargs, 1, "");
                },
                .f64_ => {
                    var fargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_f64), self.r_print_f64, &fargs, 1, "");
                },
                .bool_ => {
                    const ext = c.LLVMBuildZExt(self.builder, av.ref, self.t_i32, "");
                    var bargs = [_]c.LLVMValueRef{ext};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_bool), self.r_print_bool, &bargs, 1, "");
                },
                .str_ => {
                    var sargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_str), self.r_print_str, &sargs, 1, "");
                },
                .boxed_ => {
                    var xargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_boxed), self.r_print_boxed, &xargs, 1, "");
                },
                // M6.c: el par baja a caja (tag 3 → NULL → "nil") y el
                // runtime imprime "some(…)"/ "ok(…)" / "err(…)" como el VM.
                .pair_ => {
                    const bx = self.coerceToBox(av, idx) orelse return null;
                    var xargs = [_]c.LLVMValueRef{bx.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_boxed), self.r_print_boxed, &xargs, 1, "");
                },
                .fn_ => {
                    var xargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_fn), self.r_print_fn, &xargs, 1, "");
                },
                .arr_ => {
                    var xargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_array), self.r_print_array, &xargs, 1, "");
                },
                .struct_ => {
                    var xargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_struct), self.r_print_struct, &xargs, 1, "");
                },
                .enum_ => {
                    var xargs = [_]c.LLVMValueRef{av.ref};
                    _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_enum), self.r_print_enum, &xargs, 1, "");
                },
            }
        }
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_print_end), self.r_print_end, null, 0, "");
        return null; // print es void
    }

    /// `len(x) -> i64` (DEC-013, research/028 PR1): arrays y strings cargan la
    /// longitud del header (offset 0, igual que emitFor); cualquier otro
    /// receptor falla con la redacción del VM (`cannot take length of <tipo>`)
    /// para que stderr byte-a-byte coincida con las otras rutas.
    fn emitLen(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            // El typechecker registra len con exactamente un parámetro: esto
            // solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "len takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        const dummy = Val{ .ref = c.LLVMConstInt(self.t_i64, 0, 0), .ty = .i64_ }; // tras el guard: inalcanzable
        switch (v.ty) {
            .arr_, .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "cannot take length of nil");
                var lidxs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i64, 0, 0) };
                const lp = c.LLVMBuildGEP2(self.builder, self.t_i8, v.ref, &lidxs, 1, "");
                return .{ .ref = c.LLVMBuildLoad2(self.builder, self.t_i64, lp, ""), .ty = .i64_ };
            },
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of bool");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "cannot take length of nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "cannot take length of nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "cannot take length of nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "cannot take length of function");
                return dummy;
            },
            .boxed_ => {
                self.emitLenBoxFail(line, v.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return null;
                self.emitLenBoxFail(line, bx.ref);
                return dummy;
            },
        }
    }

    /// Fallo dinámico de `len` sobre caja/par: `astra_llvm_len_fail` nombra
    /// nil/ok/err/some como type_name del VM y aborta (marcado noreturn),
    /// igual que el brazo de fallo de emitBoundsCheck.
    fn emitLenBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "len_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "len_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_len_fail), self.r_len_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `to_string(x) -> string` (DEC-014, research/028 PR2): entero → decimal
    /// con la conversión de astra_llvm_print_i64 (`%lld`), así
    /// `print(to_string(n))` es byte-idéntico a `print(n)` en las cuatro
    /// rutas. Un receptor no entero cae al guard con la redacción exacta del
    /// VM (`to_string expects an int, got <tipo>`); un string/array/struct nil
    /// se nombra `nil` antes que su tipo, como type_name del VM.
    fn emitToString(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            // El typechecker registra to_string con exactamente un parámetro:
            // esto solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "to_string takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .str_ };
        switch (v.ty) {
            .i64_ => {
                var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v.ref };
                const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_to_string), self.r_to_string, &fargs, 2, "");
                self.emitTmpPush(rp);
                return .{ .ref = rp, .ty = .str_ };
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got bool");
                return dummy;
            },
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "to_string expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got string");
                return dummy;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "to_string expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got array");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "to_string expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "to_string expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "to_string expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "to_string expects an int, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitToStringBoxFail(line, v.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return null;
                self.emitToStringBoxFail(line, bx.ref);
                return dummy;
            },
        }
    }

    /// Fallo dinámico de `to_string` sobre caja/par: `astra_llvm_to_string_fail`
    /// nombra nil/ok/err/some como type_name del VM y aborta (marcado
    /// noreturn), igual que emitLenBoxFail — una caja nunca contiene un entero
    /// plano en este modelo.
    fn emitToStringBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "to_string_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "to_string_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_to_string_fail), self.r_to_string_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `read_file(path) -> string` (DEC-014, research/028 PR2): el helper abre
    /// y lee el fichero entero en un string fresco; cualquier fallo de
    /// apertura/lectura es el mismo error `cannot open file '<path>'` de las
    /// otras rutas. Un `let s: string` sin inicializador llega como puntero
    /// NULL y se rechaza en runtime (`expected string path, got nil`), como en
    /// el VM — el typechecker acepta la anotación string.
    fn emitReadFile(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            self.unsupported(idx, "read_file takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        const dummy = Val{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .str_ };
        switch (v.ty) {
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "expected string path, got nil");
                var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v.ref };
                const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_read_file), self.r_read_file, &fargs, 2, "");
                self.emitTmpPush(rp);
                return .{ .ref = rp, .ty = .str_ };
            },
            // Los casos siguientes son inalcanzables por el typechecker (el
            // parámetro está anotado string); se emiten como guard defensivo
            // con la redacción del VM para que ni una ruta se salte el chequeo.
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got bool");
                return dummy;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "expected string path, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got array");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "expected string path, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "expected string path, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "expected string path, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "expected string path, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitReadFileBoxFail(line, v.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return null;
                self.emitReadFileBoxFail(line, bx.ref);
                return dummy;
            },
        }
    }

    /// Fallo dinámico de `read_file` sobre caja/par (espejo de emitLenBoxFail):
    /// `astra_llvm_read_file_fail` nombra el valor como type_name del VM y
    /// aborta (noreturn).
    fn emitReadFileBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "read_file_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "read_file_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_read_file_fail), self.r_read_file_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `ord(s) -> i64` (DEC-018, research/028 M2a): el PRIMER byte del string
    /// como entero 0..255 — byte y no codepoint, porque `s[i]` ya devuelve un
    /// string de 1 byte (DEC-013) y el lexer del seed recorre bytes. Un
    /// receptor no string cae al guard con la redacción exacta del VM
    /// (`ord expects a string, got <tipo>`; `nil` antes que el tipo, como
    /// type_name); la vacuidad (`ord() of empty string`) vive dentro del
    /// helper, que es quien ve la longitud.
    fn emitOrd(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            // El typechecker registra ord con exactamente un parámetro: esto
            // solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "ord takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstInt(self.t_i64, 0, 0), .ty = .i64_ };
        switch (v.ty) {
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "ord expects a string, got nil");
                var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v.ref };
                const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_ord), self.r_ord, &fargs, 2, "");
                // i64 plano: sin refcount, sin temporal (igual que emitLen).
                return .{ .ref = rp, .ty = .i64_ };
            },
            // Los tipos siguientes son inalcanzables si el checker hizo su
            // trabajo — pero los parámetros son unknown, así que llegan de
            // verdad y el guard defensivo reproduce el texto del VM.
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got bool");
                return dummy;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "ord expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got array");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "ord expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "ord expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "ord expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "ord expects a string, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitOrdBoxFail(line, v.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return null;
                self.emitOrdBoxFail(line, bx.ref);
                return dummy;
            },
        }
    }

    /// Fallo dinámico de `ord` sobre caja/par (espejo de emitLenBoxFail):
    /// `astra_llvm_ord_fail` nombra nil/ok/err/some como type_name del VM y
    /// aborta (marcado noreturn).
    fn emitOrdBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "ord_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "ord_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_ord_fail), self.r_ord_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `substr(s, start, len) -> string` (DEC-018, research/028 M2a): `len`
    /// bytes desde `start`, o error de runtime — sin recorte silencioso, el
    /// mismo contrato que `s[i]`. El typechecker registra los tres parámetros
    /// como unknown (DEC-006: no hay coerción en la llamada), así que cada
    /// argumento trae su guard con la redacción del VM; los límites y el
    /// recorte viven dentro de `astra_llvm_substr`, que ve la longitud real.
    fn emitSubstr(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 3) {
            // El typechecker registra substr con exactamente tres parámetros:
            // esto solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "substr takes exactly three arguments");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v0 = self.emitExpr(args[0]) orelse return null;
        const v1 = self.emitExpr(args[1]) orelse return null;
        const v2 = self.emitExpr(args[2]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .str_ };

        // Parámetro 0: el receptor debe ser string.
        switch (v0.ty) {
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "substr expects a string, got nil");
            },
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got bool");
                return dummy;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "substr expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got array");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "substr expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "substr expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "substr expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects a string, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitSubstrBoxFail(line, v0.ref, self.r_substr_str_fail);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v0, idx) orelse return null;
                self.emitSubstrBoxFail(line, bx.ref, self.r_substr_str_fail);
                return dummy;
            },
        }

        // Parámetros 1 y 2: ambos enteros, mismo guard dos veces.
        if (!self.emitSubstrIntArg(v1, line, idx)) return dummy;
        if (!self.emitSubstrIntArg(v2, line, idx)) return dummy;

        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v0.ref, v1.ref, v2.ref };
        const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_substr), self.r_substr, &fargs, 4, "");
        self.emitTmpPush(rp);
        return .{ .ref = rp, .ty = .str_ };
    }

    /// Guard de `start`/`len` (DEC-018): el parámetro es unknown en el
    /// checker, así que un float/bool/string llega a runtime y el VM lo
    /// rechaza con `substr expects an int, got <tipo>` — este brazo reproduce
    /// esa redacción por tipo estático, palabra por palabra. Devuelve `true`
    /// cuando el argumento es aceptable; `false` tras haber emitido el fallo.
    fn emitSubstrIntArg(self: *Emitter, v: Val, line: u32, idx: u32) bool {
        switch (v.ty) {
            .i64_ => return true,
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got float");
                return false;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got bool");
                return false;
            },
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "substr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got string");
                return false;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "substr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got array");
                return false;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "substr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got struct");
                return false;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "substr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got enum");
                return false;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "substr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "substr expects an int, got function");
                return false;
            },
            .boxed_ => {
                self.emitSubstrBoxFail(line, v.ref, self.r_substr_int_fail);
                return false;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return false;
                self.emitSubstrBoxFail(line, bx.ref, self.r_substr_int_fail);
                return false;
            },
        }
    }

    /// Fallo dinámico de `substr` sobre caja/par (espejo de emitLenBoxFail):
    /// `astra_llvm_substr_str_fail` / `_int_fail` nombran nil/ok/err/some
    /// como type_name del VM y abortan (noreturn). `fail` elige la redacción
    /// según el parámetro que falla (receptor vs start/len).
    fn emitSubstrBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef, fail: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "substr_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "substr_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(fail), fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// Nombre estático de un tipo para el guard de elemento de `push`
    /// (espejo de type_name del VM). Los tipos dinámicos (caja/par) no
    /// aparecen: esos emparejamientos van al helper astra_llvm_push_elem_fail,
    /// que nombra some/ok/err leyendo el tag real.
    fn staticTyName(ty: Ty) []const u8 {
        return switch (ty) {
            .bool_ => "bool",
            .i64_ => "int",
            .f64_ => "float",
            .str_ => "string",
            .arr_ => "array",
            .struct_ => "struct",
            .enum_ => "enum",
            .fn_ => "function",
            .boxed_, .pair_ => "some", // inalcanzable: helper dinámico
        };
    }

    /// `push(arr, v) -> array` (DEC-019, research/028 M2b): un array NUEVO con
    /// `v` añadido — el llamante re-bindea (`a = push(a, x)`), así que el
    /// array viejo queda intacto para cada binding que aún lo retenga. El
    /// objeto array guarda los elementos en línea (M2.a), así que crecer
    /// in-place lo reubicaría y dejaría a cada alias apuntando al viejo: la
    /// copia es el único modelo correcto en las cuatro rutas. El receiver es
    /// unknown en el checker (patrón print/ord), así que cada tipo trae su
    /// guard con la redacción del VM; el elemento se guarda en un slot de 8
    /// bytes y el helper copia + retiene. El checker no puede comparar el
    /// elemento contra el tipo del array (rompería la adopción de literales,
    /// DEC-006), así que un desajuste es guard — estático cuando los dos
    /// ptypes son estáticos, dinámico cuando hay una caja de por medio.
    /// DEC-027 (fase E2): `x.copy()` — deep structural copy. Heap receivers
    /// go to the runtime's kind-driven walk (fresh objects at rc=1, interior
    /// nodes parent-owned — NO extra retains, unlike push which shares its
    /// elements with the old array). Pairs carry the payload inline: the copy
    /// is the same bits plus a retain of the payload pointer (rcRef),
    /// registered as a temp so the statement boundary balances it. Strings
    /// cross the runtime as kind STR (retain + same pointer, immutable).
    fn emitCopy(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        if (call.args.len != 0) {
            // El typechecker exige 0 argumentos explícitos (DEC-027).
            self.unsupported(idx, "copy takes no arguments");
            return null;
        }
        const fa = self.tree.node(call.callee).field_access;
        const line = self.tree.loc(idx).line;
        const rv = self.emitExpr(fa.object) orelse return null;
        switch (rv.ty) {
            .i64_, .bool_, .f64_ => {
                // Inalcanzable: el typechecker rechaza el receptor escalar.
                self.unsupported(idx, "copy of a scalar value");
                return null;
            },
            .pair_ => {
                // M13 (issue #71): `.copy()` de una pareja es DEEP (DEC-027
                // §2) como en el VM, la ruta C y el VM zig — no un share. El
                // par vive en SSA (M6.c): baja a caja y el runtime la copia
                // en profundidad (KIND_BOX con payload ptype 4–9 y tope de
                // ciclos ASTRA_LLVM_COPY_MAX_DEPTH; la caja NULL de `none`
                // copia como NULL — el nil del VM).
                const bv = self.coerceToBox(rv, idx) orelse return null;
                var fargs2 = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), bv.ref };
                const rp2 = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_copy), self.r_copy, &fargs2, 2, "");
                self.emitTmpPush(rp2);
                return .{ .ref = rp2, .ty = .boxed_, .payload_ty = rv.payload_ty, .payload_inner = rv.payload_inner, .sname = rv.sname };
            },
            else => {},
        }
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), rv.ref };
        const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_copy), self.r_copy, &fargs, 2, "");
        self.emitTmpPush(rp);
        return .{ .ref = rp, .ty = rv.ty, .payload_ty = rv.payload_ty, .payload_inner = rv.payload_inner, .sname = rv.sname };
    }

    fn emitPush(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 2) {
            // El typechecker registra push con exactamente dos parámetros:
            // esto solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "push takes exactly two arguments");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v0 = self.emitExpr(args[0]) orelse return null;
        const v1raw = self.emitExpr(args[1]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .arr_ };

        // Parámetro 0: el receptor debe ser array.
        switch (v0.ty) {
            .arr_ => {
                // Receptor nil (`let a: [i32]` sin inicializador): el VM dice
                // `push expects an array, got nil` — mismo guard que len/index.
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "push expects an array, got nil");
            },
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "push expects an array, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got string");
                return dummy;
            },
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got bool");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "push expects an array, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "push expects an array, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v0.ref, ""), line, "push expects an array, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "push expects an array, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitPushBoxFail(line, v0.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v0, idx) orelse return null;
                self.emitPushBoxFail(line, bx.ref);
                return dummy;
            },
        }

        // El tipo del elemento es el del array (payload_ty): el checker lo
        // garantiza en el literal y este guard lo garantiza en push.
        const pty = v0.payload_ty orelse {
            self.unsupported(idx, "push of array without element type");
            return null;
        };
        var v1 = v1raw;
        if (v1.ty == .pair_) v1 = self.coerceToBox(v1, idx) orelse return null; // slots de 8 bytes
        const ev_pty = boxPTy(v1.ty).?;

        // Slot de 8 bytes para el elemento (el helper lee `slot` bytes según
        // el ptype del array — 1 para bool).
        const slot_ty = c.LLVMArrayType(self.t_i8, 8);
        const slot = self.buildAlloca(slot_ty);
        var zidxs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, 0, 0), c.LLVMConstInt(self.t_i32, 0, 0) };
        const slot_ptr = c.LLVMBuildGEP2(self.builder, slot_ty, slot, &zidxs, 2, "");
        const tv = c.LLVMBuildBitCast(self.builder, slot_ptr, c.LLVMPointerType(self.llvmTy(v1.ty), 0), "");
        _ = c.LLVMBuildStore(self.builder, v1.ref, tv);

        // Desajuste de elemento: el VM compara el tipo dinámico del valor
        // contra el del primer elemento; aquí el ptype estático ya lo sabe.
        if (ev_pty != boxPTy(pty).?) {
            if (ev_pty == PTY_BOXED or boxPTy(pty).? == PTY_BOXED) {
                // Hay una caja de por medio: some/ok/err solo se nombra con
                // el tag real, así que el helper decide (espejo de emitLenBoxFail).
                self.emitPushElemFail(line, v0.ref, slot_ptr, ev_pty);
            } else {
                var msgbuf: [128]u8 = undefined;
                const msg = std.fmt.bufPrintZ(&msgbuf, "push element has type {s}, expected {s}", .{
                    staticTyName(v1.ty), staticTyName(pty),
                }) catch unreachable;
                self.emitFailMsg(line, msg);
            }
            return dummy;
        }

        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v0.ref, slot_ptr };
        const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_push), self.r_push, &fargs, 3, "");
        self.emitTmpPush(rp);
        return .{ .ref = rp, .ty = .arr_, .payload_ty = pty };
    }

    /// Fallo dinámico del receptor de `push` sobre caja/par (espejo de
    /// emitSubstrBoxFail): la caja es nil/ok/err/some, nunca un array plano.
    fn emitPushBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "push_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "push_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_push_fail), self.r_push_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// Fallo dinámico del elemento de `push` cuando hay una caja de por medio
    /// (espejo de emitLenBoxFail): `astra_llvm_push_elem_fail` nombra el lado
    /// caja con some/ok/err y el otro con su ptype, y aborta (noreturn).
    fn emitPushElemFail(self: *Emitter, line: u32, arr: c.LLVMValueRef, ev_slot: c.LLVMValueRef, ev_pty: u32) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "push_elem_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "push_elem_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{
            c.LLVMConstInt(self.t_i32, line, 0), arr, ev_slot, c.LLVMConstInt(self.t_i32, ev_pty, 0),
        };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_push_elem_fail), self.r_push_elem_fail, &fargs, 4, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `str_to_int(s) -> i64` (DEC-019, research/028 M2b): el decimal que
    /// `to_string` produce, con redondeo `str_to_int(to_string(n))`. El
    /// checker registra el parámetro como unknown (patrón ord, DEC-018), así
    /// que cada tipo trae su guard con la redacción del VM; los límites y la
    /// validez viven dentro de `astra_llvm_str_to_int`, que ve los bytes. El
    /// resultado es i64 plano: sin refcount, sin temporal (igual que emitOrd).
    fn emitStrToInt(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            // El typechecker registra str_to_int con exactamente un parámetro:
            // esto solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "str_to_int takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstInt(self.t_i64, 0, 0), .ty = .i64_ };
        switch (v.ty) {
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "str_to_int expects a string, got nil");
                var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v.ref };
                const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_to_int), self.r_str_to_int, &fargs, 2, "");
                return .{ .ref = rp, .ty = .i64_ };
            },
            // Los tipos siguientes son inalcanzables si el checker hizo su
            // trabajo — pero el parámetro es unknown, así que llegan de
            // verdad y el guard defensivo reproduce el texto del VM.
            .i64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got int");
                return dummy;
            },
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got float");
                return dummy;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got bool");
                return dummy;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "str_to_int expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got array");
                return dummy;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "str_to_int expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got struct");
                return dummy;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "str_to_int expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got enum");
                return dummy;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "str_to_int expects a string, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "str_to_int expects a string, got function");
                return dummy;
            },
            .boxed_ => {
                self.emitStrToIntBoxFail(line, v.ref);
                return dummy;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return null;
                self.emitStrToIntBoxFail(line, bx.ref);
                return dummy;
            },
        }
    }

    /// Fallo dinámico de `str_to_int` sobre caja/par (espejo de emitOrdBoxFail).
    fn emitStrToIntBoxFail(self: *Emitter, line: u32, box: c.LLVMValueRef) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "str_to_int_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "str_to_int_cont");
        const br = c.LLVMBuildCondBr(self.builder, c.LLVMConstInt(self.t_i1, 1, 0), fail_bb, cont_bb);
        self.coldBranch(br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), box };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_str_to_int_fail), self.r_str_to_int_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    /// `chr(i) -> string` (DEC-020, research/028 M3): el string de 1 byte cuyo
    /// primer byte es `i` (0..255) — la inversa de `ord` (DEC-018), byte y no
    /// codepoint, así `chr(ord(s))` round-tripea un `s` de 1 byte. Fuera de
    /// rango es error de runtime, nunca el byte bajo enmascarado. El parámetro
    /// es unknown en el checker (patrón ord), así que cada tipo trae su guard
    /// con la redacción del VM (`chr expects an int, got <tipo>`); el rango se
    /// ve dentro de `astra_llvm_chr`, que recibe el valor real.
    fn emitChr(self: *Emitter, idx: u32) ?Val {
        const call = self.tree.node(idx).call_expr;
        const args = self.tree.extraSlice(call.args);
        if (args.len != 1) {
            // El typechecker registra chr con exactamente un parámetro: esto
            // solo lo alcanza un programa que se saltó el chequeo.
            self.unsupported(idx, "chr takes exactly one argument");
            return null;
        }
        const line = self.tree.loc(idx).line;
        const v = self.emitExpr(args[0]) orelse return null;
        // Tras el guard: inalcanzable — el dummy solo puebla el bloque muerto.
        const dummy = Val{ .ref = c.LLVMConstPointerNull(self.t_ptr), .ty = .str_ };

        // Parámetro 0: debe ser entero, mismo patrón que substr's start/len.
        if (!self.emitChrIntArg(v, line, idx)) return dummy;

        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), v.ref };
        const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_chr), self.r_chr, &fargs, 2, "");
        self.emitTmpPush(rp);
        return .{ .ref = rp, .ty = .str_ };
    }

    /// Guard del parámetro de `chr` (DEC-020): el parámetro es unknown en el
    /// checker, así que un float/bool/string llega a runtime y el VM lo
    /// rechaza con `chr expects an int, got <tipo>` — este brazo reproduce
    /// esa redacción por tipo estático, palabra por palabra. Devuelve `true`
    /// cuando el argumento es aceptable; `false` tras haber emitido el fallo.
    fn emitChrIntArg(self: *Emitter, v: Val, line: u32, idx: u32) bool {
        switch (v.ty) {
            .i64_ => return true,
            .f64_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got float");
                return false;
            },
            .bool_ => {
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got bool");
                return false;
            },
            .str_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "chr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got string");
                return false;
            },
            .arr_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "chr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got array");
                return false;
            },
            .struct_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "chr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got struct");
                return false;
            },
            .enum_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "chr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got enum");
                return false;
            },
            .fn_ => {
                self.emitGuardTrue(c.LLVMBuildIsNull(self.builder, v.ref, ""), line, "chr expects an int, got nil");
                self.emitGuardTrue(c.LLVMConstInt(self.t_i1, 1, 0), line, "chr expects an int, got function");
                return false;
            },
            .boxed_ => {
                self.emitSubstrBoxFail(line, v.ref, self.r_chr_fail);
                return false;
            },
            .pair_ => {
                const bx = self.coerceToBox(v, idx) orelse return false;
                self.emitSubstrBoxFail(line, bx.ref, self.r_chr_fail);
                return false;
            },
        }
    }

    /// `read_line() -> string` (DEC-020, research/028 M3): una línea de stdin
    /// hasta (sin incluir) el `\n` final, o error de runtime `end of input` en
    /// EOF sin datos. Sin parámetros: el checker registra la firma, así que un
    /// argumento no llega aquí. El bloque sale por astra_llvm_alloc (rc/kind)
    /// y el emisor lo registra como temporal igual que a substr.
    fn emitReadLine(self: *Emitter, idx: u32) ?Val {
        const line = self.tree.loc(idx).line;
        var fargs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0) };
        const rp = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_read_line), self.r_read_line, &fargs, 1, "");
        self.emitTmpPush(rp);
        return .{ .ref = rp, .ty = .str_ };
    }

    // ── Guards de aritmética (idénticos al VM) ──────────────────────────────

    fn emitDivRem(self: *Emitter, a: c.LLVMValueRef, b: c.LLVMValueRef, line: u32, is_rem: bool, ty: Ty) c.LLVMValueRef {
        if (ty == .f64_) {
            // Float: divisor cero es error (no inf) con el mismo texto que el VM
            // (S14); sin guard de INT64_MIN (no aplica), `%` = fmod.
            const fzero = c.LLVMConstReal(self.t_f64, 0.0);
            const b_fzero = c.LLVMBuildFCmp(self.builder, c.LLVMRealOEQ, b, fzero, "");
            self.emitGuardTrue(b_fzero, line, if (is_rem) "modulo by zero" else "division by zero");
            if (is_rem) {
                const r = c.LLVMBuildFRem(self.builder, a, b, "");
                self.setFastMath(r);
                return r;
            }
            const d = c.LLVMBuildFDiv(self.builder, a, b, "");
            self.setFastMath(d);
            return d;
        }
        const zero = c.LLVMConstInt(self.t_i64, 0, 0);
        const b_zero = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, b, zero, "");
        self.emitGuardTrue(b_zero, line, if (is_rem) "modulo by zero" else "division by zero");
        // INT64_MIN / -1 desborda en ambos backends.
        const min = c.LLVMConstInt(self.t_i64, 1 << 63, 0);
        const neg1 = c.LLVMConstInt(self.t_i64, std.math.maxInt(u64), 0);
        const a_min = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, a, min, "");
        const b_neg1 = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, b, neg1, "");
        const ovf = c.LLVMBuildAnd(self.builder, a_min, b_neg1, "");
        self.emitGuardTrue(ovf, line, "integer overflow");
        if (is_rem) return c.LLVMBuildSRem(self.builder, a, b, "");
        return c.LLVMBuildSDiv(self.builder, a, b, "");
    }

    fn emitShift(self: *Emitter, a: c.LLVMValueRef, b: c.LLVMValueRef, line: u32, is_shl: bool) c.LLVMValueRef {
        const zero = c.LLVMConstInt(self.t_i64, 0, 0);
        const sixtyfour = c.LLVMConstInt(self.t_i64, 64, 0);
        const b_neg = c.LLVMBuildICmp(self.builder, c.LLVMIntSLT, b, zero, "");
        const b_big = c.LLVMBuildICmp(self.builder, c.LLVMIntSGE, b, sixtyfour, "");
        const bad = c.LLVMBuildOr(self.builder, b_neg, b_big, "");
        self.emitGuardTrue(bad, line, "shift amount out of range (must be 0..63)");
        if (is_shl) return c.LLVMBuildShl(self.builder, a, b, "");
        return c.LLVMBuildAShr(self.builder, a, b, "");
    }

    /// Si `cond` es true, salta a un bloque que llama a `astra_llvm_fail` y
    /// termina con `unreachable`; si no, continúa en el bloque siguiente.
    fn emitGuardTrue(self: *Emitter, cond: c.LLVMValueRef, line: u32, msg: [*:0]const u8) void {
        const fail_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "guard_fail");
        const cont_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "guard_cont");
        const guard_br = c.LLVMBuildCondBr(self.builder, cond, fail_bb, cont_bb);
        self.coldBranch(guard_br, true);
        c.LLVMPositionBuilderAtEnd(self.builder, fail_bb);
        const linev = c.LLVMConstInt(self.t_i32, line, 0);
        const msgp = c.LLVMBuildGlobalStringPtr(self.builder, msg, "");
        var fargs = [_]c.LLVMValueRef{ linev, msgp };
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_fail), self.r_fail, &fargs, 2, "");
        _ = c.LLVMBuildUnreachable(self.builder);
        c.LLVMPositionBuilderAtEnd(self.builder, cont_bb);
    }

    // ── Refcount y dueños (v1) ───────────────────────────────────────────────

    /// Los tipos con representación puntero participan en el refcount; los
    /// escalares se copian por valor. Un par (M6.c) participa vía `rcRef`:
    /// depende de su payload, no del par en sí.
    fn isPtrTy(ty: Ty) bool {
        return switch (ty) {
            .str_, .boxed_, .fn_, .arr_, .struct_, .enum_ => true,
            else => false,
        };
    }

    /// ¿El valor con dueño transporta una referencia con refcount? Para un
    /// par (c.2) lo decide su payload: con payload puntero (string) el par
    /// posee una referencia al payload — el par no es heap, la posesión vive
    /// en el puntero; con payload escalar no posee nada.
    fn ownsRc(ty: Ty, payload: ?Ty) bool {
        if (isPtrTy(ty)) return true;
        return ty == .pair_ and payload != null and isPtrTy(payload.?);
    }

    /// El puntero con refcount que el valor posee, o `null` si no posee
    /// nada. Para un par es su payload extraído con `fromBits`. Emite
    /// instrucciones (extractvalue/inttoptr): llamar sólo en posición de
    /// código, con el builder donde deba quedar la extracción.
    fn rcRef(self: *Emitter, ref: c.LLVMValueRef, ty: Ty, payload: ?Ty) ?c.LLVMValueRef {
        if (isPtrTy(ty)) return ref;
        if (ty != .pair_) return null;
        const pty = payload orelse return null;
        if (!isPtrTy(pty)) return null;
        return self.fromBits(c.LLVMBuildExtractValue(self.builder, ref, 1, ""), pty);
    }

    fn emitRetainRef(self: *Emitter, ref: c.LLVMValueRef) void {
        var args = [_]c.LLVMValueRef{ref};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_retain), self.r_retain, &args, 1, "");
    }

    fn emitReleaseRef(self: *Emitter, ref: c.LLVMValueRef) void {
        var args = [_]c.LLVMValueRef{ref};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_release), self.r_release, &args, 1, "");
    }

    fn emitTmpMark(self: *Emitter) c.LLVMValueRef {
        return c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_tmp_mark), self.r_tmp_mark, null, 0, "");
    }

    fn emitTmpPush(self: *Emitter, ref: c.LLVMValueRef) void {
        var args = [_]c.LLVMValueRef{ref};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_tmp_push), self.r_tmp_push, &args, 1, "");
    }

    fn emitTmpClear(self: *Emitter, mark: c.LLVMValueRef) void {
        var args = [_]c.LLVMValueRef{mark};
        _ = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_tmp_clear), self.r_tmp_clear, &args, 1, "");
    }

    /// Objeto heap con header de refcount, sin registrar como temporal.
    fn emitAllocRaw(self: *Emitter, line: u32, size: c.LLVMValueRef, kind: u32) c.LLVMValueRef {
        var args = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, line, 0), size, c.LLVMConstInt(self.t_i32, kind, 0) };
        return c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_alloc), self.r_alloc, &args, 3, "");
    }

    /// Objeto heap fresco, dueño del temporal que la sentencia libera. El env
    /// de un closure NO usa este helper: su dueño es el objeto closure.
    fn emitAlloc(self: *Emitter, line: u32, size: c.LLVMValueRef, kind: u32) c.LLVMValueRef {
        const p = self.emitAllocRaw(line, size, kind);
        self.emitTmpPush(p);
        return p;
    }

    /// Store con transferencia: libera el valor anterior del slot y retiene el
    /// nuevo. Las allocas/globales están zero-inicializadas, así que el primer
    /// store libera NULL; las construcciones heap también (calloc), lo que
    /// permite usar este helper para inicializar campos y elementos.
    fn emitStoreOwned(self: *Emitter, slot: c.LLVMValueRef, v: Val) void {
        // c.2: un par con payload puntero posee una referencia al payload —
        // viejo y nuevo pasan por rcRef (el puntero extraído, no el par).
        const own = self.rcRef(v.ref, v.ty, v.payload_ty);
        if (own) |o| {
            const old = c.LLVMBuildLoad2(self.builder, self.llvmTy(v.ty), slot, "");
            if (self.rcRef(old, v.ty, v.payload_ty)) |oo| self.emitReleaseRef(oo);
            _ = c.LLVMBuildStore(self.builder, v.ref, slot);
            self.emitRetainRef(o);
        } else {
            _ = c.LLVMBuildStore(self.builder, v.ref, slot);
        }
    }

    fn trackOwned(self: *Emitter, alloca: c.LLVMValueRef, ty: Ty, payload: ?Ty) void {
        self.frame_owned.append(self.a, .{ .alloca = alloca, .ty = ty, .payload = payload }) catch @panic("OOM");
    }

    /// Libera todos los locales con dueño del frame y vacía sus temporales.
    /// Se llama en cada return, al caer el cuerpo y en el camino de error de
    /// `?`; el valor de retorno se retiene antes (si posee refcount — para
    /// un par, su payload) para que sobreviva a la liberación del local que
    /// lo originó.
    fn emitFrameRelease(self: *Emitter) void {
        for (self.frame_owned.items) |slot| {
            if (!ownsRc(slot.ty, slot.payload)) continue;
            const cur = c.LLVMBuildLoad2(self.builder, self.llvmTy(slot.ty), slot.alloca, "");
            if (self.rcRef(cur, slot.ty, slot.payload)) |rr| self.emitReleaseRef(rr);
        }
        if (self.frame_mark) |mark| self.emitTmpClear(mark);
    }

    fn emitFrameCleanup(self: *Emitter, ret: ?Val) void {
        if (ret) |v| if (self.rcRef(v.ref, v.ty, v.payload_ty)) |rr| self.emitRetainRef(rr);
        self.emitFrameRelease();
        if (ret) |v| {
            _ = c.LLVMBuildRet(self.builder, v.ref);
        } else {
            _ = c.LLVMBuildRetVoid(self.builder);
        }
    }

    // ── Utilidades ──────────────────────────────────────────────────────────

    fn buildAlloca(self: *Emitter, ty: c.LLVMTypeRef) c.LLVMValueRef {
        const cur_bb = c.LLVMGetInsertBlock(self.builder);
        const entry = c.LLVMGetEntryBasicBlock(self.cur_fn);
        const first = c.LLVMGetFirstInstruction(entry);
        if (first != null) {
            c.LLVMPositionBuilderBefore(self.builder, first);
        } else {
            c.LLVMPositionBuilderAtEnd(self.builder, entry);
        }
        const a = c.LLVMBuildAlloca(self.builder, ty, "");
        // Cero inicial: emitStoreOwned libera el valor previo del slot, y en
        // el primer store ese valor debe ser NULL, no basura del stack.
        _ = c.LLVMBuildStore(self.builder, c.LLVMConstNull(ty), a);
        c.LLVMPositionBuilderAtEnd(self.builder, cur_bb);
        return a;
    }

    fn truthyI1(self: *Emitter, v: Val) c.LLVMValueRef {
        // Las condiciones son bool por el typechecker; el caso f64 es defensivo
        // y replica `!= 0.0` de C (true también para NaN → UNE).
        if (v.ty == .f64_) {
            const fzero = c.LLVMConstReal(self.t_f64, 0.0);
            return c.LLVMBuildFCmp(self.builder, c.LLVMRealUNE, v.ref, fzero, "");
        }
        if (v.ty == .str_) {
            // VM: `str != NULL && len > 0`; en este modelo los strings nunca
            // son NULL, así que basta len > 0.
            const len = c.LLVMBuildLoad2(self.builder, self.t_i64, v.ref, "");
            return c.LLVMBuildICmp(self.builder, c.LLVMIntNE, len, c.LLVMConstInt(self.t_i64, 0, 0), "");
        }
        if (v.ty == .boxed_) {
            // `if some(x)` es legal (el typechecker admite opcional en `if`):
            // some/ok/err (no NULL) → true, none (NULL) → false.
            return c.LLVMBuildICmp(self.builder, c.LLVMIntNE, v.ref, c.LLVMConstPointerNull(self.t_ptr), "");
        }
        if (v.ty == .pair_) {
            // M6.c: verdad el par con tag distinto de none (3).
            const tag8 = c.LLVMBuildExtractValue(self.builder, v.ref, 0, "");
            return c.LLVMBuildICmp(self.builder, c.LLVMIntNE, tag8, c.LLVMConstInt(self.t_i8, TAG_NONE, 0), "");
        }
        const zero = switch (v.ty) {
            .i64_ => c.LLVMConstInt(self.t_i64, 0, 0),
            .bool_ => c.LLVMConstInt(self.t_i8, 0, 0),
            // VM truthy de VAL_ARRAY: len > 0 (vm.c value_truthy); los demás
            // heap types son un puntero y el typechecker no deja testearlos.
            .arr_ => {
                var idxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 0, 0)};
                const pp = c.LLVMBuildGEP2(self.builder, self.t_i8, v.ref, &idxs, 1, "");
                const len = c.LLVMBuildLoad2(self.builder, self.t_i64, pp, "");
                return c.LLVMBuildICmp(self.builder, c.LLVMIntSGT, len, c.LLVMConstInt(self.t_i64, 0, 0), "");
            },
            // VAL_STRUCT es truthy iff el objeto existe — y todo objeto que
            // el emisor construye existe (vm.c value_truthy: struct_val != NULL).
            // VAL_ENUM/VAL_ENUM_DATA son truthy incondicionalmente.
            .struct_, .enum_ => return c.LLVMConstInt(self.t_i1, 1, 0),
            .f64_, .str_, .boxed_, .fn_, .pair_ => unreachable,
        };
        return c.LLVMBuildICmp(self.builder, c.LLVMIntNE, v.ref, zero, "");
    }

    fn isTerminated(self: *Emitter) bool {
        const bb = c.LLVMGetInsertBlock(self.builder);
        const last = c.LLVMGetLastInstruction(bb);
        if (last == null) return false;
        return c.LLVMIsATerminatorInst(last) != null;
    }

    fn ensureOpenBlock(self: *Emitter) void {
        if (self.isTerminated()) {
            const dead = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "dead");
            c.LLVMPositionBuilderAtEnd(self.builder, dead);
        }
    }

    fn pushScope(self: *Emitter) void {
        self.scopes.append(self.a, std.StringHashMap(Local).init(self.a)) catch @panic("OOM");
    }

    fn popScope(self: *Emitter) void {
        const idx = self.scopes.items.len - 1;
        self.scopes.items[idx].deinit();
        self.scopes.items.len = idx;
    }

    fn lookupLocal(self: *Emitter, name: []const u8) ?Local {
        var i = self.scopes.items.len;
        while (i > 0) {
            i -= 1;
            if (self.scopes.items[i].get(name)) |l| return l;
        }
        return null;
    }

    fn addLocal(self: *Emitter, name: []const u8, alloca: c.LLVMValueRef, ty: Ty, payload_ty: ?Ty, payload_inner: ?Ty, sname: ?[]const u8, err_payload_ty: ?Ty, err_payload_inner: ?Ty, err_sname: ?[]const u8) void {
        self.scopes.items[self.scopes.items.len - 1].put(name, .{ .alloca = alloca, .ty = ty, .payload_ty = payload_ty, .payload_inner = payload_inner, .sname = sname, .err_payload_ty = err_payload_ty, .err_payload_inner = err_payload_inner, .err_sname = err_sname }) catch @panic("OOM");
    }

    fn varDeclOf(self: *Emitter, idx: u32) ast.VarDecl {
        return switch (self.tree.node(idx)) {
            .var_decl => |v| v,
            .const_decl => |v| v,
            else => unreachable,
        };
    }

    fn llvmTy(self: *Emitter, ty: Ty) c.LLVMTypeRef {
        return switch (ty) {
            .i64_ => self.t_i64,
            .bool_ => self.t_i8,
            .f64_ => self.t_f64,
            .pair_ => self.t_optpair,
            .str_, .boxed_, .fn_, .arr_, .struct_, .enum_ => self.t_ptr,
        };
    }

    /// Inicializador cero de un global, con la forma correcta para cada tipo:
    /// `LLVMConstInt` sobre un tipo no entero (f64/ptr) es inválido y rompía
    /// `let g = 1.5` o `let g = "x"` a nivel de módulo.
    fn zeroInit(self: *Emitter, ty: Ty) c.LLVMValueRef {
        return switch (ty) {
            .i64_ => c.LLVMConstInt(self.t_i64, 0, 0),
            .bool_ => c.LLVMConstInt(self.t_i8, 0, 0),
            .f64_ => c.LLVMConstReal(self.t_f64, 0.0),
            // El par sin valor es `none` (el nil del VM), no tag-ok: un
            // `let x: i32?` sin inicializador y un global opcional arrancan
            // ausentes, como en `zeroInit` de la caja NULL.
            .pair_ => blk: {
                var elts = [_]c.LLVMValueRef{
                    c.LLVMConstInt(self.t_i8, TAG_NONE, 0),
                    c.LLVMConstInt(self.t_i64, 0, 0),
                };
                break :blk c.LLVMConstNamedStruct(self.t_optpair, &elts, 2);
            },
            .str_, .boxed_, .fn_, .arr_, .struct_, .enum_ => c.LLVMConstPointerNull(self.t_ptr),
        };
    }

    /// Código ptype de un payload, para guardarlo en la caja (contrato con el
    /// runtime). `null` si el tipo no puede vivir dentro de una caja: el
    /// runtime no tiene representación para funciones.
    fn boxPTy(ty: Ty) ?u32 {
        return switch (ty) {
            .bool_ => PTY_BOOL,
            .i64_ => PTY_I64,
            .f64_ => PTY_F64,
            .str_ => PTY_STR,
            // Defensivo: un par nunca se guarda en un slot de contenedor —
            // las fronteras lo bajan a caja antes (`coerceToBox`); si algo lo
            // alcanza igual, su forma heap es la caja anidada PTY_BOXED.
            .boxed_, .pair_ => PTY_BOXED,
            .arr_ => PTY_ARRAY,
            .struct_ => PTY_STRUCT,
            .enum_ => PTY_ENUM,
            .fn_ => PTY_FN,
        };
    }

    /// Payload → bits i64 para `wrap` (los scalares caben todos en 8 bytes).
    fn toBits(self: *Emitter, ref: c.LLVMValueRef, ty: Ty) c.LLVMValueRef {
        return switch (ty) {
            .i64_ => ref,
            .bool_ => c.LLVMBuildZExt(self.builder, ref, self.t_i64, ""),
            .f64_ => c.LLVMBuildBitCast(self.builder, ref, self.t_i64, ""),
            .str_, .boxed_, .fn_, .arr_, .struct_, .enum_ => c.LLVMBuildPtrToInt(self.builder, ref, self.t_i64, ""),
            // M6.c: un par no se serializa — las fronteras lo bajan a caja
            // (`coerceToBox`) antes de tocar bits u slots de 8 bytes.
            .pair_ => unreachable,
        };
    }

    /// Bits i64 del payload → valor con su tipo estático (inverse de toBits).
    fn fromBits(self: *Emitter, bits: c.LLVMValueRef, ty: Ty) c.LLVMValueRef {
        return switch (ty) {
            .i64_ => bits,
            .bool_ => c.LLVMBuildTrunc(self.builder, bits, self.t_i8, ""),
            .f64_ => c.LLVMBuildBitCast(self.builder, bits, self.t_f64, ""),
            .str_, .boxed_, .fn_, .arr_, .struct_, .enum_ => c.LLVMBuildIntToPtr(self.builder, bits, self.t_ptr, ""),
            .pair_ => unreachable,
        };
    }

    /// Tamaño (en bytes) que ocupa un elemento de ese tipo dentro del objeto
    /// array: los escalares de 8 bytes y el bool 1 (su slot en el header es
    /// i32 ptype/align 8, así que los offsets 8-byte quedan alineados).
    fn elemSlotSize(ty: Ty) i64 {
        return switch (ty) {
            .bool_ => 1,
            // Inalcanzable con las fronteras de M6.c (los pares se bajan a
            // caja antes de entrar a un contenedor); 8 es el slot defensivo.
            else => 8,
        };
    }

    /// Carga el tag (i32 en el offset 0 de la caja).
    fn loadBoxTag(self: *Emitter, box: c.LLVMValueRef) c.LLVMValueRef {
        return c.LLVMBuildLoad2(self.builder, self.t_i32, box, "");
    }

    /// Carga el payload (i64 en el offset 8) y lo devuelve con su tipo.
    fn loadBoxPayload(self: *Emitter, box: c.LLVMValueRef, pty: Ty) c.LLVMValueRef {
        var idxs = [_]c.LLVMValueRef{c.LLVMConstInt(self.t_i64, 8, 0)};
        const pp = c.LLVMBuildGEP2(self.builder, self.t_i8, box, &idxs, 1, "");
        const bits = c.LLVMBuildLoad2(self.builder, self.t_i64, pp, "");
        return self.fromBits(bits, pty);
    }

    /// `some(x)`/`ok(x)`/`err(x)`: con payload de par (escalares y string,
    /// c.2), par `{ i8 tag; i64 payload }` en SSA (M6.c — sin heap); con el
    /// resto de payloads puntero, caja como siempre. Un payload que ya es
    /// par se baja a caja primero (anidamiento: el runtime sólo conoce
    /// cajas).
    fn emitWrap(self: *Emitter, idx: u32, tag: u32, inner: Val) ?Val {
        var iv = inner;
        if (iv.ty == .pair_) iv = self.coerceToBox(iv, idx) orelse return null;
        const pty = boxPTy(iv.ty) orelse return self.unsupportedBox(idx);
        if (isPairPayload(iv.ty)) {
            const bits = self.toBits(iv.ref, iv.ty);
            return self.buildPair(tag, bits, iv.ty, iv.sname);
        }
        const bits = self.toBits(iv.ref, iv.ty);
        const line = self.tree.loc(idx).line;
        var args = [_]c.LLVMValueRef{
            c.LLVMConstInt(self.t_i32, line, 0),
            c.LLVMConstInt(self.t_i32, tag, 0),
            c.LLVMConstInt(self.t_i32, pty, 0),
            bits,
        };
        const r = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_wrap), self.r_wrap, &args, 4, "");
        self.emitTmpPush(r);
        return .{ .ref = r, .ty = .boxed_, .payload_ty = iv.ty, .payload_inner = iv.payload_ty, .sname = iv.sname };
    }

    /// Construye el par `T?`/`Result<T, E>` sin heap: `{ tag, bits }`.
    fn buildPair(self: *Emitter, tag: u32, bits: c.LLVMValueRef, payload: Ty, sname: ?[]const u8) Val {
        const p0 = c.LLVMBuildInsertValue(self.builder, c.LLVMGetUndef(self.t_optpair), c.LLVMConstInt(self.t_i8, tag, 0), 0, "");
        const p = c.LLVMBuildInsertValue(self.builder, p0, bits, 1, "");
        return .{ .ref = p, .ty = .pair_, .payload_ty = payload, .sname = sname };
    }

    /// Par → caja heap en una frontera (contenedor, captura, ABI dinámica,
    /// print, igualdad/orden mixtos). `none` (tag 3) se convierte en la caja
    /// NULL — el VAL_NIL del VM — porque el runtime imprimiría "some(...)"
    /// sobre una caja con tag 3.
    fn coerceToBox(self: *Emitter, v: Val, idx: u32) ?Val {
        if (v.ty != .pair_) return v;
        // Defensa: todo productor de un par fija su payload; si alguno se
        // olvida, un diagnóstico limpio siempre es mejor que un unwrap nulo.
        const pty0 = v.payload_ty orelse {
            self.unsupported(idx, "optional without a known payload cannot flow unboxed");
            return null;
        };
        const pty = boxPTy(pty0) orelse return self.unsupportedBox(idx);
        const line = self.tree.loc(idx).line;
        const tag8 = c.LLVMBuildExtractValue(self.builder, v.ref, 0, "");
        const bits = c.LLVMBuildExtractValue(self.builder, v.ref, 1, "");
        const tag32 = c.LLVMBuildZExt(self.builder, tag8, self.t_i32, "");
        const isnone = c.LLVMBuildICmp(self.builder, c.LLVMIntEQ, tag8, c.LLVMConstInt(self.t_i8, TAG_NONE, 0), "");
        const none_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pair_none");
        const wrap_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pair_wrap");
        const join_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "pair_join");
        _ = c.LLVMBuildCondBr(self.builder, isnone, none_bb, wrap_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, none_bb);
        _ = c.LLVMBuildBr(self.builder, join_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, wrap_bb);
        var args = [_]c.LLVMValueRef{
            c.LLVMConstInt(self.t_i32, line, 0),
            tag32,
            c.LLVMConstInt(self.t_i32, pty, 0),
            bits,
        };
        const r = c.LLVMBuildCall2(self.builder, c.LLVMGlobalGetValueType(self.r_wrap), self.r_wrap, &args, 4, "");
        self.emitTmpPush(r);
        _ = c.LLVMBuildBr(self.builder, join_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, join_bb);
        const phi = c.LLVMBuildPhi(self.builder, self.t_ptr, "");
        var vals = [_]c.LLVMValueRef{ c.LLVMConstPointerNull(self.t_ptr), r };
        var bbs = [_]c.LLVMBasicBlockRef{ none_bb, wrap_bb };
        c.LLVMAddIncoming(phi, &vals, &bbs, 2);
        return .{ .ref = phi, .ty = .boxed_, .payload_ty = v.payload_ty, .payload_inner = v.payload_inner, .sname = v.sname };
    }

    /// Caja → par en la entrada de una firma con par: la caja NULL (none) es
    /// `{3, 0}` sin tocar memoria; una caja viva carga tag y payload. El
    /// payload (escalar o string, c.2) es estático, así que el load usa el
    /// `T` conocido.
    fn coerceToPair(self: *Emitter, v: Val, idx: u32) ?Val {
        if (v.ty != .boxed_) return v;
        const pty = v.payload_ty orelse {
            self.unsupported(idx, "optional without a known payload cannot flow unboxed");
            return null;
        };
        if (!isPairPayload(pty)) {
            self.unsupported(idx, "optional with a pointer payload cannot flow unboxed");
            return null;
        }
        const isnull = c.LLVMBuildIsNull(self.builder, v.ref, "");
        const none_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "box_none");
        const load_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "box_load");
        const join_bb = c.LLVMAppendBasicBlockInContext(self.ctx, self.cur_fn, "box_join");
        _ = c.LLVMBuildCondBr(self.builder, isnull, none_bb, load_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, none_bb);
        _ = c.LLVMBuildBr(self.builder, join_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, load_bb);
        const tag8 = c.LLVMBuildTrunc(self.builder, self.loadBoxTag(v.ref), self.t_i8, "");
        const bits = self.toBits(self.loadBoxPayload(v.ref, pty), pty);
        const p0 = c.LLVMBuildInsertValue(self.builder, c.LLVMGetUndef(self.t_optpair), tag8, 0, "");
        const with_tag = c.LLVMBuildInsertValue(self.builder, p0, bits, 1, "");
        _ = c.LLVMBuildBr(self.builder, join_bb);
        c.LLVMPositionBuilderAtEnd(self.builder, join_bb);
        const phi = c.LLVMBuildPhi(self.builder, self.t_optpair, "");
        var none_elts = [_]c.LLVMValueRef{
            c.LLVMConstInt(self.t_i8, TAG_NONE, 0),
            c.LLVMConstInt(self.t_i64, 0, 0),
        };
        var vals = [_]c.LLVMValueRef{
            c.LLVMConstNamedStruct(self.t_optpair, &none_elts, 2),
            with_tag,
        };
        var bbs = [_]c.LLVMBasicBlockRef{ none_bb, load_bb };
        c.LLVMAddIncoming(phi, &vals, &bbs, 2);
        return .{ .ref = phi, .ty = .pair_, .payload_ty = pty, .payload_inner = v.payload_inner, .sname = v.sname };
    }

    /// Lleva un valor a la forma que su destino espera (param/ret/slot de
    /// `T?` = par; slot de caja, contenedor o ABI dinámica = caja). Sólo
    /// convierte entre par y caja; el resto fluye tal cual — el typechecker
    /// garantiza la compatibilidad del resto. `want_payload` es el `T` que
    /// declara el destino: una caja sin payload estático (p. ej. `none`) lo
    /// toma prestado para poder desempaquetarla.
    fn coerceVal(self: *Emitter, v: Val, want: Ty, want_payload: ?Ty, idx: u32) ?Val {
        if (want == v.ty) return v;
        if (want == .pair_ and v.ty == .boxed_) {
            var b = v;
            if (b.payload_ty == null) b.payload_ty = want_payload;
            return self.coerceToPair(b, idx);
        }
        if (want == .boxed_ and v.ty == .pair_) return self.coerceToBox(v, idx);
        return v;
    }

    /// Coacción al retorno de la función actual (`return`, cola y `?`).
    fn coerceRet(self: *Emitter, v: Val, idx: u32) ?Val {
        const cr = self.cur_ret orelse return v;
        return self.coerceVal(v, cr.ty, cr.payload, idx);
    }

    /// Caja NULL constante (el `none` literal) — el único caso en que una
    /// caja sube a par sin payload estático: `{3, 0}` sin tocar memoria.
    fn isNullConst(ref: c.LLVMValueRef) bool {
        return c.LLVMIsConstant(ref) != 0 and c.LLVMIsNull(ref) != 0;
    }

    /// Une `other` (brazo/rama posterior) con la forma ya fijada de `fixed`
    /// en un phi de Option/Result. Convierte SÓLO `other` (domina su propio
    /// bloque): caja→par cuando su payload escalar es estático o es la caja
    /// NULL de `none`; par→caja cuando `fixed` es caja. Imposible → null.
    fn unifyWithFixed(self: *Emitter, fixed: Val, other: Val, idx: u32) ?Val {
        if (fixed.ty == other.ty) return other;
        if (fixed.ty == .boxed_ and other.ty == .pair_) return self.coerceToBox(other, idx);
        if (fixed.ty == .pair_ and other.ty == .boxed_) {
            var o = other;
            if (o.payload_ty == null) o.payload_ty = fixed.payload_ty;
            if (o.payload_inner == null) o.payload_inner = fixed.payload_inner;
            return self.coerceToPair(o, idx);
        }
        return other; // no es su problema (otro tipo): el caller rechaza
    }

    fn unsupportedBox(self: *Emitter, idx: u32) ?Val {
        self.unsupported(idx, "payload type not representable in an Option/Result box");
        return null;
    }

    fn resolveAliasNode(self: *Emitter, node: u32) u32 {
        var cur = node;
        var guard: u8 = 0;
        while (guard < 64) : (guard += 1) {
            switch (self.tree.node(cur)) {
                .type_ident => |t| {
                    const target = self.aliases.get(t.name) orelse break;
                    cur = target;
                },
                else => break,
            }
        }
        return cur;
    }

    fn scalarM0Ty(self: *Emitter, node: ?u32) ?Ty {
        const ni = node orelse return null;
        switch (self.tree.node(self.resolveAliasNode(ni))) {
            .type_ident => |t| {
                if (std.mem.eql(u8, t.name, "i32") or std.mem.eql(u8, t.name, "i64") or
                    std.mem.eql(u8, t.name, "u32") or std.mem.eql(u8, t.name, "u64")) return .i64_;
                if (std.mem.eql(u8, t.name, "bool")) return .bool_;
                if (std.mem.eql(u8, t.name, "f64")) return .f64_;
                if (std.mem.eql(u8, t.name, "string")) return .str_;
                return null;
            },
            else => return null,
        }
    }

    const Annot = struct { ty: Ty, payload: ?Ty = null, payload_inner: ?Ty = null, sname: ?[]const u8 = null, err_ty: ?Ty = null, err_payload_inner: ?Ty = null, err_sname: ?[]const u8 = null };

    /// Anotación de un opcional `T?` (M6.c): payload de par (escalares y
    /// string, c.2) → par en SSA (`pair_`, sin heap); el resto de payloads
    /// puntero → caja (`boxed_`). Es la única
    /// forma de anotar Option/Result: `fn increment(x: i32?) -> i32?`
    /// (try_operator). El `T` se resuelve completo (scalars, structs,
    /// arrays…) para conservar el `sname` cuando el payload es un struct.
    fn boxedM0Ty(self: *Emitter, node: ?u32) ?Annot {
        const ni = node orelse return null;
        const ri = self.resolveAliasNode(ni);
        switch (self.tree.node(ri)) {
            .type_optional => |inner| {
                if (self.scalarM0Ty(inner)) |t| {
                    return .{ .ty = if (isPairPayload(t)) .pair_ else .boxed_, .payload = t };
                }
                const ia = self.annotTy(inner) orelse return null;
                return .{ .ty = .boxed_, .payload = ia.ty, .payload_inner = ia.payload, .sname = ia.sname };
            },
            else => return null,
        }
    }

    /// En posiciones de contenedor (slots de 8 bytes: elementos de array,
    /// campos de struct/enum) y en la ABI dinámica de `fn(...)`, los
    /// opcionales viven como caja — un par sólo cabe en params/rets/lets de
    /// funciones nombradas.
    fn boxForm(at: Annot) Annot {
        return if (at.ty == .pair_) .{ .ty = .boxed_, .payload = at.payload, .payload_inner = at.payload_inner, .sname = at.sname } else at;
    }

    /// Anotación de parámetro/retorno/let: escalar, `T?`, `fn(T, ...) -> T`,
    /// `[T]` o el nombre de un struct declarado. En un `fn(...)` el payload es
    /// el tipo de retorno (lo que la llamada dinámica necesita); los
    /// parámetros del tipo sólo validan la forma y los reales salen del sitio
    /// de llamada.
    fn annotTy(self: *Emitter, node: ?u32) ?Annot {
        if (self.scalarM0Ty(node)) |t| return .{ .ty = t, .payload = null };
        const ni = node orelse return null;
        const ri = self.resolveAliasNode(ni);
        switch (self.tree.node(ri)) {
            .type_ident => |t| {
                // DEC-056: Result<T, E> travels as a boxed tagged value in
                // the LLVM ABI; the ok payload type is what `?`/match unwrap.
                if (std.mem.eql(u8, t.name, "Result")) {
                    const gargs = self.tree.extraSlice(t.generics);
                    if (gargs.len != 2) return null;
                    const ok_at = self.annotTy(gargs[0]) orelse return null;
                    const err_at = self.annotTy(gargs[1]) orelse return null;
                    return .{ .ty = .boxed_, .payload = ok_at.ty, .payload_inner = ok_at.payload, .sname = ok_at.sname, .err_ty = err_at.ty, .err_payload_inner = err_at.payload, .err_sname = err_at.sname };
                }
                // Nombre de un struct declarado → su layout (M2.b); de un
                // enum declarado → valor de enum (M2.c). Un `Box<i32>` ya
                // resuelto por el checker trae el nombre de instancia.
                if (t.inst_name.len > 0 and self.structs.contains(t.inst_name))
                    return .{ .ty = .struct_, .sname = t.inst_name };
                if (self.structs.contains(t.name))
                    return .{ .ty = .struct_, .sname = t.name };
                if (self.enums.contains(t.name))
                    return .{ .ty = .enum_ };
                return null;
            },
            // El retorno de un valor-función viaja por la ABI dinámica
            // (todo puntero): `T?` escalar viaja como caja, nunca como par.
            .type_fn => |tf| return .{
                .ty = .fn_,
                .payload = if (tf.ret) |r| boxForm(self.annotTy(r) orelse return null).ty else null,
            },
            // `[T]` — el tamaño del literal no cambia la representación
            // (objetos de longitud variable con el elem type fijo), sólo se
            // propaga el tipo de elemento para índices/bounds/print. Los
            // elementos viven en slots de 8 bytes: `T?` escalar se guarda
            // como caja.
            .type_array => |ta| return .{
                .ty = .arr_,
                .payload = boxForm(self.annotTy(ta.elem) orelse return null).ty,
            },
            else => {},
        }
        return self.boxedM0Ty(ri);
    }

    /// Tipo del payload de un `boxed_` inferido estructuralmente (los `T?`
    /// anotados pasan por annotTy; aquí sólo constructores y referencia a un
    /// valor ya tipado).
    /// Firma inferida de un `fn` sin `->`: el checker las tipa void, pero la VM
    /// es dinámica — tanto `return e` como la expresión de cola fluyen al
    /// caller (`print(g())` imprime lo que g devuelva; repro 2026-10-20:
    /// 5/7/1/2). Recorre los `return` (también anidados en if/while/for/match)
    /// y la cola, con un scope temporal de `let` para que expresiones como
    /// `a[3]` resuelvan el tipo de `a` (declareFn corre antes de emitir el
    /// cuerpo). Tipos en conflicto o no inferibles → void, como antes: el uso
    /// como valor se rechaza limpio y el caso queda skip.
    fn inferFnRet(self: *Emitter, fd: ast.FnDecl) ?InferredRet {
        var map: std.StringHashMapUnmanaged(InferBinding) = .empty;
        // Los parámetros también resuelven la cola (`fn p<T>(x: T) { x }` en
        // un wrapper: `x: i32`), y en declareFn todavía no hay locals.
        for (self.tree.extraSlice(fd.params)) |pi| {
            const p = self.tree.node(pi).param;
            const tn = p.type_node orelse continue;
            const at = self.annotTy(tn) orelse continue;
            map.put(self.a, p.name, .{ .ty = at.ty, .payload = at.payload, .sname = at.sname }) catch @panic("OOM");
        }
        self.collectInferLets(fd.body, &map);
        const saved = self.infer_tmp;
        self.infer_tmp = &map;
        defer self.infer_tmp = saved;

        var ri = RetScan{};
        self.scanReturns(fd.body, &ri);
        var tail: ?u32 = null;
        if (std.meta.activeTag(self.tree.node(fd.body)) == .block) tail = self.tree.node(fd.body).block.tail;
        const tail_ty: ?Ty = if (tail) |t| self.inferStaticTy(t) else null;

        // Un `return` pelado (void) mezclado con un valor es irreproducible
        // con una sola firma; los conflictos de tipo también.
        if (ri.bare and (ri.ty != null or tail_ty != null)) return null;
        if (ri.conflict) return null;
        if (ri.ty) |rt| {
            if (tail_ty) |tt| {
                if (tt != rt) return null;
            }
            const src = ri.node.?;
            return .{
                .ty = rt,
                .payload = if (rt == .boxed_) self.inferBoxPayload(src) else null,
                .payload_inner = if (rt == .boxed_) self.inferBoxPayloadInner(src) else null,
                .sname = if (rt == .struct_) self.inferStaticSName(src) else null,
            };
        }
        if (tail_ty) |tt| {
            const src = tail.?;
            return .{
                .ty = tt,
                .payload = if (tt == .boxed_) self.inferBoxPayload(src) else null,
                .payload_inner = if (tt == .boxed_) self.inferBoxPayloadInner(src) else null,
                .sname = if (tt == .struct_) self.inferStaticSName(src) else null,
            };
        }
        return null;
    }

    /// Bindings `let`/`for`/parámetros de patrón visibles en cualquier punto
    /// del cuerpo, solo para tipos. Última declaración gana (conservador).
    fn collectInferLets(self: *Emitter, idx: u32, map: *std.StringHashMapUnmanaged(InferBinding)) void {
        switch (self.tree.node(idx)) {
            .block => |b| {
                for (self.tree.extraSlice(b.stmts)) |st| self.collectInferLets(st, map);
            },
            .var_decl => |vd| {
                const b: InferBinding = if (self.annotTy(vd.type_node)) |at|
                    .{ .ty = at.ty, .payload = at.payload, .payload_inner = at.payload_inner, .sname = at.sname }
                else if (vd.value) |vi| blk: {
                    const t = self.inferStaticTy(vi) orelse return;
                    break :blk .{
                        .ty = t,
                        .payload = if (t == .boxed_ or t == .arr_) self.inferBoxPayload(vi) else null,
                        .payload_inner = if (t == .boxed_) self.inferBoxPayloadInner(vi) else null,
                        .sname = if (t == .struct_) self.inferStaticSName(vi) else null,
                    };
                } else return;
                map.put(self.a, vd.name, b) catch @panic("OOM");
            },
            .if_expr => |ie| {
                self.collectInferLets(ie.then_block, map);
                if (ie.else_block) |eb| self.collectInferLets(eb, map);
            },
            .while_expr => |we| self.collectInferLets(we.body, map),
            .for_expr => |fe| {
                // Variable del loop: i64 en rangos, tipo de elemento en arrays.
                var b = InferBinding{ .ty = .i64_ };
                if (self.inferStaticTy(fe.iter)) |it| {
                    if (it == .arr_) b = .{ .ty = self.inferBoxPayload(fe.iter) orelse .i64_ };
                }
                map.put(self.a, fe.var_name, b) catch @panic("OOM");
                self.collectInferLets(fe.body, map);
            },
            .match_expr => |mm| {
                for (self.tree.extraSlice(mm.arms)) |ai| {
                    const arm = self.tree.node(ai).match_arm;
                    self.collectInferLets(arm.body, map);
                }
            },
            else => {},
        }
    }

    /// Tipos de los `return` del cuerpo (incluidos los anidados). Los brazos
    /// de un match/if se recorren porque un `return` puede vivir dentro.
    fn scanReturns(self: *Emitter, idx: u32, ri: *RetScan) void {
        switch (self.tree.node(idx)) {
            .block => |b| {
                for (self.tree.extraSlice(b.stmts)) |st| self.scanReturns(st, ri);
            },
            .return_stmt => |rv| {
                const v = rv orelse {
                    ri.bare = true;
                    return;
                };
                const t = self.inferStaticTy(v) orelse {
                    ri.conflict = true;
                    return;
                };
                if (ri.ty) |prev| {
                    if (prev != t) ri.conflict = true;
                } else {
                    ri.ty = t;
                    ri.node = v;
                }
            },
            .if_expr => |ie| {
                self.scanReturns(ie.then_block, ri);
                if (ie.else_block) |eb| self.scanReturns(eb, ri);
            },
            .while_expr => |we| self.scanReturns(we.body, ri),
            .for_expr => |fe| self.scanReturns(fe.body, ri),
            .match_expr => |mm| {
                for (self.tree.extraSlice(mm.arms)) |ai| {
                    const arm = self.tree.node(ai).match_arm;
                    self.scanReturns(arm.body, ri);
                }
            },
            else => {},
        }
    }

    /// Consulta el scope temporal de inferencia (solo tipos; declareFn corre
    /// antes que los allocas reales).
    fn tmpBinding(self: *Emitter, name: []const u8) ?InferBinding {
        const m = self.infer_tmp orelse return null;
        return m.get(name);
    }

    fn inferBoxPayload(self: *Emitter, idx: u32) ?Ty {
        switch (self.tree.node(idx)) {
            .some_expr, .ok_expr, .err_expr => |inner| return self.inferStaticTy(inner),
            .lambda_expr => |lm| return self.lambdaRetTy(lm),
            .array_literal => |list| {
                const elems = self.tree.extraSlice(list);
                if (elems.len == 0) return null;
                return self.inferStaticTy(elems[0]);
            },
            .identifier => |name| {
                if (self.lookupLocal(name)) |l| return l.payload_ty;
                if (self.globals.get(name)) |g| return g.payload_ty;
                if (self.tmpBinding(name)) |b| return b.payload;
                return null;
            },
            .call_expr => |call| switch (self.tree.node(call.callee)) {
                .identifier => |nm| {
                    if (self.fns.get(nm)) |fi| return fi.ret_payload;
                },
                else => {},
            },
            else => {},
        }
        return null;
    }

    /// Inferencia de tipo M0 para inicializadores de globales (donde aún no hay
    /// valor emitido del cual leer el tipo). Suficiente para el subconjunto M0.
    /// Elemento del payload de un `boxed_` inferido (M13): la capa interior
    /// de `inferBoxPayload` — para `some([1, 2])` el payload es `.arr_` y su
    /// elemento es lo que `x[0]` sobre el binding de `match` necesita.
    fn inferBoxPayloadInner(self: *Emitter, idx: u32) ?Ty {
        switch (self.tree.node(idx)) {
            .some_expr, .ok_expr, .err_expr => |inner| return self.inferBoxPayload(inner),
            .identifier => |name| {
                if (self.globals.get(name)) |g| return g.payload_inner;
                if (self.tmpBinding(name)) |b| return b.payload_inner;
                return null;
            },
            .call_expr => |call| switch (self.tree.node(call.callee)) {
                .identifier => |nm| {
                    if (self.fns.get(nm)) |fi| return fi.ret_payload_inner;
                },
                else => {},
            },
            else => {},
        }
        return null;
    }

    fn inferStaticTy(self: *Emitter, idx: u32) ?Ty {
        switch (self.tree.node(idx)) {
            .int_literal => return .i64_,
            .float_literal => return .f64_,
            .string_literal => return .str_,
            .bool_literal => return .bool_,
            .none_expr, .nil_literal => return .boxed_,
            // `some(x)`/`ok(x)`/`err(x)` (M6.c): payload de par (escalares y
            // string, c.2) → par; si no (o si el payload no se infiere
            // estáticamente) → caja.
            .some_expr, .ok_expr, .err_expr => |inner| {
                if (self.inferStaticTy(inner)) |it| return if (isPairPayload(it)) .pair_ else .boxed_;
                return .boxed_;
            },
            .lambda_expr => return .fn_,
            .array_literal => return .arr_,
            .struct_literal => return .struct_,
            // `Enum.Variant` (acceso) o `Variant(args)` (constructor pelón):
            // el valor es de tipo enum (M2.c).
            .field_access => {
                if (self.resolveVariantPath(idx)) |_| return .enum_;
                return null;
            },
            .call_expr => |call| switch (self.tree.node(call.callee)) {
                .identifier => |nm0| {
                    // En el cuerpo de una instancia el callee genérico es el
                    // global de esa instancia (`c` → `c<i32>`).
                    const nm = self.instanceCallee(call.callee, nm0);
                    if (std.mem.eql(u8, nm, "print")) return null;
                    if (std.mem.eql(u8, nm, "transfer")) return null; // DEC-026: void, statement-only
                    // len(x) -> i64 (DEC-013): el inicializador global de un
                    // `let n = len(…)` necesita el tipo sin emitir el valor.
                    if (std.mem.eql(u8, nm, "len")) return .i64_;
                    // to_string/read_file -> string (DEC-014), idéntica razón.
                    if (std.mem.eql(u8, nm, "to_string")) return .str_;
                    if (std.mem.eql(u8, nm, "read_file")) return .str_;
                    // ord -> i64 y substr -> string (DEC-018), idéntica razón.
                    if (std.mem.eql(u8, nm, "ord")) return .i64_;
                    if (std.mem.eql(u8, nm, "substr")) return .str_;
                    // chr -> string y read_line -> string (DEC-020), idéntica razón.
                    if (std.mem.eql(u8, nm, "chr")) return .str_;
                    if (std.mem.eql(u8, nm, "read_line")) return .str_;
                    if (self.fns.get(nm)) |fi| return fi.ret_ty;
                    if (self.variant_map.contains(nm)) return .enum_;
                    return null;
                },
                // DEC-008: construcción calificada `Enum.Variant(args)` — el
                // valor es de tipo enum, igual que la forma pelón vía
                // variant_map (sin esto, `let x = Tag.Num(7)` a nivel de
                // módulo no infiere y toplevel_aggregates cae a skip).
                .field_access => |fc| {
                    // DEC-027: `x.copy()` tiene el tipo estático del receptor
                    // (el initializador global de `let g = a.copy()` lo necesita).
                    if (fc.field.len == 4 and std.mem.eql(u8, fc.field, "copy"))
                        return self.inferStaticTy(fc.object);
                    if (self.resolveVariantPath(call.callee)) |_| return .enum_;
                    return null;
                },
                else => return null,
            },
            .try_expr => |inner| return self.inferBoxPayload(inner),
            .match_expr => |mm| {
                // El valor del match: el tail del último brazo (el typechecker
                // iguala los tipos de todos los brazos).
                const arms = self.tree.extraSlice(mm.arms);
                if (arms.len == 0) return null;
                const last = self.tree.node(arms[arms.len - 1]).match_arm;
                return switch (self.tree.node(last.body)) {
                    .block => |blk| if (blk.tail) |t| self.inferStaticTy(t) else null,
                    else => self.inferStaticTy(last.body),
                };
            },
            .identifier => |name| {
                if (self.lookupLocal(name)) |l| return l.ty;
                if (self.globals.get(name)) |g| return g.ty;
                if (self.tmpBinding(name)) |b| return b.ty;
                return null;
            },
            // `xs[i]`: el tipo de elemento del array. El objeto tiene que ser
            // nominal (identificador) — un literal de array se infiere por su
            // primer elemento en los contextos donde el emitter lo necesita.
            // Un índice sobre string (DEC-013) produce string.
            .index_expr => |ix| switch (self.tree.node(ix.object)) {
                .identifier => |nm| {
                    if (self.lookupLocal(nm)) |l| return if (l.ty == .arr_) l.payload_ty else if (l.ty == .str_) .str_ else null;
                    if (self.globals.get(nm)) |g| return if (g.ty == .arr_) g.payload_ty else if (g.ty == .str_) .str_ else null;
                    if (self.tmpBinding(nm)) |b| return if (b.ty == .arr_) b.payload else if (b.ty == .str_) .str_ else null;
                    return null;
                },
                else => return null,
            },
            .unary_expr => |u| switch (u.op) {
                .bang => return .bool_,
                .tilde => return .i64_,
                .minus => {
                    // `-1.5` es f64 pero `-1` es i64: el operando decide.
                    if (self.inferStaticTy(u.operand)) |ot| {
                        if (ot == .f64_) return .f64_;
                    }
                    return .i64_;
                },
                else => return null,
            },
            .binary_expr => |b| switch (b.op) {
                .eq_eq, .neq, .lt, .gt, .le, .ge, .and_and, .or_or => return .bool_,
                else => {
                    // Aritmética: f64 si alguno de los operandos es float;
                    // `+` de strings es string (antes un global `let g = "a" +
                    // "b"` se infería i64 y print imprimía el puntero).
                    if (self.inferStaticTy(b.left)) |lt| {
                        if (lt == .f64_) return .f64_;
                        if (lt == .str_ and b.op == .plus) return .str_;
                    }
                    if (self.inferStaticTy(b.right)) |rt| {
                        if (rt == .f64_) return .f64_;
                        if (rt == .str_ and b.op == .plus) return .str_;
                    }
                    return .i64_;
                },
            },
            .if_expr => |ie| {
                const tb = self.tree.node(ie.then_block).block;
                if (tb.tail) |t| return self.inferStaticTy(t);
                return null;
            },
            else => return null,
        }
    }

    /// Nombre del struct que transporta un valor, cuando se conoce en tiempo
    /// de compilación: los literales (`P { … }`) y los identificadores (una
    /// local/global/parámetro ya tipada) lo llevan. Las cajas y los `?`
    /// conservan el del payload vía emitWrap/emitTry/bindArmBinding.
    fn inferStaticSName(self: *Emitter, idx: u32) ?[]const u8 {
        switch (self.tree.node(idx)) {
            .struct_literal => |sl| return if (sl.inst_name.len > 0) sl.inst_name else sl.name,
            .identifier => |nm| {
                if (self.lookupLocal(nm)) |l| return l.sname;
                if (self.globals.get(nm)) |g| return g.sname;
                if (self.tmpBinding(nm)) |b| return b.sname;
                return null;
            },
            else => return null,
        }
    }

    /// Registra las decls de nivel superior (M2.b/M2.c) en tres subpasadas:
    /// primero los NOMBRES de structs (un campo puede referenciar a un struct
    /// declarado más abajo), luego los enums completos (sus payloads de anotación
    /// ya resuelven structs y enums por nombre) y por último los offsets de
    /// los campos de struct y sus descriptores — globales constantes, así que
    /// print/eq leen el def del propio objeto igual que en el VM (s->def) y
    /// no necesita estado compilado.
    fn registerDecls(self: *Emitter, items: []const u32) void {
        // Type aliases are erased by the checker; keep the AST mapping so
        // annotTy/scalarM0Ty resolve alias names in annotations.
        for (items) |it| {
            if (std.meta.activeTag(self.tree.node(it)) == .type_alias) {
                const ta = self.tree.node(it).type_alias;
                self.aliases.put(ta.name, ta.target) catch @panic("OOM");
            }
        }
        // 0a: nombres — placeholder para que annotTy resuelva referencias
        // cruzadas entre structs (P { q: Q } con Q declarada después). La
        // declaración genérica fuente no tiene layout propio (sus campos son
        // parámetros): cada instancia materializada se registra por su nombre
        // manglado con sus tipos concretos.
        for (items) |it| {
            const sd = switch (self.tree.node(it)) {
                .struct_decl => |sd| sd,
                else => continue,
            };
            if (sd.generics.len > 0) continue;
            self.structs.put(sd.name, .{ .fields = &.{}, .def = null, .size = 8 }) catch @panic("OOM");
        }
        for (self.struct_instances) |inst| {
            self.structs.put(inst.name, .{ .fields = &.{}, .def = null, .size = 8 }) catch @panic("OOM");
        }
        // 0b: enums (variantes + payloads + descriptores + constantes kind-0).
        self.registerEnums(items);
        if (self.error_count > 0) return;
        // 0c1: structs de fuente — campos desde el AST.
        for (items) |sit| {
            const n = self.tree.node(sit);
            if (std.meta.activeTag(n) != .struct_decl) continue;
            const sd = n.struct_decl;
            if (sd.generics.len > 0) continue;
            const entry = self.structs.getPtr(sd.name) orelse continue;
            const field_items = self.tree.extraSlice(sd.fields);
            if (field_items.len > 64) { // el buffer de ptypes/nombres del descriptor
                self.unsupported(sit, "too many struct fields");
                return;
            }
            var fields = self.a.alloc(StructField, field_items.len) catch @panic("OOM");
            var ptypes = self.a.alloc(u32, field_items.len) catch @panic("OOM");
            var off: i64 = 8; // offset 0 = puntero al descriptor
            for (field_items, 0..) |fi, i| {
                const f = self.tree.node(fi).field_decl;
                const at = boxForm(self.annotTy(f.type_node) orelse {
                    self.unsupported(fi, "struct field without a supported type");
                    return;
                });
                fields[i] = .{ .name = f.name, .ty = at.ty, .payload = at.payload, .payload_inner = at.payload_inner, .sname = at.sname };
                ptypes[i] = boxPTy(at.ty) orelse PTY_BOOL; // inalcanzable: fn ya rechazó el checker
                off += 8; // slots de 8 bytes: el bool vive como i8 en el inicio del slot
            }
            entry.* = .{
                .fields = fields,
                .def = self.emitStructDefGlobal(sd.name, field_items.len, fields, ptypes),
                .size = off,
            };
        }
        // 0c2: instancias genéricas — campos concretos que resolvió el
        // checker (`Box<i32>` y `Box<string>` no comparten ptypes). El
        // descriptor lleva el nombre de FUENTE: el VM imprime `Box { ... }`.
        for (self.struct_instances) |inst| {
            const entry = self.structs.getPtr(inst.name) orelse continue;
            if (inst.fields.len > 64) {
                self.unsupported(inst.decl, "too many struct fields");
                return;
            }
            var fields = self.a.alloc(StructField, inst.fields.len) catch @panic("OOM");
            var ptypes = self.a.alloc(u32, inst.fields.len) catch @panic("OOM");
            var off: i64 = 8;
            for (inst.fields, 0..) |f, i| {
                const at = self.tyFromType(f.type_) orelse {
                    self.unsupported(inst.decl, "generic struct field without a supported type");
                    return;
                };
                fields[i] = .{ .name = f.name, .ty = at.ty, .payload = at.payload, .payload_inner = at.payload_inner, .sname = at.sname };
                ptypes[i] = boxPTy(at.ty) orelse PTY_BOOL;
                off += 8;
            }
            entry.* = .{
                .fields = fields,
                .def = self.emitStructDefGlobal(inst.source_name, inst.fields.len, fields, ptypes),
                .size = off,
            };
        }
    }

    /// Traduce un tipo del checker al modelo del backend (Phase 2.4 step 3b:
    /// los campos de una instancia genérica llegan como `*Type`, no como
    /// nodos de anotación). Null si el tipo no es representable.
    fn tyFromType(self: *Emitter, t: *const tc_types.Type) ?Annot {
        return switch (t.kind) {
            .int, .int64, .uint32, .uint64, .int8, .int16, .uint8, .uint16, .int_literal => .{ .ty = .i64_ },
            .bool_ => .{ .ty = .bool_ },
            .float => .{ .ty = .f64_ },
            .string => .{ .ty = .str_ },
            .optional => blk: {
                const inner = self.tyFromType(t.inner orelse return null) orelse return null;
                break :blk .{ .ty = .boxed_, .payload = inner.ty, .payload_inner = inner.payload };
            },
            .array => blk: {
                const el = self.tyFromType(t.elem orelse return null) orelse return null;
                break :blk .{ .ty = .arr_, .payload = el.ty };
            },
            .fn_type => .{
                .ty = .fn_,
                .payload = if (t.ret) |r| (self.tyFromType(r) orelse return null).ty else null,
            },
            .struct_ => .{ .ty = .struct_, .sname = t.name },
            .enum_ => .{ .ty = .enum_ },
            else => null,
        };
    }

    /// Global constante `AstraLLVMStructDef { name, nfields, ptypes, fields }`
    /// que el runtime lee para print/eq estructural. Los arrays de ptypes y
    /// de nombres son globales privados; los nombres de campo son strings
    /// con terminador (opaque pointers: el global ES su propio puntero).
    fn emitStructDefGlobal(
        self: *Emitter,
        name: []const u8,
        nfields: usize,
        fields: []const StructField,
        ptypes: []const u32,
    ) c.LLVMValueRef {
        // Array de ptypes [N x i32].
        const pty_ty = c.LLVMArrayType(self.t_i32, @intCast(nfields));
        const pty_arr = c.LLVMAddGlobal(self.mod, pty_ty, "");
        var pty_vals: [64]c.LLVMValueRef = undefined;
        for (ptypes, 0..) |p, i| pty_vals[i] = c.LLVMConstInt(self.t_i32, p, 0);
        c.LLVMSetInitializer(pty_arr, c.LLVMConstArray(self.t_i32, &pty_vals, @intCast(nfields)));
        c.LLVMSetLinkage(pty_arr, c.LLVMPrivateLinkage);
        // Array de punteros a nombres de campo [N x ptr].
        const fnm_ty = c.LLVMArrayType(self.t_ptr, @intCast(nfields));
        const fnm_arr = c.LLVMAddGlobal(self.mod, fnm_ty, "");
        var fnm_vals: [64]c.LLVMValueRef = undefined;
        for (fields, 0..) |f, i| {
            const sv = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i8, @intCast(f.name.len + 1)), "");
            c.LLVMSetInitializer(sv, c.LLVMConstStringInContext2(self.ctx, f.name.ptr, f.name.len, 0));
            c.LLVMSetLinkage(sv, c.LLVMPrivateLinkage);
            c.LLVMSetUnnamedAddress(sv, c.LLVMGlobalUnnamedAddr);
            fnm_vals[i] = sv;
        }
        c.LLVMSetInitializer(fnm_arr, c.LLVMConstArray(self.t_ptr, &fnm_vals, @intCast(nfields)));
        c.LLVMSetLinkage(fnm_arr, c.LLVMPrivateLinkage);
        // El nombre del struct.
        const nm = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i8, @intCast(name.len + 1)), "");
        c.LLVMSetInitializer(nm, c.LLVMConstStringInContext2(self.ctx, name.ptr, name.len, 0));
        c.LLVMSetLinkage(nm, c.LLVMPrivateLinkage);
        c.LLVMSetUnnamedAddress(nm, c.LLVMGlobalUnnamedAddr);
        // El descriptor: { ptr, i32, ptr, ptr } (el i32 nfields sigue con pad
        // hasta el ptr siguiente, igual que el layout del C del runtime).
        const def_ty = blk: {
            var def_fields = [_]c.LLVMTypeRef{ self.t_ptr, self.t_i32, self.t_ptr, self.t_ptr };
            break :blk c.LLVMStructTypeInContext(self.ctx, &def_fields, 4, 0);
        };
        const def = c.LLVMAddGlobal(self.mod, def_ty, "");
        var fvals = [_]c.LLVMValueRef{ nm, c.LLVMConstInt(self.t_i32, @intCast(nfields), 0), pty_arr, fnm_arr };
        c.LLVMSetInitializer(def, c.LLVMConstNamedStruct(def_ty, &fvals, 4));
        c.LLVMSetLinkage(def, c.LLVMPrivateLinkage);
        return def;
    }

    /// Enums de nivel superior (M2.c): por cada uno, el descriptor
    /// `AstraLLVMEnumDef` + una constante kind-0 por variante (el VAL_ENUM
    /// del VM para `Enum.Variant` como valor y para los patrones de match) +
    /// el índice que resuelve el constructor pelón `Circle(x)` (el seed
    /// busca la variante en CUALQUIER enum — find_enum_by_variant — y queda
    /// con la PRIMERA aparición).
    fn registerEnums(self: *Emitter, items: []const u32) void {
        // Nombres primero: los payloads anotados pueden referenciar a otros
        // enums o structs declarados más abajo.
        for (items) |it| {
            const ed = switch (self.tree.node(it)) {
                .enum_decl => |ed| ed,
                else => continue,
            };
            if (ed.generics.len > 0) continue; // inert (Phase 2.4 step 1)
            self.enums.put(ed.name, .{ .name = ed.name, .variants = &.{}, .def = null }) catch @panic("OOM");
        }
        for (items) |it| {
            const ed = switch (self.tree.node(it)) {
                .enum_decl => |ed| ed,
                else => continue,
            };
            if (ed.generics.len > 0) continue; // inert: sin instancias que emitir
            const variant_items = self.tree.extraSlice(ed.variants);
            if (variant_items.len == 0 or variant_items.len > 64) {
                self.unsupported(it, "enum without variants or too many variants");
                return;
            }
            var variants = self.a.alloc(EnumVariantLayout, variant_items.len) catch @panic("OOM");
            var vdef_vals = self.a.alloc(c.LLVMValueRef, variant_items.len) catch @panic("OOM");
            const vdef_ty = blk: {
                var vf = [_]c.LLVMTypeRef{ self.t_ptr, self.t_i32, self.t_ptr };
                break :blk c.LLVMStructTypeInContext(self.ctx, &vf, 3, 0);
            };
            for (variant_items, 0..) |vip, i| {
                const v = self.tree.node(vip).enum_variant;
                var fields: []StructField = &.{};
                if (v.payload) |pl| {
                    const payload_items = self.tree.extraSlice(self.tree.node(pl).payload);
                    if (payload_items.len > 64) {
                        self.unsupported(vip, "too many payload fields");
                        return;
                    }
                    fields = self.a.alloc(StructField, payload_items.len) catch @panic("OOM");
                    for (payload_items, 0..) |pi, j| {
                        const f = self.tree.node(pi).field_decl;
                        // Slots de 8 bytes: un opcional payload vive como caja.
                        const at = boxForm(self.annotTy(f.type_node) orelse {
                            self.unsupported(pi, "enum payload without a supported type");
                            return;
                        });
                        fields[j] = .{ .name = f.name, .ty = at.ty, .payload = at.payload, .sname = at.sname };
                    }
                }
                // ptypes del payload: [N x i32], NULL constante sin payload.
                var ptypes_ptr: c.LLVMValueRef = c.LLVMConstPointerNull(self.t_ptr);
                if (fields.len > 0) {
                    const pty_arr = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i32, @intCast(fields.len)), "");
                    const pv = self.a.alloc(c.LLVMValueRef, fields.len) catch @panic("OOM");
                    for (fields, 0..) |f, j| pv[j] = c.LLVMConstInt(self.t_i32, boxPTy(f.ty) orelse PTY_BOOL, 0);
                    c.LLVMSetInitializer(pty_arr, c.LLVMConstArray(self.t_i32, pv.ptr, @intCast(fields.len)));
                    c.LLVMSetLinkage(pty_arr, c.LLVMPrivateLinkage);
                    ptypes_ptr = pty_arr;
                }
                // Nombre de la variante.
                const vn = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i8, @intCast(v.name.len + 1)), "");
                c.LLVMSetInitializer(vn, c.LLVMConstStringInContext2(self.ctx, v.name.ptr, v.name.len, 0));
                c.LLVMSetLinkage(vn, c.LLVMPrivateLinkage);
                c.LLVMSetUnnamedAddress(vn, c.LLVMGlobalUnnamedAddr);
                var vv = [_]c.LLVMValueRef{ vn, c.LLVMConstInt(self.t_i32, @intCast(fields.len), 0), ptypes_ptr };
                vdef_vals[i] = c.LLVMConstNamedStruct(vdef_ty, &vv, 3);
                variants[i] = .{ .name = v.name, .fields = fields, .unit_const = undefined };
                const gop = self.variant_map.getOrPut(v.name) catch @panic("OOM");
                if (!gop.found_existing) gop.value_ptr.* = .{ .enum_name = ed.name, .index = i };
            }
            // El descriptor: { name, nvariants, variants[] }.
            const en = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(self.t_i8, @intCast(ed.name.len + 1)), "");
            c.LLVMSetInitializer(en, c.LLVMConstStringInContext2(self.ctx, ed.name.ptr, ed.name.len, 0));
            c.LLVMSetLinkage(en, c.LLVMPrivateLinkage);
            c.LLVMSetUnnamedAddress(en, c.LLVMGlobalUnnamedAddr);
            const varr = c.LLVMAddGlobal(self.mod, c.LLVMArrayType(vdef_ty, @intCast(variant_items.len)), "");
            c.LLVMSetInitializer(varr, c.LLVMConstArray(vdef_ty, vdef_vals.ptr, @intCast(variant_items.len)));
            c.LLVMSetLinkage(varr, c.LLVMPrivateLinkage);
            const def_ty = blk: {
                var df = [_]c.LLVMTypeRef{ self.t_ptr, self.t_i32, self.t_ptr };
                break :blk c.LLVMStructTypeInContext(self.ctx, &df, 3, 0);
            };
            const def = c.LLVMAddGlobal(self.mod, def_ty, "");
            var dv = [_]c.LLVMValueRef{ en, c.LLVMConstInt(self.t_i32, @intCast(variant_items.len), 0), varr };
            c.LLVMSetInitializer(def, c.LLVMConstNamedStruct(def_ty, &dv, 3));
            c.LLVMSetLinkage(def, c.LLVMPrivateLinkage);
            // Constantes kind-0: { def, índice, kind=0 } — lo que el runtime
            // lee (def@0, variant@8, kind@12). Para TODAS las variantes:
            // `Enum.Variant` es un valor del tipo enum incluso cuando la
            // variante lleva payload (el acceso pelón del VM). El objeto se
            // emite TAMBIÉN con sus slots de payload a cero del tamaño de la
            // variante: si un match con bindings cae sobre un valor kind-0
            // (el test sólo mira nombres), leer el payload da 0 en vez de
            // basura fuera del objeto.
            for (variants, 0..) |*vl, i| {
                const np: usize = vl.fields.len;
                // Bytes de padding tras `def` para que `variant` caiga a +8 del
                // value-struct (el layout que `enum_eq`/`enum_print` leen:
                // def@0, variant@8, kind@12, payload@16 respecto al puntero).
                // El host (ptr=8) no necesita padding; en wasm32 (ptr=4) hacen
                // falta 4 para que `variant` no caiga a +4 y rompa el match.
                const pad: usize = if (self.targetPointerBytes()) |pb| (8 -| pb) else 0;
                const value_ty = blk: {
                    var of: [6]c.LLVMTypeRef = undefined;
                    var n: usize = 0;
                    of[n] = self.t_ptr; n += 1; // def@0
                    if (pad > 0) { of[n] = c.LLVMArrayType(self.t_i8, @intCast(pad)); n += 1; }
                    of[n] = self.t_i32; n += 1; // variant@8
                    of[n] = self.t_i32; n += 1; // kind@12
                    if (np > 0) { of[n] = c.LLVMArrayType(self.t_i64, @intCast(np)); n += 1; } // payload@16
                    break :blk c.LLVMStructTypeInContext(self.ctx, &of, @intCast(n), 0);
                };
                // El objeto global lleva delante el header de refcount (i64,
                // inmortal) para que `astra_llvm_hdr(p) = p - 8` caiga al
                // header y `rc < 0` lo trate como no-op.
                var ot: [2]c.LLVMTypeRef = undefined;
                ot[0] = self.t_i64; ot[1] = value_ty;
                const obj_ty = c.LLVMStructTypeInContext(self.ctx, &ot, 2, 0);
                const cv = c.LLVMAddGlobal(self.mod, obj_ty, "");
                var vv: [5]c.LLVMValueRef = undefined;
                var vi: usize = 0;
                vv[vi] = def; vi += 1;
                if (pad > 0) { vv[vi] = c.LLVMConstNull(c.LLVMArrayType(self.t_i8, @intCast(pad))); vi += 1; }
                vv[vi] = c.LLVMConstInt(self.t_i32, @intCast(i), 0); vi += 1; // variant
                vv[vi] = c.LLVMConstInt(self.t_i32, 0, 0); vi += 1; // kind (0 = nombre)
                if (np > 0) { vv[vi] = c.LLVMConstNull(c.LLVMArrayType(self.t_i64, @intCast(np))); vi += 1; }
                var ov: [2]c.LLVMValueRef = undefined;
                ov[0] = c.LLVMConstInt(self.t_i64, @bitCast(HDR_IMMORTAL), 0);
                ov[1] = c.LLVMConstNamedStruct(value_ty, &vv, @intCast(vi));
                c.LLVMSetInitializer(cv, c.LLVMConstNamedStruct(obj_ty, &ov, 2));
                c.LLVMSetLinkage(cv, c.LLVMPrivateLinkage);
                // El valor apunta al sub-struct (campo 1), que empieza a offset
                // 8 = tras el header i64.
                var pidxs = [_]c.LLVMValueRef{ c.LLVMConstInt(self.t_i32, 0, 0), c.LLVMConstInt(self.t_i32, 1, 0) };
                vl.unit_const = c.LLVMConstGEP2(obj_ty, cv, &pidxs, 2);
            }
            self.enums.put(ed.name, .{ .name = ed.name, .variants = variants, .def = def }) catch @panic("OOM");
        }
    }

    fn setTarget(self: *Emitter) void {
        // M5: con `--target`, el módulo lleva ese triple y su datalayout (no
        // los del host) — el layout del objeto emitido se calcula con el
        // datalayout del módulo, así que uno del host produciría un objeto
        // cruzado malformado (tamaños/alignments de i64, GEPs). Sin `--target`,
        // el host como siempre (los gates de IR no cambian).
        //
        // El datalayout sale SIEMPRE de la TargetMachine del triple: con
        // `LLVMCreateTargetData("")` el string de layout era vacío y el
        // middle-end plegaba con los defaults (i64 @4) mientras el isel del
        // objeto usaba el layout real de x86_64 (i64 @8) — un extractvalue
        // plegado sobre un global de par leía 4 bytes desplazado y el release
        // de c.2 revienta (bug expuesto por el primer global `T?` en par).
        var td: c.LLVMTargetDataRef = undefined;
        if (self.target_triple) |t| {
            c.LLVMSetTarget(self.mod, t.ptr);
            // El datalayout del triple de destino sale de su TargetMachine.
            const tm = target_mod.create(self.diag, self.file, t) orelse return;
            defer c.LLVMDisposeTargetMachine(tm);
            td = c.LLVMCreateTargetDataLayout(tm);
        } else {
            const triple = c.LLVMGetDefaultTargetTriple();
            defer c.LLVMDisposeMessage(triple);
            c.LLVMSetTarget(self.mod, triple);
            const tm = target_mod.create(self.diag, self.file, null) orelse return;
            defer c.LLVMDisposeTargetMachine(tm);
            td = c.LLVMCreateTargetDataLayout(tm);
        }
        // El TargetData queda en el emisor (target_td) para calcular offsets
        // de struct según el datalayout del destino; se libera en `deinit`.
        self.target_td = td;
        const dl = c.LLVMCopyStringRepOfTargetData(td);
        defer c.LLVMDisposeMessage(dl);
        c.LLVMSetDataLayout(self.mod, dl);
    }

    /// Tamaño del puntero en bytes segun el datalayout del destino (8 en el
    /// host x86-64, 4 en wasm32). Null si aún no se fijó target (host default).
    fn targetPointerBytes(self: *const Emitter) ?usize {
        const td = self.target_td orelse return null;
        return @intCast(c.LLVMPointerSize(td));
    }

    fn unsupported(self: *Emitter, idx: u32, what: []const u8) void {
        self.error_count += 1;
        diagnostics.emit(self.diag, self.file, self.tree.loc(idx), "not supported by the LLVM backend: {s}", .{what});
    }
};

// ── Pruebas unitarias (solo bajo -Dllvm, vía tests.zig) ────────────────────

test "emite fib, verifica el módulo y rotula la firma" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn fib(n: i64) -> i64 {
        \\    if n < 2 { return n }
        \\    return fib(n - 1) + fib(n - 2)
        \\}
        \\fn main() {
        \\    print(fib(20))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "fib.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "fib.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "fib.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    // El módulo debe pasar el verificador de LLVM sin errores.
    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    // La firma de fib lleva su nombre mangulado y tipo i64.
    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "define i64 @astra_fn_fib") != null);
}

test "emite el guard de división entre cero con astra_llvm_fail" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn div(a: i64, b: i64) -> i64 {
        \\    return a / b
        \\}
        \\fn main() {
        \\    print(div(10, 2))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "div.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "div.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "div.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_fail") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "division by zero") != null);
}

test "emite match de Option: TAG_IS inline, bindings y backstop MATCH_NONE" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn half(x: i32?) -> i32? {
        \\    return match x {
        \\        some(v) if v > 0 => some(v / 2),
        \\        some(v) => some(v),
        \\        none => none,
        \\    }
        \\}
        \\fn main() {
        \\    print(half(some(8)))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "match.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "match.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "match.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // El backstop de los brazos refutables y la construcción de la caja.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "no match arm matched") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_wrap") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_print_boxed") != null);
}

test "emite ?: payload en ok/some y ret temprano del boxed en err/none" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn inc(x: i32?) -> i32? {
        \\    let v = x?
        \\    return some(v + 1)
        \\}
        \\fn main() {
        \\    print(inc(none))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "try.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "try.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "try.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir_s = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir_s);
    const ir_str = std.mem.span(ir_s);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "try_err") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "try_ok") != null);
}

test "emite closure: objeto {code, env} por valor y env que sobrevive al frame" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\let mut saved = |x: i32| -> i32 { x }
        \\fn store() {
        \\    let base = 7
        \\    saved = |x: i32| -> i32 { x + base }
        \\}
        \\fn main() {
        \\    store()
        \\    print(saved(3))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "closure.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "closure.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "closure.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // Dos lambdas (el literal inicial y el de store) con su convención
    // uniforme (env, params…) y la llamada dinámica a través del objeto.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_lambda_0") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_lambda_1") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "define i64 @astra_lambda_1(ptr") != null);
}

test "emite arrays: objeto {len, elem_pty, elems} con bounds check y print" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\let xs = [1, 2, 3]
        \\fn main() {
        \\    let mut ys = [10, 20]
        \\    ys[0] = 9
        \\    print(ys[1])
        \\    print(xs[0])
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "arr.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "arr.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "arr.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // Lectura y escritura con bounds check (arm idx_fail → index_fail), el
    // print dispatchando por elem_pty en runtime y el store del elemento.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "idx_fail") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_index_fail") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_print_array") != null);
}

test "emite structs: descriptor global, lectura/escritura de campo y print/eq en runtime" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\struct Punto {
        \\    x: i32
        \\    y: i32
        \\}
        \\fn main() {
        \\    let p = Punto { x: 3, y: 4 }
        \\    let mut q = p
        \\    q.y = 9
        \\    print(p)
        \\    print(p == q)
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "struct.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "struct.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "struct.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // El descriptor constante con el nombre del struct (print/eq estructural
    // leen el def del propio objeto), el dispatch de print y la igualdad
    // estructural pasada por el truncado a i1.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"Punto") != null); // c"Punto\00"
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_print_struct") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_struct_eq") != null);
}

test "emite enums: descriptor + constantes kind-0, constructor y match con payload" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\enum Color {
        \\    Rojo
        \\    Verde(i32)
        \\}
        \\fn main() {
        \\    let c = Color.Rojo
        \\    let v = Color.Verde(7)
        \\    match v {
        \\        Color.Verde(n) => print(n),
        \\        Color.Rojo => print("rojo"),
        \\    }
        \\    print(c == v)
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "enum.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "enum.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "enum.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // Descriptor del enum (print/eq por def del objeto) y dispatch por
    // kind — la igualdad consciente de los dos kinds del VM.
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "\"Color") != null); // c"Color\00"
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_print_enum") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "astra_llvm_enum_eq") != null);
}

test "emite for..in con break/continue: cond al frente e incremento en continue" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn main() {
        \\    let mut acc = 0
        \\    for i in 0..10 {
        \\        if i == 3 { continue }
        \\        if i > 7 { break }
        \\        acc = acc + i
        \\    }
        \\    let xs = [1, 2, 3]
        \\    for x in xs {
        \\        acc = acc + x
        \\    }
        \\    while acc < 0 { break }
        \\    print(acc)
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "loop.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "loop.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "loop.astra");
    defer em.deinit();
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);
    // Los bloques del for (cond al frente, incremento como objetivo de
    // continue, salida para break) y del while (cond como continue).
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "for_cond") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "for_next") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "for_exit") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "wh_cond") != null);
}

test "emite DWARF con enableDebugInfo: DICompileUnit, DISubprogram y DILocation por instrucción" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn add(a: i64, b: i64) -> i64 {
        \\    return a + b
        \\}
        \\fn main() {
        \\    print(add(2, 3))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "debug_test.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "debug_test.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "debug_test.astra");
    defer em.deinit();
    em.enableDebugInfo(0);
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);

    try std.testing.expect(std.mem.indexOf(u8, ir_str, "!llvm.dbg.cu") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "distinct !DICompileUnit") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "distinct !DISubprogram(name: \"add\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, ir_str, "!DILocation(line:") != null);
}

test "emite atributos de sanitize_address con enableSanitizer" {
    const parser = @import("../parser/parser.zig");
    const typechecker = @import("../typechecker/typechecker.zig");
    const src =
        \\fn add(a: i64, b: i64) -> i64 {
        \\    return a + b
        \\}
        \\fn main() {
        \\    print(add(2, 3))
        \\}
    ;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var tree = ast.Tree.init(a, src);
    defer tree.deinit();
    var p = parser.Parser.init(a, src, &tree);
    p.filename = "asan_test.astra";
    const root = p.parse() catch unreachable;
    var tc = try typechecker.TypeChecker.init(a, &tree, "asan_test.astra");
    tc.check(root);
    try std.testing.expectEqual(@as(u32, 0), tc.error_count);

    var em = Emitter.init(a, &tree, "asan_test.astra");
    defer em.deinit();
    em.enableSanitizer(.address);
    em.emit(root);
    try std.testing.expectEqual(@as(u32, 0), em.error_count);

    var err: [*c]u8 = null;
    try std.testing.expectEqual(@as(c_int, 0), c.LLVMVerifyModule(em.mod, c.LLVMReturnStatusAction, &err));
    if (err != null) c.LLVMDisposeMessage(err);

    const ir = c.LLVMPrintModuleToString(em.mod);
    defer c.LLVMDisposeMessage(ir);
    const ir_str = std.mem.span(ir);

    try std.testing.expect(std.mem.indexOf(u8, ir_str, "sanitize_address") != null);
}
