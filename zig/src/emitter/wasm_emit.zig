//! Direct AST -> WebAssembly 1.0 binary emitter (`wasm_emit.zig`) for KaOS Wick.
//!
//! Lowers type-checked Astra AST (`ast.Tree`) directly into a self-contained,
//! WASI preview1 command module: imports `wasi_snapshot_preview1.fd_write` and `proc_exit`,
//! exports `memory` and `_start` (= Astra `main`).
//!
//! Uniform 64-Bit Value Representation (`i64` Wasm stack / local slots):
//!   - `.int`     (`i32`, `i64`, `u32`, `u64`): signed 64-bit integer (`i64`), matching Astra's VM.
//!   - `.bool_`   (`bool`): `0` or `1` (`i64`).
//!   - `.str`     (`string`): fat slice `(ptr << 32) | len` (`i64`) in linear memory.
//!   - `.array`   (`[T]`): 32-bit heap pointer in `i64` (`0` = `nil`; `[ptr+0]=len:i64`, `[ptr+8+i*8]=elem[i]:i64`).
//!   - `.struct_` (`Struct`): 32-bit heap pointer in `i64` (`0` = `nil`; `[ptr+f*8]=field[f]:i64`).
//!
//! Safety Invariant (Differential Conformance):
//!   Every construct not yet lowered in this backend MUST return `EmitError` (`exit = 5`)
//!   at compile time and NEVER emit divergent code.

const std = @import("std");
const ast = @import("../ast/ast.zig");
const lexer = @import("../lexer/lexer.zig");

pub const EmitError = error{
    OutOfMemory,
    UnsupportedNode,
    UnsupportedType,
    UnknownIdentifier,
    UnknownFunction,
    TooManyLocals,
    TooManyFunctions,
    DataSegmentOverflow,
};

pub const Kind = enum(u8) {
    void_ = 0,
    int = 1,
    bool_ = 2,
    str = 3,
    array = 4,
    struct_ = 5,
};

pub const ValType = struct {
    kind: Kind = .void_,
    /// For `.struct_`: index into `WasmEmitter.structs`.
    /// For `.array`: `(elem_struct_id << 8) | @intFromEnum(elem_kind)`.
    sub: u16 = 0,

    pub const VOID = ValType{ .kind = .void_ };
    pub const INT = ValType{ .kind = .int };
    pub const BOOL = ValType{ .kind = .bool_ };
    pub const STR = ValType{ .kind = .str };

    pub fn makeStruct(id: u16) ValType {
        return .{ .kind = .struct_, .sub = id };
    }

    pub fn makeArray(elem: ValType) EmitError!ValType {
        if (elem.kind == .void_ or elem.kind == .array) return error.UnsupportedType;
        return .{
            .kind = .array,
            .sub = (@as(u16, elem.sub) << 8) | @intFromEnum(elem.kind),
        };
    }

    pub fn elemType(self: ValType) ValType {
        const ek: Kind = @enumFromInt(@as(u8, @truncate(self.sub)));
        return .{
            .kind = ek,
            .sub = if (ek == .struct_) (self.sub >> 8) else 0,
        };
    }

    pub fn eql(a: ValType, b: ValType) bool {
        return a.kind == b.kind and a.sub == b.sub;
    }
};

const StructField = struct {
    name: []const u8,
    ty: ValType,
};

const StructInfo = struct {
    name: []const u8,
    decl_node: u32,
    fields: [16]StructField = undefined,
    field_count: u32 = 0,

    fn findField(self: *const StructInfo, name: []const u8) ?u32 {
        for (0..self.field_count) |i| {
            if (std.mem.eql(u8, self.fields[i].name, name)) return @intCast(i);
        }
        return null;
    }
};

const NodeSlot = struct {
    node_idx: u32,
    slot: u32,
    ty: ValType,
};

const ScopeBinding = struct {
    name: []const u8,
    slot: u32,
    ty: ValType,
};

const FnSig = struct {
    name: []const u8,
    wasm_idx: u32,
    param_count: u32,
    param_types: [16]ValType = [_]ValType{ValType.INT} ** 16,
    ret_type: ValType,
    decl_node: u32,
};

const StringSlice = struct {
    offset: u32,
    len: u32,
};

pub const WasmEmitter = struct {
    a: std.mem.Allocator,
    tree: *const ast.Tree,
    structs: std.ArrayListUnmanaged(StructInfo) = .empty,
    /// `type Name = Type` aliases, resolved when checking annotations.
    aliases: std.StringHashMapUnmanaged(u32) = .empty,
    fns: std.ArrayListUnmanaged(FnSig) = .empty,

    /// Unique Wasm i64 local slot allocated per AST node (`param`, `var_decl`, `const_decl`, `for_expr`).
    node_slots: std.ArrayListUnmanaged(NodeSlot) = .empty,
    local_count: u32 = 0,
    param_count: u32 = 0,
    /// Base slot of 6 per-function scratch `i64` locals (`scratch_base .. scratch_base + 5`).
    scratch_base: u32 = 0,

    /// Active lexical scope bindings (`name -> (slot, ty)`), pushed/popped on block entry/exit.
    scope: [256]ScopeBinding = undefined,
    scope_len: usize = 0,

    data_buf: std.ArrayListUnmanaged(u8) = .empty,
    /// Base offset in linear memory for constant strings (0..64 reserved for print scratch).
    data_base: u32 = 64,
    /// Func index of the internal `__print(ptr, len) -> i32` wrapper over `fd_write` (last defined func).
    print_idx: u32 = 0,
    /// Source path as given on the CLI: runtime errors print `<file>:<line>: runtime error: <msg>` like the VM.
    file: []const u8 = "in.astra",
    /// Depth tracking for break/continue inside `while` / `for`.
    loop_break_depth: ?u32 = null,
    loop_cont_depth: ?u32 = null,
    label_depth: u32 = 0,

    pub fn init(a: std.mem.Allocator, tree: *const ast.Tree) WasmEmitter {
        return .{ .a = a, .tree = tree };
    }

    fn writeUleb(buf: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, val: u32) !void {
        var v = val;
        while (true) {
            var byte: u8 = @intCast(v & 0x7F);
            v >>= 7;
            if (v != 0) byte |= 0x80;
            try buf.append(a, byte);
            if (v == 0) break;
        }
    }

    fn writeSleb(buf: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, val: i64) !void {
        var v = val;
        var more = true;
        while (more) {
            var byte: u8 = @intCast(v & 0x7F);
            v >>= 7;
            const sign_bit = (byte & 0x40) != 0;
            if ((v == 0 and !sign_bit) or (v == -1 and sign_bit)) {
                more = false;
            } else {
                byte |= 0x80;
            }
            try buf.append(a, byte);
        }
    }

    fn writeSection(out: *std.ArrayListUnmanaged(u8), a: std.mem.Allocator, id: u8, payload: []const u8) !void {
        try out.append(a, id);
        try writeUleb(out, a, @intCast(payload.len));
        try out.appendSlice(a, payload);
    }

    fn internRawString(self: *WasmEmitter, s: []const u8) !StringSlice {
        if (std.mem.indexOf(u8, self.data_buf.items, s)) |i| return .{ .offset = self.data_base + @as(u32, @intCast(i)), .len = @intCast(s.len) };
        const off: u32 = self.data_base + @as(u32, @intCast(self.data_buf.items.len));
        if (off + s.len > 32768) return error.DataSegmentOverflow;
        try self.data_buf.appendSlice(self.a, s);
        return .{ .offset = off, .len = @intCast(s.len) };
    }

    fn emitPrintRawLiteral(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), s: []const u8) !void {
        const slice = try self.internRawString(s);
        try code.append(self.a, 0x41); // i32.const offset
        try writeSleb(code, self.a, @intCast(slice.offset));
        try code.append(self.a, 0x41); // i32.const len
        try writeSleb(code, self.a, @intCast(slice.len));
        try self.emitCallPrint(code);
    }

    fn allocNodeSlot(self: *WasmEmitter, node_idx: u32, ty: ValType) !u32 {
        if (self.local_count >= 248) return error.TooManyLocals;
        const slot = self.local_count;
        self.local_count += 1;
        try self.node_slots.append(self.a, .{ .node_idx = node_idx, .slot = slot, .ty = ty });
        return slot;
    }

    fn getNodeSlot(self: *const WasmEmitter, node_idx: u32) ?NodeSlot {
        for (self.node_slots.items) |ns| {
            if (ns.node_idx == node_idx) return ns;
        }
        return null;
    }

    fn bindScope(self: *WasmEmitter, name: []const u8, slot: u32, ty: ValType) !void {
        if (self.scope_len >= self.scope.len) return error.TooManyLocals;
        self.scope[self.scope_len] = .{ .name = name, .slot = slot, .ty = ty };
        self.scope_len += 1;
    }

    fn lookupScope(self: *const WasmEmitter, name: []const u8) ?ScopeBinding {
        var i: usize = self.scope_len;
        while (i > 0) {
            i -= 1;
            if (std.mem.eql(u8, self.scope[i].name, name)) return self.scope[i];
        }
        return null;
    }

    fn findStruct(self: *const WasmEmitter, name: []const u8) ?u16 {
        for (self.structs.items, 0..) |s, idx| {
            if (std.mem.eql(u8, s.name, name)) return @intCast(idx);
        }
        return null;
    }

    fn findFn(self: *const WasmEmitter, name: []const u8) ?FnSig {
        for (self.fns.items) |f| {
            if (std.mem.eql(u8, f.name, name)) return f;
        }
        return null;
    }

    fn resolveAliasNode(self: *const WasmEmitter, type_node_idx: u32) u32 {
        var cur = type_node_idx;
        var guard: u8 = 0;
        while (guard < 64) : (guard += 1) {
            switch (self.tree.node(cur)) {
                .type_ident => |ti| {
                    const target = self.aliases.get(ti.name) orelse break;
                    cur = target;
                },
                else => break,
            }
        }
        return cur;
    }

    /// Strict type gate: maps AST type nodes to `ValType`.
    fn checkTypeNode(self: *const WasmEmitter, type_node_idx: u32) EmitError!ValType {
        switch (self.tree.node(self.resolveAliasNode(type_node_idx))) {
            .type_ident => |ti| {
                if (ti.generics.len != 0 or ti.inst_name.len != 0) return error.UnsupportedType;
                if (std.mem.eql(u8, ti.name, "i32") or
                    std.mem.eql(u8, ti.name, "i64") or
                    std.mem.eql(u8, ti.name, "u32") or
                    std.mem.eql(u8, ti.name, "u64")) return ValType.INT;
                if (std.mem.eql(u8, ti.name, "bool")) return ValType.BOOL;
                if (std.mem.eql(u8, ti.name, "string")) return ValType.STR;
                if (self.findStruct(ti.name)) |sid| return ValType.makeStruct(sid);
                return error.UnsupportedType;
            },
            .type_array => |ta| {
                const elem_ty = try self.checkTypeNode(ta.elem);
                return try ValType.makeArray(elem_ty);
            },
            else => return error.UnsupportedType,
        }
    }

    fn exprType(self: *const WasmEmitter, node_idx: u32) EmitError!ValType {
        switch (self.tree.node(node_idx)) {
            .int_literal => return ValType.INT,
            .bool_literal => return ValType.BOOL,
            .string_literal => return ValType.STR,
            .float_literal, .nil_literal, .some_expr, .none_expr, .ok_expr, .err_expr => return error.UnsupportedType,
            .identifier => |name| {
                const b = self.lookupScope(name) orelse return error.UnknownIdentifier;
                return b.ty;
            },
            .array_literal => |list| {
                const elems = self.tree.extraSlice(list);
                if (elems.len == 0) return error.UnsupportedType;
                const first_ty = try self.exprType(elems[0]);
                for (elems[1..]) |e| {
                    const et = try self.exprType(e);
                    if (!first_ty.eql(et)) return error.UnsupportedType;
                }
                return try ValType.makeArray(first_ty);
            },
            .struct_literal => |sl| {
                if (sl.inst_name.len != 0) return error.UnsupportedType;
                const sid = self.findStruct(sl.name) orelse return error.UnsupportedType;
                const sinfo = &self.structs.items[sid];
                const init_fields = self.tree.extraSlice(sl.fields);
                if (init_fields.len != sinfo.field_count) return error.UnsupportedType;
                for (init_fields) |if_idx| {
                    const sf = self.tree.node(if_idx).struct_init_field;
                    const fidx = sinfo.findField(sf.name) orelse return error.UnsupportedType;
                    const vty = try self.exprType(sf.value);
                    if (!vty.eql(sinfo.fields[fidx].ty)) return error.UnsupportedType;
                }
                return ValType.makeStruct(sid);
            },
            .index_expr => |ix| {
                const obj_ty = try self.exprType(ix.object);
                if (obj_ty.kind != .array) return error.UnsupportedType;
                const idx_ty = try self.exprType(ix.index);
                if (idx_ty.kind != .int) return error.UnsupportedType;
                return obj_ty.elemType();
            },
            .field_access => |fa| {
                if (fa.method.len != 0) return error.UnsupportedNode;
                const obj_ty = try self.exprType(fa.object);
                if (obj_ty.kind != .struct_) return error.UnsupportedType;
                const sinfo = &self.structs.items[obj_ty.sub];
                const fidx = sinfo.findField(fa.field) orelse return error.UnsupportedType;
                return sinfo.fields[fidx].ty;
            },
            .unary_expr => |u| switch (u.op) {
                .bang, .kw_not => {
                    _ = try self.exprType(u.operand);
                    return ValType.BOOL;
                },
                .minus, .tilde => {
                    const k = try self.exprType(u.operand);
                    if (k.kind != .int) return error.UnsupportedType;
                    return ValType.INT;
                },
                else => return error.UnsupportedNode,
            },
            .binary_expr => |b| {
                const lt = try self.exprType(b.left);
                const rt = try self.exprType(b.right);
                switch (b.op) {
                    .plus => {
                        if (lt.kind == .str and rt.kind == .str) return ValType.STR;
                        if (lt.kind == .int and rt.kind == .int) return ValType.INT;
                        return error.UnsupportedType;
                    },
                    .eq_eq, .neq => {
                        if (!lt.eql(rt) or lt.kind == .void_) return error.UnsupportedType;
                        return ValType.BOOL;
                    },
                    .lt, .gt, .le, .ge => {
                        if (lt.kind != .int or rt.kind != .int) return error.UnsupportedType;
                        return ValType.BOOL;
                    },
                    .and_and, .or_or, .kw_and, .kw_or => {
                        if (lt.kind != .bool_ or rt.kind != .bool_) return error.UnsupportedType;
                        return ValType.BOOL;
                    },
                    .minus, .star, .slash, .percent, .amp, .pipe, .caret, .shl, .shr => {
                        if (lt.kind != .int or rt.kind != .int) return error.UnsupportedType;
                        return ValType.INT;
                    },
                    else => return error.UnsupportedNode,
                }
            },
            .call_expr => |c| {
                const callee_node = self.tree.node(c.callee);
                const fn_name = switch (callee_node) {
                    .identifier => |id| id,
                    else => return error.UnsupportedNode,
                };
                if (std.mem.eql(u8, fn_name, "print")) return ValType.VOID;
                const sig = self.findFn(fn_name) orelse return error.UnknownFunction;
                return sig.ret_type;
            },
            .if_expr => |ie| {
                const tk = try self.exprType(ie.then_block);
                if (ie.else_block) |eb| {
                    const ek = try self.exprType(eb);
                    if (tk.eql(ek)) return tk;
                }
                return ValType.VOID;
            },
            .block => |b| {
                if (b.tail) |t| return try self.exprType(t);
                return ValType.VOID;
            },
            .assignment => |asg| {
                switch (self.tree.node(asg.target)) {
                    .identifier => |name| {
                        const b = self.lookupScope(name) orelse return error.UnknownIdentifier;
                        const vt = try self.exprType(asg.value);
                        if (!b.ty.eql(vt)) return error.UnsupportedType;
                        return vt;
                    },
                    .index_expr => |ix| {
                        const arr_ty = try self.exprType(ix.object);
                        if (arr_ty.kind != .array) return error.UnsupportedType;
                        const idx_ty = try self.exprType(ix.index);
                        if (idx_ty.kind != .int) return error.UnsupportedType;
                        const vt = try self.exprType(asg.value);
                        if (!arr_ty.elemType().eql(vt)) return error.UnsupportedType;
                        return vt;
                    },
                    .field_access => |fa| {
                        if (fa.method.len != 0) return error.UnsupportedNode;
                        const obj_ty = try self.exprType(fa.object);
                        if (obj_ty.kind != .struct_) return error.UnsupportedType;
                        const sinfo = &self.structs.items[obj_ty.sub];
                        const fidx = sinfo.findField(fa.field) orelse return error.UnsupportedType;
                        const vt = try self.exprType(asg.value);
                        if (!sinfo.fields[fidx].ty.eql(vt)) return error.UnsupportedType;
                        return vt;
                    },
                    else => return error.UnsupportedNode,
                }
            },
            .compound_assignment, .while_expr, .for_expr => return ValType.VOID,
            else => return error.UnsupportedNode,
        }
    }

    /// Walk function body to allocate locals and infer unannotated return types.
    fn collectLocals(self: *WasmEmitter, node_idx: u32, inferred_ret: *ValType) EmitError!void {
        const n = self.tree.node(node_idx);
        switch (n) {
            .block => |b| {
                const saved_scope = self.scope_len;
                defer self.scope_len = saved_scope;
                for (self.tree.extraSlice(b.stmts)) |stmt| {
                    try self.collectLocals(stmt, inferred_ret);
                }
                if (b.tail) |t| {
                    try self.collectLocals(t, inferred_ret);
                }
            },
            .var_decl, .const_decl => |vd| {
                var ty: ValType = ValType.INT;
                if (vd.value) |val_idx| {
                    try self.collectLocals(val_idx, inferred_ret);
                    if (vd.type_node) |tn| {
                        ty = try self.checkTypeNode(tn);
                        const vt = try self.exprType(val_idx);
                        if (!vt.eql(ty)) return error.UnsupportedType;
                    } else {
                        ty = try self.exprType(val_idx);
                        if (ty.kind == .void_) return error.UnsupportedType;
                    }
                } else {
                    const tn = vd.type_node orelse return error.UnsupportedNode;
                    ty = try self.checkTypeNode(tn);
                    if (ty.kind != .array and ty.kind != .struct_) return error.UnsupportedNode;
                }
                const slot = try self.allocNodeSlot(node_idx, ty);
                try self.bindScope(vd.name, slot, ty);
            },
            .return_stmt => |ret_opt| {
                if (ret_opt) |r| {
                    try self.collectLocals(r, inferred_ret);
                    const rt = try self.exprType(r);
                    if (rt.kind == .void_) return error.UnsupportedType;
                    inferred_ret.* = rt;
                }
            },
            .if_expr => |ie| {
                try self.collectLocals(ie.cond, inferred_ret);
                try self.collectLocals(ie.then_block, inferred_ret);
                if (ie.else_block) |eb| try self.collectLocals(eb, inferred_ret);
            },
            .while_expr => |we| {
                try self.collectLocals(we.cond, inferred_ret);
                try self.collectLocals(we.body, inferred_ret);
            },
            .for_expr => |fe| {
                const iter_node = self.tree.node(fe.iter);
                const saved_scope = self.scope_len;
                defer self.scope_len = saved_scope;
                switch (iter_node) {
                    .range_expr => |rng| {
                        const s_idx = rng.start_node orelse return error.UnsupportedNode;
                        const e_idx = rng.end_node orelse return error.UnsupportedNode;
                        try self.collectLocals(s_idx, inferred_ret);
                        try self.collectLocals(e_idx, inferred_ret);
                        const var_slot = try self.allocNodeSlot(node_idx, ValType.INT);
                        _ = try self.allocNodeSlot(0x8000_0000 | node_idx, ValType.INT); // end_slot
                        try self.bindScope(fe.var_name, var_slot, ValType.INT);
                    },
                    else => {
                        try self.collectLocals(fe.iter, inferred_ret);
                        const iter_ty = try self.exprType(fe.iter);
                        if (iter_ty.kind != .array) return error.UnsupportedNode;
                        const elem_ty = iter_ty.elemType();
                        const var_slot = try self.allocNodeSlot(node_idx, elem_ty);
                        _ = try self.allocNodeSlot(0x8000_0000 | node_idx, ValType.INT); // idx_slot = var_slot + 1
                        _ = try self.allocNodeSlot(0x4000_0000 | node_idx, iter_ty); // arr_slot = var_slot + 2
                        try self.bindScope(fe.var_name, var_slot, elem_ty);
                    },
                }
                try self.collectLocals(fe.body, inferred_ret);
            },
            .array_literal => |list| {
                for (self.tree.extraSlice(list)) |e| try self.collectLocals(e, inferred_ret);
            },
            .struct_literal => |sl| {
                for (self.tree.extraSlice(sl.fields)) |if_idx| {
                    const sf = self.tree.node(if_idx).struct_init_field;
                    try self.collectLocals(sf.value, inferred_ret);
                }
            },
            .index_expr => |ix| {
                try self.collectLocals(ix.object, inferred_ret);
                try self.collectLocals(ix.index, inferred_ret);
            },
            .field_access => |fa| try self.collectLocals(fa.object, inferred_ret),
            .binary_expr => |b| {
                try self.collectLocals(b.left, inferred_ret);
                try self.collectLocals(b.right, inferred_ret);
            },
            .unary_expr => |u| try self.collectLocals(u.operand, inferred_ret),
            .assignment => |asg| {
                try self.collectLocals(asg.target, inferred_ret);
                try self.collectLocals(asg.value, inferred_ret);
            },
            .compound_assignment => |ca| {
                try self.collectLocals(ca.target, inferred_ret);
                try self.collectLocals(ca.value, inferred_ret);
            },
            .call_expr => |c| {
                for (self.tree.extraSlice(c.args)) |arg| try self.collectLocals(arg, inferred_ret);
            },
            .expr_stmt => |inner| try self.collectLocals(inner, inferred_ret),
            else => {},
        }
    }

    /// Func 1: `__write_i64(val: i64)` — formats signed 64-bit integer WITHOUT `\n` into `0..31`.
    fn emitWriteI64Helper(self: *WasmEmitter, body: *std.ArrayListUnmanaged(u8)) !void {
        // param 0: val (i64)
        // local 1: ptr (i32), local 2: neg (i32), local 3: abs (i64)
        try writeUleb(body, self.a, 2);
        try writeUleb(body, self.a, 2);
        try body.append(self.a, 0x7F); // 2 x i32 (ptr, neg)
        try writeUleb(body, self.a, 1);
        try body.append(self.a, 0x7E); // 1 x i64 (abs)

        const code = [_]u8{
            0x41, 32, 0x21, 1, // ptr = 32
            0x20, 0, 0x42, 0, 0x53, // local.get 0; i64.const 0; i64.lt_s
            0x04, 0x40, // if
            0x41, 1, 0x21, 2, // neg = 1
            0x42, 0, 0x20, 0, 0x7D, 0x21, 3, // abs = 0 - val (i64.sub)
            0x05, // else
            0x41, 0, 0x21, 2, // neg = 0
            0x20, 0, 0x21, 3, // abs = val
            0x0B, // end
            0x03, 0x40, // loop
            0x20, 1, 0x41, 1,  0x6B, 0x21, 1, // ptr -= 1
            0x20, 1, 0x41, 48,
            0x20, 3, 0x42, 10, 0x82, 0xA7, // i32.wrap_i64(abs rem_u 10)
            0x6A, // + 48
            0x3A, 0x00, 0x00, // mem[ptr] = digit
            0x20, 3, 0x42, 10, 0x80, 0x22, 3, // abs = abs div_u 10
            0x42, 0, 0x52, // abs != 0 (i64.ne)
            0x0D, 0x00, // br_if 0
            0x0B, // end loop
            0x20,
            2,
            0x04,
            0x40,
            0x20,
            1,
            0x41,
            1,
            0x6B,
            0x22,
            1,
            0x41,
            45,
            0x3A,
            0x00,
            0x00,
            0x0B,
            0x20,
            1,
            0x41,
            32,
            0x20,
            1,
            0x6B,
        };
        try body.appendSlice(self.a, &code);
        try self.emitCallPrint(body);
        try body.append(self.a, 0x0B); // end func
    }

    /// `call __print; drop`.
    fn emitCallPrint(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8)) !void {
        try code.append(self.a, 0x10);
        try writeUleb(code, self.a, self.print_idx);
        try code.append(self.a, 0x1A);
    }

    /// Last defined func: `__print(ptr: i32, len: i32) -> i32` = `fd_write(1, iov@48, 1, nwritten@56)`.
    /// The iovec lives in the print scratch (0..64); `__write_i64` only uses bytes below 32.
    fn emitPrintHelper(self: *WasmEmitter, body: *std.ArrayListUnmanaged(u8)) !void {
        try writeUleb(body, self.a, 0); // 0 locals
        try body.appendSlice(self.a, &.{
            0x41, 48, 0x20, 0, 0x36, 0x02, 0x00, // mem[48] = ptr
            0x41, 52, 0x20, 1, 0x36, 0x02, 0x00, // mem[52] = len
            0x23, 1, 0x41, 48, 0x41, 1, 0x41, 56, // fd=$out_fd, iovs=48, iovs_len=1, nwritten=56
            0x10, 0x00, // call 0 (fd_write)
            0x0B,
        });
    }

    /// Func 2: `__write_str(fat: i64)` — prints slice `(fat >> 32, fat & 0xFFFFFFFF)` WITHOUT `\n`.
    fn emitWriteStrHelper(self: *WasmEmitter, body: *std.ArrayListUnmanaged(u8)) !void {
        try writeUleb(body, self.a, 0); // 0 locals
        const code = [_]u8{
            0x20, 0, 0x42, 32, 0x88, 0xA7, // i32.wrap_i64(fat >>_u 32)
            0x20, 0, 0xA7, // i32.wrap_i64(fat)
        };
        try body.appendSlice(self.a, &code);
        try self.emitCallPrint(body);
        try body.append(self.a, 0x0B);
    }

    /// Func 3: `__str_concat(a: i64, b: i64) -> i64` — bump-allocates `len_a + len_b` at global 0.
    fn emitStrConcatHelper(self: *WasmEmitter, body: *std.ArrayListUnmanaged(u8)) !void {
        try writeUleb(body, self.a, 1);
        try writeUleb(body, self.a, 6);
        try body.append(self.a, 0x7F); // 6 x i32

        const code = [_]u8{
            0x20, 0, 0x42, 32, 0x88, 0xA7, 0x21, 2, // pa = wrap(a >> 32)
            0x20, 0, 0xA7, 0x21, 3, // la = wrap(a)
            0x20, 1, 0x42, 32, 0x88, 0xA7, 0x21, 4, // pb = wrap(b >> 32)
            0x20, 1, 0xA7, 0x21, 5, // lb = wrap(b)
            0x23, 0,    0x21, 6, // dst = global.get 0 ($heap_ptr)
            0x20, 6,    0x20, 3,
            0x6A, 0x20, 5,    0x6A,
            0x24, 0,
            // grow memory when $heap_ptr passes memory.size; trap only if memory.grow fails
            0x23, 0, 0x3F, 0x00, 0x41, 16, 0x74, 0x4B, 0x04, 0x40, 0x23, 0, 0x3F, 0x00, 0x41, 16, 0x74, 0x6B, 0x41, 0xFF, 0xFF, 0x03, 0x6A, 0x41, 16, 0x76, 0x40, 0x00, 0x41, 0x7F, 0x46, 0x04, 0x40, 0x00, 0x0B, 0x0B,
            0x41, 0,    0x21, 7,
            0x02, 0x40, 0x03, 0x40,
            0x20, 7,    0x20, 3,
            0x4E, 0x0D, 0x01, 0x20,
            6,    0x20, 7,    0x6A,
            0x20, 2,    0x20, 7,
            0x6A, 0x2D, 0x00, 0x00,
            0x3A, 0x00, 0x00, 0x20,
            7,    0x41, 1,    0x6A,
            0x21, 7,    0x0C, 0x00,
            0x0B, 0x0B, 0x41, 0,
            0x21, 7,    0x02, 0x40,
            0x03, 0x40, 0x20, 7,
            0x20, 5,    0x4E, 0x0D,
            0x01, 0x20, 6,    0x20,
            3,    0x6A, 0x20, 7,
            0x6A, 0x20, 4,    0x20,
            7,    0x6A, 0x2D, 0x00,
            0x00, 0x3A, 0x00, 0x00,
            0x20, 7,    0x41, 1,
            0x6A, 0x21, 7,    0x0C,
            0x00, 0x0B, 0x0B, 0x20,
            6,    0xAD, 0x42, 32,
            0x86, 0x20, 3,    0x20,
            5,    0x6A, 0xAD, 0x84,
            0x0B,
        };
        try body.appendSlice(self.a, &code);
    }

    /// Func 4: `__str_eq(a: i64, b: i64) -> i64` — structural byte equality returning 0 or 1.
    fn emitStrEqHelper(self: *WasmEmitter, body: *std.ArrayListUnmanaged(u8)) !void {
        try writeUleb(body, self.a, 1);
        try writeUleb(body, self.a, 4);
        try body.append(self.a, 0x7F);

        const code = [_]u8{
            0x20, 0,    0xA7, 0x22, 3,
            0x20, 1,    0xA7, 0x47, 0x04,
            0x40, 0x42, 0,    0x0F, 0x0B,
            0x20, 0,    0x42, 32,   0x88,
            0xA7, 0x21, 2,    0x20, 1,
            0x42, 32,   0x88, 0xA7, 0x21,
            4,    0x41, 0,    0x21, 5,
            0x02, 0x40, 0x03, 0x40, 0x20,
            5,    0x20, 3,    0x4E, 0x0D,
            0x01, 0x20, 2,    0x20, 5,
            0x6A, 0x2D, 0x00, 0x00, 0x20,
            4,    0x20, 5,    0x6A, 0x2D,
            0x00, 0x00, 0x47, 0x04, 0x40,
            0x42, 0,    0x0F, 0x0B, 0x20,
            5,    0x41, 1,    0x6A, 0x21,
            5,    0x0C, 0x00, 0x0B, 0x0B,
            0x42, 1,    0x0B,
        };
        try body.appendSlice(self.a, &code);
    }

    /// Aligns `$heap_ptr` (global 0) up to 8 bytes, reserves `num_qwords * 8` bytes, traps if > 65536,
    /// and stores the 8-byte-aligned base address (`i64`) into `dst_slot`.
    fn emitHeapAlloc(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), num_qwords: u32, dst_slot: u32) !void {
        // aligned = (global.get 0 + 7) & -8
        try code.appendSlice(self.a, &.{ 0x23, 0, 0x41, 7, 0x6A, 0x41, 0x78, 0x71 }); // i32.const -8 (0x78 in 7-bit SLEB); i32.and
        try code.append(self.a, 0xAD); // i64.extend_i32_u
        try code.append(self.a, 0x22); // local.tee dst_slot
        try writeUleb(code, self.a, dst_slot);
        try code.append(self.a, 0xA7); // i32.wrap_i64
        try code.append(self.a, 0x41); // i32.const (num_qwords * 8)
        try writeSleb(code, self.a, @intCast(num_qwords * 8));
        try code.appendSlice(self.a, &.{ 0x6A, 0x24, 0 }); // i32.add; global.set 0
        // grow memory when $heap_ptr passes memory.size; trap only if memory.grow fails (> 4 GiB)
        try code.appendSlice(self.a, &.{ 0x23, 0, 0x3F, 0x00, 0x41, 16, 0x74, 0x4B, 0x04, 0x40, 0x23, 0, 0x3F, 0x00, 0x41, 16, 0x74, 0x6B, 0x41, 0xFF, 0xFF, 0x03, 0x6A, 0x41, 16, 0x76, 0x40, 0x00, 0x41, 0x7F, 0x46, 0x04, 0x40, 0x00, 0x0B, 0x0B });
    }

    /// Emits `if (local.get slot == 0) { runtime error: <msg> }` for nil-pointer dereference.
    fn emitNilCheck(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), slot: u32, node_idx: u32, msg: []const u8) !void {
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, slot);
        try code.appendSlice(self.a, &.{ 0x50, 0x04, 0x40 }); // i64.eqz; if
        try self.emitRtError(code, node_idx, msg);
        try code.append(self.a, 0x0B);
    }

    /// Starts a VM-identical runtime error: switches output to stderr and prints
    /// `<file>:<line>: runtime error: <msg>`. The caller may print more, then calls `emitRtExit`.
    fn emitRtBegin(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), node_idx: u32, msg: []const u8) !void {
        try code.appendSlice(self.a, &.{ 0x41, 2, 0x24, 1 }); // $out_fd = 2
        try self.emitPrintRawLiteral(code, self.file);
        try self.emitPrintRawLiteral(code, ":");
        try code.append(self.a, 0x42);
        try writeSleb(code, self.a, @intCast(self.tree.loc(node_idx).line));
        try code.appendSlice(self.a, &.{ 0x10, 0x02 }); // call 2 (__write_i64)
        try self.emitPrintRawLiteral(code, ": runtime error: ");
        try self.emitPrintRawLiteral(code, msg);
    }

    /// Ends a runtime error: newline, `proc_exit(1)`.
    fn emitRtExit(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8)) !void {
        try self.emitPrintRawLiteral(code, "\n");
        try code.appendSlice(self.a, &.{ 0x41, 1, 0x10, 0x01, 0x00 }); // proc_exit(1); unreachable
    }

    fn emitRtError(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), node_idx: u32, msg: []const u8) !void {
        try self.emitRtBegin(code, node_idx, msg);
        try self.emitRtExit(code);
    }

    /// Bounds check `idx` (slot) against `mem64[arr]` (slot) with the VM message
    /// `index <i> out of bounds (len <n>)`. Negative indices fail too (unsigned compare).
    fn emitBoundsCheck(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), arr: u32, idx: u32, node_idx: u32) !void {
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, idx);
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, arr);
        try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x5A, 0x04, 0x40 }); // i64.load; i64.ge_u; if
        try self.emitRtBegin(code, node_idx, "index ");
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, idx);
        try code.appendSlice(self.a, &.{ 0x10, 0x02 });
        try self.emitPrintRawLiteral(code, " out of bounds (len ");
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, arr);
        try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x10, 0x02 });
        try self.emitPrintRawLiteral(code, ")");
        try self.emitRtExit(code);
        try code.append(self.a, 0x0B);
    }

    /// Stack `[l, r]` -> `[l op r]` for `/ % << >>` with the VM's checks
    /// (zero divisor, INT64_MIN / -1, shift amount outside 0..63).
    fn emitCheckedIntOp(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), op: u8, node_idx: u32) !void {
        const sl = self.scratch_base;
        const sr = self.scratch_base + 1;
        try code.append(self.a, 0x21);
        try writeUleb(code, self.a, sr);
        try code.append(self.a, 0x21);
        try writeUleb(code, self.a, sl);
        if (op == 0x7F or op == 0x81) {
            try code.append(self.a, 0x20);
            try writeUleb(code, self.a, sr);
            try code.appendSlice(self.a, &.{ 0x50, 0x04, 0x40 }); // i64.eqz; if
            try self.emitRtError(code, node_idx, if (op == 0x7F) "division by zero" else "modulo by zero");
            try code.append(self.a, 0x0B);
            // l == INT64_MIN && r == -1
            try code.append(self.a, 0x20);
            try writeUleb(code, self.a, sl);
            try code.appendSlice(self.a, &.{ 0x42, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x7F, 0x51 });
            try code.append(self.a, 0x20);
            try writeUleb(code, self.a, sr);
            try code.appendSlice(self.a, &.{ 0x42, 0x7F, 0x51, 0x71, 0x04, 0x40 }); // i32.and; if
            try self.emitRtError(code, node_idx, "integer overflow");
            try code.append(self.a, 0x0B);
        } else {
            try code.append(self.a, 0x20);
            try writeUleb(code, self.a, sr);
            try code.appendSlice(self.a, &.{ 0x42, 0xC0, 0x00, 0x5A, 0x04, 0x40 }); // r >=_u 64; if
            try self.emitRtError(code, node_idx, "shift amount out of range (must be 0..63)");
            try code.append(self.a, 0x0B);
        }
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, sl);
        try code.append(self.a, 0x20);
        try writeUleb(code, self.a, sr);
        try code.append(self.a, op);
    }

    /// Emits formatting of the value on top of the Wasm stack (without trailing newline).
    /// `depth` selects scratch registers (`s3..s5`) so nested array/struct prints never collide.
    fn emitWriteValue(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), ty: ValType, depth: u32) EmitError!void {
        switch (ty.kind) {
            .int => {
                try code.appendSlice(self.a, &.{ 0x10, 0x02 }); // call 2 (__write_i64)
            },
            .str => {
                try code.appendSlice(self.a, &.{ 0x10, 0x03 }); // call 3 (__write_str)
            },
            .bool_ => {
                try code.appendSlice(self.a, &.{ 0xA7, 0x04, 0x40 }); // i32.wrap_i64; if
                self.label_depth += 1;
                try self.emitPrintRawLiteral(code, "true");
                try code.append(self.a, 0x05); // else
                try self.emitPrintRawLiteral(code, "false");
                try code.append(self.a, 0x0B); // end
                self.label_depth -= 1;
            },
            .array => {
                if (depth > 1) return error.UnsupportedType;
                const ptr_slot = self.scratch_base + 3 + depth * 2;
                const idx_slot = ptr_slot + 1;
                try code.append(self.a, 0x21); // local.set ptr_slot
                try writeUleb(code, self.a, ptr_slot);

                // if ptr == 0 { print("nil") } else { print("[...]") }
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, ptr_slot);
                try code.appendSlice(self.a, &.{ 0x50, 0x04, 0x40 }); // i64.eqz; if
                self.label_depth += 1;
                try self.emitPrintRawLiteral(code, "nil");
                try code.append(self.a, 0x05); // else

                try self.emitPrintRawLiteral(code, "[");
                // idx_slot = 0
                try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x21 });
                try writeUleb(code, self.a, idx_slot);

                // block { loop { if idx >= len break; if idx > 0 print(", "); print(elem[idx]); idx += 1; br 0 } }
                try code.appendSlice(self.a, &.{ 0x02, 0x40, 0x03, 0x40 });
                self.label_depth += 2;
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_slot);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, ptr_slot);
                try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x59, 0x0D, 0x01 }); // i64.load align=3 off=0; i64.ge_s; br_if 1

                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_slot);
                try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x55, 0x04, 0x40 }); // i64.gt_s; if
                self.label_depth += 1;
                try self.emitPrintRawLiteral(code, ", ");
                try code.append(self.a, 0x0B);
                self.label_depth -= 1;

                // load elem[idx]: i64.load(wrap(ptr_slot) + (wrap(idx_slot) << 3), offset=8)
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, ptr_slot);
                try code.append(self.a, 0xA7);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_slot);
                try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A, 0x29, 0x03, 0x08 });
                try self.emitWriteValue(code, ty.elemType(), depth + 1);

                // idx_slot += 1; br 0; end loop; end block
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_slot);
                try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x7C, 0x21 });
                try writeUleb(code, self.a, idx_slot);
                try code.appendSlice(self.a, &.{ 0x0C, 0x00, 0x0B, 0x0B });
                self.label_depth -= 2;

                try self.emitPrintRawLiteral(code, "]");
                try code.append(self.a, 0x0B); // end if/else
                self.label_depth -= 1;
            },
            .struct_ => {
                if (depth > 1) return error.UnsupportedType;
                const ptr_slot = self.scratch_base + 3 + depth * 2;
                try code.append(self.a, 0x21); // local.set ptr_slot
                try writeUleb(code, self.a, ptr_slot);

                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, ptr_slot);
                try code.appendSlice(self.a, &.{ 0x50, 0x04, 0x40 }); // if ptr == 0
                self.label_depth += 1;
                try self.emitPrintRawLiteral(code, "nil");
                try code.append(self.a, 0x05); // else

                const sinfo = self.structs.items[ty.sub];
                try self.emitPrintRawLiteral(code, sinfo.name);
                try self.emitPrintRawLiteral(code, " { ");
                for (0..sinfo.field_count) |fi| {
                    if (fi > 0) try self.emitPrintRawLiteral(code, ", ");
                    try self.emitPrintRawLiteral(code, sinfo.fields[fi].name);
                    try self.emitPrintRawLiteral(code, ": ");
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, ptr_slot);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03 });
                    try writeUleb(code, self.a, @intCast(fi * 8));
                    try self.emitWriteValue(code, sinfo.fields[fi].ty, depth + 1);
                }
                try self.emitPrintRawLiteral(code, " }");
                try code.append(self.a, 0x0B);
                self.label_depth -= 1;
            },
            .void_ => return error.UnsupportedType,
        }
    }

    /// Emits structural equality (`==` if `!invert`, `!=` if `invert`) of the two `ty` values on top of stack.
    fn emitAggregateEq(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), ty: ValType, invert: bool, depth: u8) EmitError!void {
        if (depth >= 2) return error.UnsupportedType;
        const base = self.scratch_base + 2 + @as(u32, depth) * 4;
        const s_a = base;
        const s_b = base + 1;
        const s_i = base + 2;
        const idx_s = base + 3;
        try code.append(self.a, 0x21);
        try writeUleb(code, self.a, s_b);
        try code.append(self.a, 0x21);
        try writeUleb(code, self.a, s_a);

        switch (ty.kind) {
            .array => {
                const et = ty.elemType();
                // s_i holds result (default 1); check len equality then loop elements
                try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x21 });
                try writeUleb(code, self.a, s_i);

                // if s_a != s_b
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_a);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_b);
                try code.appendSlice(self.a, &.{ 0x52, 0x04, 0x40 }); // i64.ne; if
                self.label_depth += 1;

                // if len(s_a) != len(s_b) -> s_i = 0
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_a);
                try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00 });
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_b);
                try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x52, 0x04, 0x40 }); // len_a != len_b; if
                self.label_depth += 1;
                try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x21 });
                try writeUleb(code, self.a, s_i);
                try code.append(self.a, 0x05); // else: loop elements using idx_s as index
                try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x21 });
                try writeUleb(code, self.a, idx_s);
                try code.appendSlice(self.a, &.{ 0x02, 0x40, 0x03, 0x40 });
                self.label_depth += 2;
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_s);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_a);
                try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x59, 0x0D, 0x01 }); // idx >= len -> break

                // load a[idx] and b[idx]
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_a);
                try code.append(self.a, 0xA7);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_s);
                try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A, 0x29, 0x03, 0x08 });

                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_b);
                try code.append(self.a, 0xA7);
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_s);
                try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A, 0x29, 0x03, 0x08 });

                if (et.kind == .str) {
                    try code.appendSlice(self.a, &.{ 0x10, 0x05, 0x50 }); // !__str_eq
                } else if (et.kind == .array or et.kind == .struct_) {
                    try self.emitAggregateEq(code, et, true, depth + 1);
                    try code.append(self.a, 0xA7); // i32.wrap_i64
                } else {
                    try code.append(self.a, 0x52); // i64.ne
                }
                try code.appendSlice(self.a, &.{ 0x04, 0x40, 0x42, 0x00, 0x21 });
                try writeUleb(code, self.a, s_i);
                try code.appendSlice(self.a, &.{ 0x0C, 0x02, 0x0B }); // break out of loop

                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, idx_s);
                try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x7C, 0x21 });
                try writeUleb(code, self.a, idx_s);
                try code.appendSlice(self.a, &.{ 0x0C, 0x00, 0x0B, 0x0B });
                self.label_depth -= 2;

                try code.append(self.a, 0x0B); // end len if/else
                self.label_depth -= 1;
                try code.append(self.a, 0x0B); // end s_a != s_b
                self.label_depth -= 1;

                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_i);
                if (invert) try code.appendSlice(self.a, &.{ 0x50, 0xAD });
            },
            .struct_ => {
                const sinfo = self.structs.items[ty.sub];
                try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x21 });
                try writeUleb(code, self.a, s_i);
                for (0..sinfo.field_count) |fi| {
                    const ft = sinfo.fields[fi].ty;
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s_a);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03 });
                    try writeUleb(code, self.a, @intCast(fi * 8));
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s_b);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03 });
                    try writeUleb(code, self.a, @intCast(fi * 8));
                    if (ft.kind == .str) {
                        try code.appendSlice(self.a, &.{ 0x10, 0x05, 0x50 });
                    } else if (ft.kind == .array or ft.kind == .struct_) {
                        try self.emitAggregateEq(code, ft, true, depth + 1);
                        try code.append(self.a, 0xA7); // i32.wrap_i64
                    } else {
                        try code.append(self.a, 0x52); // i64.ne
                    }
                    try code.appendSlice(self.a, &.{ 0x04, 0x40, 0x42, 0x00, 0x21 });
                    try writeUleb(code, self.a, s_i);
                    try code.append(self.a, 0x0B);
                }
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s_i);
                if (invert) try code.appendSlice(self.a, &.{ 0x50, 0xAD });
            },
            else => unreachable,
        }
    }

    fn emitExpr(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), node_idx: u32, want_val: bool) EmitError!void {
        const n = self.tree.node(node_idx);
        switch (n) {
            .int_literal => |v| {
                if (want_val) {
                    try code.append(self.a, 0x42); // i64.const
                    try writeSleb(code, self.a, v);
                }
            },
            .bool_literal => |b| {
                if (want_val) {
                    try code.append(self.a, 0x42); // i64.const
                    try writeSleb(code, self.a, if (b) 1 else 0);
                }
            },
            .string_literal => |s| {
                const slice = try self.internRawString(s);
                if (want_val) {
                    const fat: i64 = @bitCast((@as(u64, slice.offset) << 32) | @as(u64, slice.len));
                    try code.append(self.a, 0x42); // i64.const
                    try writeSleb(code, self.a, fat);
                }
            },
            .identifier => |name| {
                const b = self.lookupScope(name) orelse return error.UnknownIdentifier;
                if (want_val) {
                    try code.append(self.a, 0x20); // local.get
                    try writeUleb(code, self.a, b.slot);
                }
            },
            .array_literal => |list| {
                _ = try self.exprType(node_idx);
                const elems = self.tree.extraSlice(list);
                // Push all element values onto the Wasm operand stack first (re-entrant!)
                for (elems) |e_idx| {
                    try self.emitExpr(code, e_idx, true);
                }
                const s0 = self.scratch_base;
                const s1 = self.scratch_base + 1;
                try self.emitHeapAlloc(code, @intCast(elems.len + 1), s0);
                // mem64[s0 + 0] = elems.len
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, s0);
                try code.appendSlice(self.a, &.{ 0xA7, 0x42 });
                try writeSleb(code, self.a, @intCast(elems.len));
                try code.appendSlice(self.a, &.{ 0x37, 0x03, 0x00 }); // i64.store align=3 off=0

                // Pop elements in reverse order from the Wasm stack into mem64[s0 + 8 + i * 8]
                var i: usize = elems.len;
                while (i > 0) {
                    i -= 1;
                    try code.append(self.a, 0x21); // local.set s1
                    try writeUleb(code, self.a, s1);
                    try code.append(self.a, 0x20); // local.get s0
                    try writeUleb(code, self.a, s0);
                    try code.append(self.a, 0xA7); // i32.wrap_i64
                    try code.append(self.a, 0x20); // local.get s1
                    try writeUleb(code, self.a, s1);
                    try code.appendSlice(self.a, &.{ 0x37, 0x03 }); // i64.store align=3
                    try writeUleb(code, self.a, @intCast(8 + i * 8));
                }
                if (want_val) {
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s0);
                }
            },
            .struct_literal => |sl| {
                const sty = try self.exprType(node_idx);
                const sinfo = &self.structs.items[sty.sub];
                const init_fields = self.tree.extraSlice(sl.fields);
                var field_indices: [16]u32 = undefined;
                for (init_fields, 0..) |if_idx, k| {
                    const sf = self.tree.node(if_idx).struct_init_field;
                    field_indices[k] = sinfo.findField(sf.name).?;
                    try self.emitExpr(code, sf.value, true);
                }
                const s0 = self.scratch_base;
                const s1 = self.scratch_base + 1;
                try self.emitHeapAlloc(code, @max(1, sinfo.field_count), s0);
                var k: usize = init_fields.len;
                while (k > 0) {
                    k -= 1;
                    try code.append(self.a, 0x21); // local.set s1
                    try writeUleb(code, self.a, s1);
                    try code.append(self.a, 0x20); // local.get s0
                    try writeUleb(code, self.a, s0);
                    try code.append(self.a, 0xA7); // i32.wrap_i64
                    try code.append(self.a, 0x20); // local.get s1
                    try writeUleb(code, self.a, s1);
                    try code.appendSlice(self.a, &.{ 0x37, 0x03 }); // i64.store align=3
                    try writeUleb(code, self.a, field_indices[k] * 8);
                }
                if (want_val) {
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s0);
                }
            },
            .index_expr => |ix| {
                _ = try self.exprType(node_idx);
                try self.emitExpr(code, ix.object, true);
                try self.emitExpr(code, ix.index, true);
                const s0 = self.scratch_base;
                const s1 = self.scratch_base + 1;
                try code.append(self.a, 0x21); // s1 = idx
                try writeUleb(code, self.a, s1);
                try code.append(self.a, 0x21); // s0 = arr_ptr
                try writeUleb(code, self.a, s0);
                try self.emitNilCheck(code, s0, node_idx, "cannot index nil");
                try self.emitBoundsCheck(code, s0, s1, node_idx);

                if (want_val) {
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s0);
                    try code.append(self.a, 0xA7);
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s1);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A, 0x29, 0x03, 0x08 });
                }
            },
            .field_access => |fa| {
                _ = try self.exprType(node_idx);
                const obj_ty = try self.exprType(fa.object);
                const sinfo = &self.structs.items[obj_ty.sub];
                const fidx = sinfo.findField(fa.field).?;
                try self.emitExpr(code, fa.object, true);
                const s0 = self.scratch_base;
                try code.append(self.a, 0x21);
                try writeUleb(code, self.a, s0);
                try self.emitNilCheck(code, s0, node_idx, "cannot access field on nil");
                if (want_val) {
                    try code.append(self.a, 0x20);
                    try writeUleb(code, self.a, s0);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03 });
                    try writeUleb(code, self.a, fidx * 8);
                }
            },
            .unary_expr => |u| {
                switch (u.op) {
                    .minus => {
                        _ = try self.exprType(u.operand);
                        try code.append(self.a, 0x42);
                        try writeSleb(code, self.a, 0);
                        try self.emitExpr(code, u.operand, true);
                        try code.append(self.a, 0x7D); // i64.sub
                    },
                    .tilde => {
                        _ = try self.exprType(u.operand);
                        try self.emitExpr(code, u.operand, true);
                        try code.append(self.a, 0x42);
                        try writeSleb(code, self.a, -1);
                        try code.append(self.a, 0x85); // i64.xor -1
                    },
                    .bang, .kw_not => {
                        _ = try self.exprType(u.operand);
                        try self.emitExpr(code, u.operand, true);
                        try code.appendSlice(self.a, &.{ 0x50, 0xAD });
                    },
                    else => return error.UnsupportedNode,
                }
                if (!want_val) try code.append(self.a, 0x1A);
            },
            .binary_expr => |b| {
                const lt = try self.exprType(b.left);
                const rt = try self.exprType(b.right);

                if (lt.kind == .str and rt.kind == .str) {
                    try self.emitExpr(code, b.left, true);
                    try self.emitExpr(code, b.right, true);
                    switch (b.op) {
                        .plus => try code.appendSlice(self.a, &.{ 0x10, 0x04 }),
                        .eq_eq => try code.appendSlice(self.a, &.{ 0x10, 0x05 }),
                        .neq => try code.appendSlice(self.a, &.{ 0x10, 0x05, 0x50, 0xAD }),
                        else => return error.UnsupportedType,
                    }
                    if (!want_val) try code.append(self.a, 0x1A);
                    return;
                }

                if ((lt.kind == .array or lt.kind == .struct_) and (b.op == .eq_eq or b.op == .neq)) {
                    try self.emitExpr(code, b.left, true);
                    try self.emitExpr(code, b.right, true);
                    try self.emitAggregateEq(code, lt, b.op == .neq, 0);
                    if (!want_val) try code.append(self.a, 0x1A);
                    return;
                }

                if (b.op == .and_and or b.op == .kw_and) {
                    try self.emitExpr(code, b.left, true);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x04, 0x7E });
                    self.label_depth += 1;
                    try self.emitExpr(code, b.right, true);
                    try code.appendSlice(self.a, &.{ 0x42, 0, 0x52, 0xAD });
                    try code.appendSlice(self.a, &.{ 0x05, 0x42, 0, 0x0B });
                    self.label_depth -= 1;
                    if (!want_val) try code.append(self.a, 0x1A);
                    return;
                }
                if (b.op == .or_or or b.op == .kw_or) {
                    try self.emitExpr(code, b.left, true);
                    try code.appendSlice(self.a, &.{ 0xA7, 0x04, 0x7E, 0x42, 1, 0x05 });
                    self.label_depth += 1;
                    try self.emitExpr(code, b.right, true);
                    try code.appendSlice(self.a, &.{ 0x42, 0, 0x52, 0xAD, 0x0B });
                    self.label_depth -= 1;
                    if (!want_val) try code.append(self.a, 0x1A);
                    return;
                }

                try self.emitExpr(code, b.left, true);
                try self.emitExpr(code, b.right, true);

                switch (b.op) {
                    .plus => try code.append(self.a, 0x7C),
                    .minus => try code.append(self.a, 0x7D),
                    .star => try code.append(self.a, 0x7E),
                    .slash => try self.emitCheckedIntOp(code, 0x7F, node_idx),
                    .percent => try self.emitCheckedIntOp(code, 0x81, node_idx),
                    .amp => try code.append(self.a, 0x83),
                    .pipe => try code.append(self.a, 0x84),
                    .caret => try code.append(self.a, 0x85),
                    .shl => try self.emitCheckedIntOp(code, 0x86, node_idx),
                    .shr => try self.emitCheckedIntOp(code, 0x87, node_idx),
                    .eq_eq => try code.appendSlice(self.a, &.{ 0x51, 0xAD }),
                    .neq => try code.appendSlice(self.a, &.{ 0x52, 0xAD }),
                    .lt => try code.appendSlice(self.a, &.{ 0x53, 0xAD }),
                    .gt => try code.appendSlice(self.a, &.{ 0x55, 0xAD }),
                    .le => try code.appendSlice(self.a, &.{ 0x57, 0xAD }),
                    .ge => try code.appendSlice(self.a, &.{ 0x59, 0xAD }),
                    else => return error.UnsupportedNode,
                }
                if (!want_val) try code.append(self.a, 0x1A);
            },
            .assignment => |asg| {
                _ = try self.exprType(node_idx);
                switch (self.tree.node(asg.target)) {
                    .identifier => |name| {
                        const b = self.lookupScope(name) orelse return error.UnknownIdentifier;
                        try self.emitExpr(code, asg.value, true);
                        if (want_val) {
                            try code.append(self.a, 0x22); // local.tee
                        } else {
                            try code.append(self.a, 0x21); // local.set
                        }
                        try writeUleb(code, self.a, b.slot);
                    },
                    .index_expr => |ix| {
                        try self.emitExpr(code, ix.object, true);
                        try self.emitExpr(code, ix.index, true);
                        try self.emitExpr(code, asg.value, true);
                        const s0 = self.scratch_base;
                        const s1 = self.scratch_base + 1;
                        const s2 = self.scratch_base + 2;
                        try code.append(self.a, 0x21); // s2 = val
                        try writeUleb(code, self.a, s2);
                        try code.append(self.a, 0x21); // s1 = idx
                        try writeUleb(code, self.a, s1);
                        try code.append(self.a, 0x21); // s0 = arr_ptr
                        try writeUleb(code, self.a, s0);
                        try self.emitNilCheck(code, s0, node_idx, "cannot index nil");
                        try self.emitBoundsCheck(code, s0, s1, node_idx);

                        // mem64[s0 + 8 + (s1 << 3)] = s2
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, s0);
                        try code.append(self.a, 0xA7);
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, s1);
                        try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A });
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, s2);
                        try code.appendSlice(self.a, &.{ 0x37, 0x03, 0x08 });
                        if (want_val) {
                            try code.append(self.a, 0x20);
                            try writeUleb(code, self.a, s2);
                        }
                    },
                    .field_access => |fa| {
                        const obj_ty = try self.exprType(fa.object);
                        const sinfo = &self.structs.items[obj_ty.sub];
                        const fidx = sinfo.findField(fa.field).?;
                        try self.emitExpr(code, fa.object, true);
                        try self.emitExpr(code, asg.value, true);
                        const s0 = self.scratch_base;
                        const s2 = self.scratch_base + 2;
                        try code.append(self.a, 0x21); // s2 = val
                        try writeUleb(code, self.a, s2);
                        try code.append(self.a, 0x21); // s0 = struct_ptr
                        try writeUleb(code, self.a, s0);
                        try self.emitNilCheck(code, s0, node_idx, "cannot access field on nil");

                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, s0);
                        try code.append(self.a, 0xA7);
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, s2);
                        try code.appendSlice(self.a, &.{ 0x37, 0x03 });
                        try writeUleb(code, self.a, fidx * 8);
                        if (want_val) {
                            try code.append(self.a, 0x20);
                            try writeUleb(code, self.a, s2);
                        }
                    },
                    else => return error.UnsupportedNode,
                }
            },
            .compound_assignment => |ca| {
                const target_node = self.tree.node(ca.target);
                const name = switch (target_node) {
                    .identifier => |id| id,
                    else => return error.UnsupportedNode,
                };
                const b = self.lookupScope(name) orelse return error.UnknownIdentifier;
                try code.append(self.a, 0x20);
                try writeUleb(code, self.a, b.slot);
                try self.emitExpr(code, ca.value, true);
                if (b.ty.kind == .str and ca.op == .plus) {
                    try code.appendSlice(self.a, &.{ 0x10, 0x04 });
                } else {
                    const op_byte: u8 = switch (ca.op) {
                        .plus => 0x7C,
                        .minus => 0x7D,
                        .star => 0x7E,
                        .slash => 0x7F,
                        else => return error.UnsupportedNode,
                    };
                    if (op_byte == 0x7F) try self.emitCheckedIntOp(code, op_byte, node_idx) else try code.append(self.a, op_byte);
                }
                if (want_val) {
                    try code.append(self.a, 0x22);
                } else {
                    try code.append(self.a, 0x21);
                }
                try writeUleb(code, self.a, b.slot);
            },
            .call_expr => |c| {
                const callee_node = self.tree.node(c.callee);
                const fn_name = switch (callee_node) {
                    .identifier => |id| id,
                    else => return error.UnsupportedNode,
                };
                const args = self.tree.extraSlice(c.args);
                if (std.mem.eql(u8, fn_name, "print")) {
                    if (args.len != 1) return error.UnsupportedNode;
                    const at = try self.exprType(args[0]);
                    try self.emitExpr(code, args[0], true);
                    try self.emitWriteValue(code, at, 0);
                    try self.emitPrintRawLiteral(code, "\n");
                    if (want_val) {
                        try code.appendSlice(self.a, &.{ 0x42, 0 });
                    }
                    return;
                }
                const target_fn = self.findFn(fn_name) orelse return error.UnknownFunction;
                for (args) |arg| {
                    _ = try self.exprType(arg);
                    try self.emitExpr(code, arg, true);
                }
                // VM_CALL_DEPTH: `if $depth >= 1024 { call depth exceeded }`; $depth++ around the call.
                try code.appendSlice(self.a, &.{ 0x23, 2, 0x41, 0x80, 0x08, 0x4F, 0x04, 0x40 });
                try self.emitRtError(code, node_idx, "call depth exceeded");
                try code.appendSlice(self.a, &.{ 0x0B, 0x23, 2, 0x41, 1, 0x6A, 0x24, 2 });
                try code.append(self.a, 0x10);
                try writeUleb(code, self.a, target_fn.wasm_idx);
                try code.appendSlice(self.a, &.{ 0x23, 2, 0x41, 1, 0x6B, 0x24, 2 });
                if (target_fn.ret_type.kind != .void_ and !want_val) {
                    try code.append(self.a, 0x1A);
                } else if (target_fn.ret_type.kind == .void_ and want_val) {
                    try code.appendSlice(self.a, &.{ 0x42, 0 });
                }
            },
            .if_expr => |ie| {
                _ = try self.exprType(ie.cond);
                const inner_want = want_val and (ie.else_block != null) and ((try self.exprType(node_idx)).kind != .void_);
                try self.emitExpr(code, ie.cond, true);
                try code.append(self.a, 0xA7);
                try code.append(self.a, 0x04);
                try code.append(self.a, if (inner_want) @as(u8, 0x7E) else @as(u8, 0x40));
                self.label_depth += 1;
                try self.emitExpr(code, ie.then_block, inner_want);
                if (ie.else_block) |eb| {
                    try code.append(self.a, 0x05);
                    try self.emitExpr(code, eb, inner_want);
                }
                self.label_depth -= 1;
                try code.append(self.a, 0x0B);
                if (want_val and !inner_want) {
                    try code.appendSlice(self.a, &.{ 0x42, 0 });
                }
            },
            .while_expr => |we| {
                _ = try self.exprType(we.cond);
                try code.appendSlice(self.a, &.{ 0x02, 0x40, 0x03, 0x40 });
                const prev_brk = self.loop_break_depth;
                const prev_cnt = self.loop_cont_depth;
                self.label_depth += 2;
                self.loop_break_depth = self.label_depth - 1;
                self.loop_cont_depth = self.label_depth;

                try self.emitExpr(code, we.cond, true);
                try code.appendSlice(self.a, &.{ 0x50, 0x0D, 0x01 });

                try self.emitExpr(code, we.body, false);

                try code.appendSlice(self.a, &.{ 0x0C, 0x00, 0x0B, 0x0B });
                self.label_depth -= 2;
                self.loop_break_depth = prev_brk;
                self.loop_cont_depth = prev_cnt;
                if (want_val) {
                    try code.appendSlice(self.a, &.{ 0x42, 0 });
                }
            },
            .for_expr => |fe| {
                const iter_node = self.tree.node(fe.iter);
                const ns = self.getNodeSlot(node_idx) orelse return error.UnknownIdentifier;
                const var_slot = ns.slot;
                switch (iter_node) {
                    .range_expr => |rng| {
                        const start_idx = rng.start_node orelse return error.UnsupportedNode;
                        const end_idx = rng.end_node orelse return error.UnsupportedNode;
                        if ((try self.exprType(start_idx)).kind != .int or (try self.exprType(end_idx)).kind != .int) {
                            return error.UnsupportedType;
                        }
                        const end_slot = var_slot + 1;

                        try self.emitExpr(code, start_idx, true);
                        try code.append(self.a, 0x21);
                        try writeUleb(code, self.a, var_slot);

                        try self.emitExpr(code, end_idx, true);
                        try code.append(self.a, 0x21);
                        try writeUleb(code, self.a, end_slot);

                        try code.appendSlice(self.a, &.{ 0x02, 0x40, 0x03, 0x40 });
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, var_slot);
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, end_slot);
                        try code.append(self.a, if (rng.inclusive) @as(u8, 0x55) else @as(u8, 0x59));
                        try code.appendSlice(self.a, &.{ 0x0D, 0x01 });

                        try code.appendSlice(self.a, &.{ 0x02, 0x40 });
                        const prev_brk = self.loop_break_depth;
                        const prev_cnt = self.loop_cont_depth;
                        const saved_scope = self.scope_len;
                        defer self.scope_len = saved_scope;
                        try self.bindScope(fe.var_name, var_slot, ValType.INT);

                        self.label_depth += 3;
                        self.loop_break_depth = self.label_depth - 2;
                        self.loop_cont_depth = self.label_depth;

                        try self.emitExpr(code, fe.body, false);

                        self.label_depth -= 3;
                        self.loop_break_depth = prev_brk;
                        self.loop_cont_depth = prev_cnt;
                        try code.append(self.a, 0x0B);

                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, var_slot);
                        try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x7C, 0x21 });
                        try writeUleb(code, self.a, var_slot);

                        try code.appendSlice(self.a, &.{ 0x0C, 0x00, 0x0B, 0x0B });
                    },
                    else => {
                        const idx_slot = var_slot + 1;
                        const arr_slot = var_slot + 2;

                        try self.emitExpr(code, fe.iter, true);
                        try code.append(self.a, 0x21);
                        try writeUleb(code, self.a, arr_slot);
                        try self.emitNilCheck(code, arr_slot, fe.iter, "cannot take length of nil");

                        try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x21 });
                        try writeUleb(code, self.a, idx_slot);

                        try code.appendSlice(self.a, &.{ 0x02, 0x40, 0x03, 0x40 });
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, idx_slot);
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, arr_slot);
                        try code.appendSlice(self.a, &.{ 0xA7, 0x29, 0x03, 0x00, 0x59, 0x0D, 0x01 }); // idx >= len -> break

                        // var_slot = mem64[arr_slot + 8 + (idx_slot << 3)]
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, arr_slot);
                        try code.append(self.a, 0xA7);
                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, idx_slot);
                        try code.appendSlice(self.a, &.{ 0xA7, 0x41, 3, 0x74, 0x6A, 0x29, 0x03, 0x08, 0x21 });
                        try writeUleb(code, self.a, var_slot);

                        try code.appendSlice(self.a, &.{ 0x02, 0x40 });
                        const prev_brk = self.loop_break_depth;
                        const prev_cnt = self.loop_cont_depth;
                        const saved_scope = self.scope_len;
                        defer self.scope_len = saved_scope;
                        try self.bindScope(fe.var_name, var_slot, ns.ty);

                        self.label_depth += 3;
                        self.loop_break_depth = self.label_depth - 2;
                        self.loop_cont_depth = self.label_depth;

                        try self.emitExpr(code, fe.body, false);

                        self.label_depth -= 3;
                        self.loop_break_depth = prev_brk;
                        self.loop_cont_depth = prev_cnt;
                        try code.append(self.a, 0x0B);

                        try code.append(self.a, 0x20);
                        try writeUleb(code, self.a, idx_slot);
                        try code.appendSlice(self.a, &.{ 0x42, 0x01, 0x7C, 0x21 });
                        try writeUleb(code, self.a, idx_slot);

                        try code.appendSlice(self.a, &.{ 0x0C, 0x00, 0x0B, 0x0B });
                    },
                }
                if (want_val) {
                    try code.appendSlice(self.a, &.{ 0x42, 0x00 });
                }
            },
            .block => |b| {
                const saved_scope = self.scope_len;
                defer self.scope_len = saved_scope;
                for (self.tree.extraSlice(b.stmts)) |stmt| {
                    try self.emitStmt(code, stmt);
                }
                if (b.tail) |t| {
                    try self.emitExpr(code, t, want_val);
                } else if (want_val) {
                    try code.appendSlice(self.a, &.{ 0x42, 0 });
                }
            },
            else => return error.UnsupportedNode,
        }
    }

    fn emitStmt(self: *WasmEmitter, code: *std.ArrayListUnmanaged(u8), node_idx: u32) EmitError!void {
        const n = self.tree.node(node_idx);
        switch (n) {
            .var_decl, .const_decl => |vd| {
                const ns = self.getNodeSlot(node_idx) orelse return error.UnknownIdentifier;
                if (vd.value) |val_node| {
                    try self.emitExpr(code, val_node, true);
                    try code.append(self.a, 0x21); // local.set
                    try writeUleb(code, self.a, ns.slot);
                } else {
                    try code.appendSlice(self.a, &.{ 0x42, 0x00, 0x21 }); // local.set = 0 (nil)
                    try writeUleb(code, self.a, ns.slot);
                }
                try self.bindScope(vd.name, ns.slot, ns.ty);
            },
            .return_stmt => |ret_opt| {
                if (ret_opt) |r| {
                    try self.emitExpr(code, r, true);
                }
                try code.append(self.a, 0x0F); // return
            },
            .break_stmt => {
                const brk = self.loop_break_depth orelse return error.UnsupportedNode;
                const rel = self.label_depth - brk;
                try code.append(self.a, 0x0C);
                try writeUleb(code, self.a, rel);
            },
            .continue_stmt => {
                const cnt = self.loop_cont_depth orelse return error.UnsupportedNode;
                const rel = self.label_depth - cnt;
                try code.append(self.a, 0x0C);
                try writeUleb(code, self.a, rel);
            },
            .expr_stmt => |inner| {
                try self.emitExpr(code, inner, false);
            },
            .if_expr, .while_expr, .for_expr, .block, .assignment, .compound_assignment, .call_expr => {
                try self.emitExpr(code, node_idx, false);
            },
            else => return error.UnsupportedNode,
        }
    }

    pub fn emitModule(self: *WasmEmitter, root: u32) EmitError![]u8 {
        const items = self.tree.extraSlice(self.tree.node(root).source_file);

        // Pass 0a: Register all top-level struct names
        for (items) |item_idx| {
            switch (self.tree.node(item_idx)) {
                .struct_decl => |sd| {
                    if (sd.generics.len != 0) return error.UnsupportedNode;
                    const fslice = self.tree.extraSlice(sd.fields);
                    if (fslice.len > 16) return error.UnsupportedNode;
                    try self.structs.append(self.a, .{
                        .name = sd.name,
                        .decl_node = item_idx,
                        .field_count = @intCast(fslice.len),
                    });
                },
                .type_alias => |ta| try self.aliases.put(self.a, ta.name, ta.target),
                else => {},
            }
        }

        // Pass 0b: Resolve field types for all registered structs
        for (self.structs.items) |*sinfo| {
            const sd = self.tree.node(sinfo.decl_node).struct_decl;
            const fslice = self.tree.extraSlice(sd.fields);
            for (fslice, 0..) |f_idx, fi| {
                const fd = self.tree.node(f_idx).field_decl;
                sinfo.fields[fi] = .{
                    .name = fd.name,
                    .ty = try self.checkTypeNode(fd.type_node),
                };
            }
        }

        // Pass 1: Collect user functions (starting at Wasm func index 6)
        var next_wasm_idx: u32 = 6;
        var has_main = false;
        for (items) |item_idx| {
            switch (self.tree.node(item_idx)) {
                .struct_decl, .type_alias => {},
                .fn_decl => |fd| {
                    if (fd.generics.len != 0) return error.UnsupportedNode;
                    const params = self.tree.extraSlice(fd.params);
                    if (params.len > 16) return error.UnsupportedNode;
                    var sig = FnSig{
                        .name = fd.name,
                        .wasm_idx = next_wasm_idx,
                        .param_count = @intCast(params.len),
                        .ret_type = ValType.VOID,
                        .decl_node = item_idx,
                    };
                    for (params, 0..) |p_idx, pi| {
                        const p = self.tree.node(p_idx).param;
                        const tn = p.type_node orelse return error.UnsupportedType;
                        sig.param_types[pi] = try self.checkTypeNode(tn);
                    }
                    if (fd.ret) |ret_tn| {
                        sig.ret_type = try self.checkTypeNode(ret_tn);
                    }
                    if (std.mem.eql(u8, fd.name, "main")) has_main = true;
                    try self.fns.append(self.a, sig);
                    next_wasm_idx += 1;
                },
                else => return error.UnsupportedNode,
            }
        }
        if (!has_main) return error.UnsupportedNode;
        self.print_idx = @intCast(6 + self.fns.items.len);

        // First pass over functions: infer unannotated return kinds (`fn tail() { 5 }`)
        for (self.fns.items) |*f| {
            self.node_slots.clearRetainingCapacity();
            self.local_count = 0;
            self.scope_len = 0;
            const fd = self.tree.node(f.decl_node).fn_decl;
            const params = self.tree.extraSlice(fd.params);
            for (params, 0..) |p_idx, pi| {
                const p = self.tree.node(p_idx).param;
                const slot = try self.allocNodeSlot(p_idx, f.param_types[pi]);
                try self.bindScope(p.name, slot, f.param_types[pi]);
            }
            var inferred_ret: ValType = ValType.VOID;
            try self.collectLocals(fd.body, &inferred_ret);
            if (!std.mem.eql(u8, f.name, "main") and f.ret_type.kind == .void_) {
                if (inferred_ret.kind != .void_) {
                    f.ret_type = inferred_ret;
                } else {
                    const b = self.tree.node(fd.body).block;
                    if (b.tail) |t| {
                        self.scope_len = 0;
                        for (params, 0..) |p_idx, pi| {
                            const p = self.tree.node(p_idx).param;
                            const ns = self.getNodeSlot(p_idx).?;
                            try self.bindScope(p.name, ns.slot, f.param_types[pi]);
                        }
                        for (self.tree.extraSlice(b.stmts)) |stmt| {
                            switch (self.tree.node(stmt)) {
                                .var_decl, .const_decl => |vd| {
                                    const ns = self.getNodeSlot(stmt).?;
                                    try self.bindScope(vd.name, ns.slot, ns.ty);
                                },
                                else => {},
                            }
                        }
                        const tk = try self.exprType(t);
                        if (tk.kind != .void_) f.ret_type = tk;
                    }
                }
            }
        }

        // Build Type Section (id = 1)
        var type_sec: std.ArrayListUnmanaged(u8) = .empty;
        try writeUleb(&type_sec, self.a, @intCast(5 + self.fns.items.len));
        try type_sec.appendSlice(self.a, &.{ 0x60, 2, 0x7F, 0x7F, 1, 0x7F }); // type 0
        try type_sec.appendSlice(self.a, &.{ 0x60, 1, 0x7E, 0 }); // type 1
        try type_sec.appendSlice(self.a, &.{ 0x60, 2, 0x7E, 0x7E, 1, 0x7E }); // type 2
        for (self.fns.items) |f| {
            try type_sec.append(self.a, 0x60);
            try writeUleb(&type_sec, self.a, f.param_count);
            for (0..f.param_count) |_| try type_sec.append(self.a, 0x7E);
            if (f.ret_type.kind != .void_) {
                try type_sec.appendSlice(self.a, &.{ 1, 0x7E });
            } else {
                try type_sec.append(self.a, 0);
            }
        }
        try type_sec.appendSlice(self.a, &.{ 0x60, 4, 0x7F, 0x7F, 0x7F, 0x7F, 1, 0x7F }); // fd_write
        try type_sec.appendSlice(self.a, &.{ 0x60, 1, 0x7F, 0 }); // proc_exit

        // Build Import Section (id = 2): func 0 = fd_write, func 1 = proc_exit
        var import_sec: std.ArrayListUnmanaged(u8) = .empty;
        try writeUleb(&import_sec, self.a, 2);
        try writeUleb(&import_sec, self.a, 22);
        try import_sec.appendSlice(self.a, "wasi_snapshot_preview1");
        try writeUleb(&import_sec, self.a, 8);
        try import_sec.appendSlice(self.a, "fd_write");
        try import_sec.append(self.a, 0x00);
        try writeUleb(&import_sec, self.a, @intCast(3 + self.fns.items.len));
        try writeUleb(&import_sec, self.a, 22);
        try import_sec.appendSlice(self.a, "wasi_snapshot_preview1");
        try writeUleb(&import_sec, self.a, 9);
        try import_sec.appendSlice(self.a, "proc_exit");
        try import_sec.append(self.a, 0x00);
        try writeUleb(&import_sec, self.a, @intCast(4 + self.fns.items.len));

        // Build Function Section (id = 3): 4 helpers + user functions
        var func_sec: std.ArrayListUnmanaged(u8) = .empty;
        try writeUleb(&func_sec, self.a, @intCast(5 + self.fns.items.len));
        try writeUleb(&func_sec, self.a, 1); // __write_i64
        try writeUleb(&func_sec, self.a, 1); // __write_str
        try writeUleb(&func_sec, self.a, 2); // __str_concat
        try writeUleb(&func_sec, self.a, 2); // __str_eq
        for (0..self.fns.items.len) |i| {
            try writeUleb(&func_sec, self.a, @intCast(3 + i));
        }
        try writeUleb(&func_sec, self.a, 0); // __print

        // Build Memory Section (id = 5): min 1 page, grows on demand
        var mem_sec: std.ArrayListUnmanaged(u8) = .empty;
        try mem_sec.appendSlice(self.a, &.{ 1, 0x00, 1 }); // min 1, no max

        // Build Export Section (id = 7): export "memory" + "_start" (= main)
        var export_sec: std.ArrayListUnmanaged(u8) = .empty;
        var export_count: u32 = 1;
        for (self.fns.items) |f| {
            if (std.mem.eql(u8, f.name, "main")) export_count += 1;
        }
        try writeUleb(&export_sec, self.a, export_count);
        try writeUleb(&export_sec, self.a, 6);
        try export_sec.appendSlice(self.a, "memory");
        try export_sec.appendSlice(self.a, &.{ 0x02, 0x00 });
        for (self.fns.items) |f| {
            if (std.mem.eql(u8, f.name, "main")) {
                // WASI command entry `_start: () -> ()`.
                if (f.param_count != 0 or f.ret_type.kind != .void_) return error.UnsupportedNode;
                try writeUleb(&export_sec, self.a, 6);
                try export_sec.appendSlice(self.a, "_start");
                try export_sec.append(self.a, 0x00);
                try writeUleb(&export_sec, self.a, f.wasm_idx);
            }
        }

        // Build Code Section (id = 10)
        var code_sec: std.ArrayListUnmanaged(u8) = .empty;
        try writeUleb(&code_sec, self.a, @intCast(5 + self.fns.items.len));

        var h1: std.ArrayListUnmanaged(u8) = .empty;
        try self.emitWriteI64Helper(&h1);
        try writeUleb(&code_sec, self.a, @intCast(h1.items.len));
        try code_sec.appendSlice(self.a, h1.items);

        var h2: std.ArrayListUnmanaged(u8) = .empty;
        try self.emitWriteStrHelper(&h2);
        try writeUleb(&code_sec, self.a, @intCast(h2.items.len));
        try code_sec.appendSlice(self.a, h2.items);

        var h3: std.ArrayListUnmanaged(u8) = .empty;
        try self.emitStrConcatHelper(&h3);
        try writeUleb(&code_sec, self.a, @intCast(h3.items.len));
        try code_sec.appendSlice(self.a, h3.items);

        var h4: std.ArrayListUnmanaged(u8) = .empty;
        try self.emitStrEqHelper(&h4);
        try writeUleb(&code_sec, self.a, @intCast(h4.items.len));
        try code_sec.appendSlice(self.a, h4.items);

        for (self.fns.items) |f| {
            self.node_slots.clearRetainingCapacity();
            self.local_count = 0;
            self.scope_len = 0;
            self.label_depth = 0;
            self.loop_break_depth = null;
            self.loop_cont_depth = null;

            const fd = self.tree.node(f.decl_node).fn_decl;
            const params = self.tree.extraSlice(fd.params);
            for (params, 0..) |p_idx, pi| {
                const p = self.tree.node(p_idx).param;
                const slot = try self.allocNodeSlot(p_idx, f.param_types[pi]);
                try self.bindScope(p.name, slot, f.param_types[pi]);
            }
            self.param_count = self.local_count;
            var dummy_ret: ValType = ValType.VOID;
            try self.collectLocals(fd.body, &dummy_ret);
            self.scratch_base = self.local_count;
            self.local_count += 10;
            const extra_locals = self.local_count - self.param_count;

            // Reset scope to function parameters before emitting body instructions
            self.scope_len = 0;
            for (params, 0..) |p_idx, pi| {
                const p = self.tree.node(p_idx).param;
                const ns = self.getNodeSlot(p_idx).?;
                try self.bindScope(p.name, ns.slot, f.param_types[pi]);
            }

            var fn_instructions: std.ArrayListUnmanaged(u8) = .empty;
            if (extra_locals == 0) {
                try writeUleb(&fn_instructions, self.a, 0);
            } else {
                try writeUleb(&fn_instructions, self.a, 1);
                try writeUleb(&fn_instructions, self.a, extra_locals);
                try fn_instructions.append(self.a, 0x7E); // i64
            }

            try self.emitExpr(&fn_instructions, fd.body, f.ret_type.kind != .void_);
            try fn_instructions.append(self.a, 0x0B);

            try writeUleb(&code_sec, self.a, @intCast(fn_instructions.items.len));
            try code_sec.appendSlice(self.a, fn_instructions.items);
        }

        var hp: std.ArrayListUnmanaged(u8) = .empty;
        try self.emitPrintHelper(&hp);
        try writeUleb(&code_sec, self.a, @intCast(hp.items.len));
        try code_sec.appendSlice(self.a, hp.items);

        // Build Global Section (id = 6): global 0 = mutable i32 `$heap_ptr` initialized to 32768
        var global_sec: std.ArrayListUnmanaged(u8) = .empty;
        try writeUleb(&global_sec, self.a, 3);
        try global_sec.appendSlice(self.a, &.{ 0x7F, 0x01, 0x41 });
        try writeSleb(&global_sec, self.a, 32768);
        try global_sec.append(self.a, 0x0B);
        try global_sec.appendSlice(self.a, &.{ 0x7F, 0x01, 0x41, 1, 0x0B }); // global 1 = $out_fd (1 = stdout)
        try global_sec.appendSlice(self.a, &.{ 0x7F, 0x01, 0x41, 1, 0x0B }); // global 2 = $depth (main = frame 1)

        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.appendSlice(self.a, &.{ 0x00, 0x61, 0x73, 0x6D, 0x01, 0x00, 0x00, 0x00 });
        try writeSection(&out, self.a, 1, type_sec.items);
        try writeSection(&out, self.a, 2, import_sec.items);
        try writeSection(&out, self.a, 3, func_sec.items);
        try writeSection(&out, self.a, 5, mem_sec.items);
        try writeSection(&out, self.a, 6, global_sec.items);
        try writeSection(&out, self.a, 7, export_sec.items);
        try writeSection(&out, self.a, 10, code_sec.items);

        if (self.data_buf.items.len > 0) {
            var data_sec: std.ArrayListUnmanaged(u8) = .empty;
            try writeUleb(&data_sec, self.a, 1);
            try data_sec.append(self.a, 0x00);
            try data_sec.append(self.a, 0x41);
            try writeSleb(&data_sec, self.a, @intCast(self.data_base));
            try data_sec.append(self.a, 0x0B);
            try writeUleb(&data_sec, self.a, @intCast(self.data_buf.items.len));
            try data_sec.appendSlice(self.a, self.data_buf.items);
            try writeSection(&out, self.a, 11, data_sec.items);
        }

        return out.items;
    }
};
