//! Deterministic, bounded, zero-recursion evaluator for the Go text/template
//! subset used by Docker, Kind, Testcontainers and CI tooling over JSON values.
const std = @import("std");
const mem = std.mem;
const json = std.json;
const Bytes = []const u8;

const max_nodes: usize = 256;
const max_exprs: usize = 256;
const max_depth: usize = 16;
const max_vars: usize = 8;
const max_args: usize = 8;
const max_fields: usize = 8;
const max_output_bytes: usize = 4 * 1024 * 1024;
const max_eval_steps: usize = 100_000;

comptime {
    std.debug.assert(max_depth >= 4);
    std.debug.assert(max_nodes >= 64);
    std.debug.assert(max_exprs >= max_nodes);
}

pub const Context = struct {
    root: json.Value,
    labels: ?json.ObjectMap = null,
};

const Expr = union(enum) {
    dot,
    root,
    variable: Bytes,
    str: Bytes,
    int: i64,
    boolean: bool,
    field: struct { base: u16, name: Bytes },
    label_method: Bytes,
    call: struct { func: Func, args: []const u16 },
};

const Func = enum { json, index, printf, len, eq, ne, not, @"and", @"or" };

const Node = union(enum) {
    text: Bytes,
    emit: u16,
    if_node: struct { cond: u16, else_pc: u16, end_pc: u16 },
    with_node: struct { expr: u16, else_pc: u16, end_pc: u16 },
    range_node: struct {
        expr: u16,
        key_var: ?Bytes,
        val_var: ?Bytes,
        else_pc: u16,
        end_pc: u16,
    },
    else_jump: u16,
    end_node: void,
};

const OpenBlock = struct {
    pc: u16,
    else_pc: ?u16 = null,
    kind: enum { if_blk, with_blk, range_blk },
};

pub const Program = struct {
    nodes: []const Node,
    exprs: []const Expr,
};

const VarBinding = struct {
    name: Bytes,
    value: json.Value,
};

const Frame = struct {
    kind: enum { if_blk, with_blk, range_blk },
    saved_dot: json.Value,
    saved_vars_len: u8,
    end_pc: u16,
    loop_pc: u16 = 0,
    iter_val: json.Value = .null,
    iter_idx: usize = 0,
    key_var: ?Bytes = null,
    val_var: ?Bytes = null,
    entered_else: bool = false,
};

pub fn isTemplate(raw: Bytes) bool {
    std.debug.assert(raw.len <= max_output_bytes);
    const has_open = mem.find(u8, raw, "{{") != null;
    if (has_open) {
        std.debug.assert(raw.len >= 2);
    } else {
        std.debug.assert(mem.find(u8, raw, "{{") == null);
    }
    return has_open;
}

pub fn expandEscapes(arena: mem.Allocator, raw: Bytes) !Bytes {
    std.debug.assert(raw.len <= max_output_bytes);
    var out = std.Io.Writer.Allocating.init(arena);
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '\\' and i + 1 < raw.len) {
            if (raw[i + 1] == 't') {
                try out.writer.writeByte('\t');
                i += 1;
                continue;
            }
            if (raw[i + 1] == 'n') {
                try out.writer.writeByte('\n');
                i += 1;
                continue;
            }
        }
        try out.writer.writeByte(raw[i]);
    }
    std.debug.assert(out.written().len <= raw.len);
    return out.written();
}

pub fn render(arena: mem.Allocator, tmpl: Bytes, ctx: Context) !Bytes {
    std.debug.assert(tmpl.len <= max_output_bytes);
    const prog = try compile(arena, tmpl);
    var out = std.Io.Writer.Allocating.init(arena);
    try eval(arena, prog, ctx, &out.writer);
    std.debug.assert(out.written().len <= max_output_bytes);
    return out.written();
}

pub fn validate(arena: mem.Allocator, tmpl: Bytes) !void {
    std.debug.assert(tmpl.len <= max_output_bytes);
    const prog = try compile(arena, tmpl);
    std.debug.assert(prog.nodes.len <= max_nodes);
}

pub fn usesField(arena: mem.Allocator, tmpl: Bytes, name: Bytes) bool {
    std.debug.assert(name.len > 0);
    std.debug.assert(tmpl.len <= max_output_bytes);
    const prog = compile(arena, tmpl) catch return false;
    for (prog.exprs) |e| {
        switch (e) {
            .label_method => if (mem.eql(u8, name, "Labels")) return true,
            .field => |f| if (mem.eql(u8, f.name, name)) return true,
            else => {},
        }
    }
    return false;
}

fn isDelim(c: u8) bool {
    const delims = " \t\r\n().,\"'`";
    std.debug.assert(delims.len == 11);
    const matched = mem.findScalar(u8, delims, c) != null;
    if (c == ' ') std.debug.assert(matched);
    return matched;
}

const Lexer = struct {
    src: Bytes,
    pos: usize = 0,

    fn skipWs(self: *Lexer) void {
        std.debug.assert(self.pos <= self.src.len);
        while (self.pos < self.src.len) : (self.pos += 1) {
            const c = self.src[self.pos];
            if (c != ' ' and c != '\t' and c != '\r' and c != '\n') break;
        }
        std.debug.assert(self.pos <= self.src.len);
    }

    fn peek(self: *Lexer) ?u8 {
        self.skipWs();
        std.debug.assert(self.pos <= self.src.len);
        if (self.pos >= self.src.len) return null;
        return self.src[self.pos];
    }

    fn readWord(self: *Lexer) Bytes {
        self.skipWs();
        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            if (isDelim(self.src[self.pos])) break;
        }
        std.debug.assert(self.pos >= start);
        return self.src[start..self.pos];
    }

    fn readString(self: *Lexer, arena: mem.Allocator, quote: u8) !Bytes {
        std.debug.assert(self.pos < self.src.len);
        std.debug.assert(self.src[self.pos] == quote);
        self.pos += 1;
        if (quote != '"') {
            const start = self.pos;
            while (self.pos < self.src.len and self.src[self.pos] != quote) : (self.pos += 1) {}
            if (self.pos >= self.src.len) return error.InvalidFormat;
            const out = self.src[start..self.pos];
            self.pos += 1;
            return out;
        }
        return self.readDoubleQuoted(arena);
    }

    fn readDoubleQuoted(self: *Lexer, arena: mem.Allocator) !Bytes {
        std.debug.assert(self.pos <= self.src.len);
        std.debug.assert(self.src.len <= max_output_bytes);
        var out: std.ArrayList(u8) = .empty;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            self.pos += 1;
            if (c == '"') return out.items;
            if (c == '\\') {
                if (self.pos >= self.src.len) return error.InvalidFormat;
                const esc = self.src[self.pos];
                self.pos += 1;
                const mapped: u8 = switch (esc) {
                    't' => '\t',
                    'n' => '\n',
                    'r' => '\r',
                    '"' => '"',
                    '\\' => '\\',
                    else => return error.InvalidFormat,
                };
                try out.append(arena, mapped);
            } else {
                try out.append(arena, c);
            }
        }
        std.debug.assert(self.pos == self.src.len);
        return error.InvalidFormat;
    }
};

const ArgFrame = struct {
    func: Func,
    args: [max_args]u16 = undefined,
    argc: u8 = 0,
    paren: bool = false,
};

const Compiler = struct {
    arena: mem.Allocator,
    exprs: std.ArrayList(Expr) = .empty,

    fn pushExpr(self: *Compiler, e: Expr) !u16 {
        std.debug.assert(self.exprs.items.len <= max_exprs);
        if (self.exprs.items.len >= max_exprs) return error.InvalidFormat;
        const id: u16 = @intCast(self.exprs.items.len);
        try self.exprs.append(self.arena, e);
        std.debug.assert(id < self.exprs.items.len);
        return id;
    }

    fn parseFieldChain(self: *Compiler, lex: *Lexer, base_in: u16) !u16 {
        std.debug.assert(base_in < self.exprs.items.len);
        var base = base_in;
        var count: usize = 0;
        while (lex.pos < lex.src.len and lex.src[lex.pos] == '.') {
            if (count >= max_fields) return error.InvalidFormat;
            lex.pos += 1;
            const name = lex.readWord();
            if (name.len == 0) return error.InvalidFormat;
            if (mem.eql(u8, name, "Label")) {
                if (lex.peek()) |q| {
                    if (q == '"' or q == '\'') {
                        const key = try lex.readString(self.arena, q);
                        base = try self.pushExpr(.{ .label_method = key });
                        break;
                    }
                }
            }
            base = try self.pushExpr(.{ .field = .{ .base = base, .name = name } });
            count += 1;
        }
        std.debug.assert(base < self.exprs.items.len);
        return base;
    }

    fn parseDotAtom(self: *Compiler, lex: *Lexer) !u16 {
        std.debug.assert(lex.src[lex.pos] == '.');
        lex.pos += 1;
        if (lex.pos < lex.src.len and isIdentChar(lex.src[lex.pos])) {
            const first = lex.readWord();
            if (mem.eql(u8, first, "Label")) {
                const q = lex.peek() orelse return error.InvalidFormat;
                if (q != '"' and q != '\'') return error.InvalidFormat;
                const key = try lex.readString(self.arena, q);
                return self.pushExpr(.{ .label_method = key });
            }
            const root_dot = try self.pushExpr(.dot);
            const f0 = try self.pushExpr(.{ .field = .{ .base = root_dot, .name = first } });
            const chained = try self.parseFieldChain(lex, f0);
            std.debug.assert(chained < self.exprs.items.len);
            return chained;
        }
        return self.pushExpr(.dot);
    }

    fn finishCallFrame(self: *Compiler, frame: ArgFrame) !u16 {
        std.debug.assert(frame.argc <= max_args);
        const args_copy = try self.arena.dupe(u16, frame.args[0..frame.argc]);
        const id = try self.pushExpr(.{ .call = .{ .func = frame.func, .args = args_copy } });
        std.debug.assert(id < self.exprs.items.len);
        return id;
    }

    fn parseAtom(self: *Compiler, lex: *Lexer, ch: u8) !?u16 {
        std.debug.assert(lex.pos < lex.src.len);
        if (ch == '"' or ch == '\'' or ch == '`') {
            return try self.pushExpr(.{ .str = try lex.readString(self.arena, ch) });
        }
        if (ch == '.') return try self.parseDotAtom(lex);
        if (ch == '$') {
            lex.pos += 1;
            const name = lex.readWord();
            const base = if (name.len == 0)
                try self.pushExpr(.root)
            else
                try self.pushExpr(.{ .variable = name });
            return try self.parseFieldChain(lex, base);
        }
        const word = lex.readWord();
        std.debug.assert(word.len <= lex.src.len);
        std.debug.assert(lex.pos <= lex.src.len);
        if (word.len == 0) return error.InvalidFormat;
        if (std.meta.stringToEnum(Func, word) != null) return null;
        if (mem.eql(u8, word, "true")) return try self.pushExpr(.{ .boolean = true });
        if (mem.eql(u8, word, "false")) return try self.pushExpr(.{ .boolean = false });
        if (std.fmt.parseInt(i64, word, 10)) |num| {
            return try self.pushExpr(.{ .int = num });
        } else |_| {
            return error.InvalidFormat;
        }
    }

    fn parseExpr(self: *Compiler, lex: *Lexer) !u16 {
        std.debug.assert(lex.src.len > 0);
        var stack: [max_depth]ArgFrame = undefined;
        var depth: usize = 0;
        var pending_paren = false;
        while (true) {
            const ch = lex.peek() orelse return error.InvalidFormat;
            var val: u16 = undefined;
            if (ch == '(') {
                if (depth >= max_depth) return error.InvalidFormat;
                lex.pos += 1;
                pending_paren = true;
                continue;
            }
            if (ch == ')') {
                if (depth == 0 or !stack[depth - 1].paren) return error.InvalidFormat;
                lex.pos += 1;
                depth -= 1;
                const call_id = try self.finishCallFrame(stack[depth]);
                val = try self.parseFieldChain(lex, call_id);
            } else {
                const saved = lex.pos;
                if (try self.parseAtom(lex, ch)) |atom| {
                    val = atom;
                } else {
                    lex.pos = saved;
                    const func = std.meta.stringToEnum(Func, lex.readWord()).?;
                    if (depth >= max_depth) return error.InvalidFormat;
                    stack[depth] = .{ .func = func, .paren = pending_paren };
                    depth += 1;
                    pending_paren = false;
                    continue;
                }
            }
            if (pending_paren) return error.InvalidFormat;
            val = try self.reduceStack(lex, &stack, &depth, val);
            if (depth == 0) {
                std.debug.assert(val < self.exprs.items.len);
                return val;
            }
        }
    }

    fn reduceStack(
        self: *Compiler,
        lex: *Lexer,
        stack: *[max_depth]ArgFrame,
        depth: *usize,
        val_in: u16,
    ) !u16 {
        std.debug.assert(val_in < self.exprs.items.len);
        var val = val_in;
        while (depth.* > 0) {
            const top = &stack[depth.* - 1];
            if (top.argc >= max_args) return error.InvalidFormat;
            top.args[top.argc] = val;
            top.argc += 1;
            if (top.paren) {
                const nxt = lex.peek() orelse return error.InvalidFormat;
                if (nxt == ')') {
                    lex.pos += 1;
                    const finished = top.*;
                    depth.* -= 1;
                    const call_id = try self.finishCallFrame(finished);
                    val = try self.parseFieldChain(lex, call_id);
                    continue;
                }
                break;
            }
            if (lex.peek() == null) {
                const finished = top.*;
                depth.* -= 1;
                val = try self.finishCallFrame(finished);
                continue;
            }
            break;
        }
        std.debug.assert(depth.* <= max_depth);
        return val;
    }
};

fn isIdentChar(c: u8) bool {
    const is_alpha = std.ascii.isAlphanumeric(c);
    std.debug.assert(c != 0 or !is_alpha);
    return is_alpha or c == '_';
}

fn pushNode(arena: mem.Allocator, nodes: *std.ArrayList(Node), node: Node) !u16 {
    std.debug.assert(nodes.items.len <= max_nodes);
    if (nodes.items.len >= max_nodes) return error.InvalidFormat;
    const pc: u16 = @intCast(nodes.items.len);
    try nodes.append(arena, node);
    std.debug.assert(pc < nodes.items.len);
    return pc;
}

fn closeBlock(
    arena: mem.Allocator,
    nodes: *std.ArrayList(Node),
    blocks: *[max_depth]OpenBlock,
    bdepth: *usize,
    lex: *Lexer,
) !void {
    std.debug.assert(bdepth.* <= max_depth);
    std.debug.assert(nodes.items.len <= max_nodes);
    if (bdepth.* == 0 or lex.peek() != null) return error.InvalidFormat;
    bdepth.* -= 1;
    const blk = blocks[bdepth.*];
    const end_pc: u16 = @intCast(nodes.items.len);
    switch (nodes.items[blk.pc]) {
        .if_node => |*n| {
            n.end_pc = end_pc;
            if (blk.else_pc == null) n.else_pc = end_pc;
        },
        .with_node => |*n| {
            n.end_pc = end_pc;
            if (blk.else_pc == null) n.else_pc = end_pc;
        },
        .range_node => |*n| {
            n.end_pc = end_pc;
            if (blk.else_pc == null) n.else_pc = end_pc;
        },
        else => return error.InvalidFormat,
    }
    if (blk.else_pc) |epc| nodes.items[epc].else_jump = end_pc;
    _ = try pushNode(arena, nodes, .end_node);
}

fn openElse(
    arena: mem.Allocator,
    nodes: *std.ArrayList(Node),
    blocks: *[max_depth]OpenBlock,
    bdepth: usize,
    lex: *Lexer,
) !void {
    std.debug.assert(bdepth <= max_depth);
    std.debug.assert(nodes.items.len <= max_nodes);
    if (bdepth == 0 or blocks[bdepth - 1].else_pc != null or lex.peek() != null) {
        return error.InvalidFormat;
    }
    const else_pc: u16 = @intCast(nodes.items.len);
    blocks[bdepth - 1].else_pc = else_pc;
    switch (nodes.items[blocks[bdepth - 1].pc]) {
        .if_node => |*n| n.else_pc = else_pc + 1,
        .with_node => |*n| n.else_pc = else_pc + 1,
        .range_node => |*n| n.else_pc = else_pc + 1,
        else => return error.InvalidFormat,
    }
    _ = try pushNode(arena, nodes, .{ .else_jump = 0 });
}

fn openRange(
    arena: mem.Allocator,
    comp: *Compiler,
    nodes: *std.ArrayList(Node),
    blocks: *[max_depth]OpenBlock,
    bdepth: *usize,
    lex: *Lexer,
) !void {
    std.debug.assert(bdepth.* <= max_depth);
    std.debug.assert(nodes.items.len <= max_nodes);
    if (bdepth.* >= max_depth) return error.InvalidFormat;
    var key_var: ?Bytes = null;
    var val_var: ?Bytes = null;
    const saved_pos = lex.pos;
    if (lex.peek() == '$') {
        lex.pos += 1;
        const first_var = lex.readWord();
        if (lex.peek() == ',') {
            lex.pos += 1;
            if (lex.peek() != '$') return error.InvalidFormat;
            lex.pos += 1;
            const second_var = lex.readWord();
            if (!mem.eql(u8, lex.readWord(), ":=")) return error.InvalidFormat;
            key_var = first_var;
            val_var = second_var;
        } else if (mem.eql(u8, lex.readWord(), ":=")) {
            val_var = first_var;
        } else {
            lex.pos = saved_pos;
        }
    }
    const expr_id = try comp.parseExpr(lex);
    const pc = try pushNode(arena, nodes, .{ .range_node = .{
        .expr = expr_id,
        .key_var = key_var,
        .val_var = val_var,
        .else_pc = 0,
        .end_pc = 0,
    } });
    blocks[bdepth.*] = .{ .pc = pc, .kind = .range_blk };
    bdepth.* += 1;
}

fn compileAction(
    arena: mem.Allocator,
    comp: *Compiler,
    nodes: *std.ArrayList(Node),
    blocks: *[max_depth]OpenBlock,
    bdepth: *usize,
    action: Bytes,
) !void {
    std.debug.assert(bdepth.* <= max_depth);
    std.debug.assert(nodes.items.len <= max_nodes);
    if (action.len == 0) return error.InvalidFormat;
    var lex = Lexer{ .src = action };
    const kw = lex.readWord();
    if (mem.eql(u8, kw, "end")) {
        return closeBlock(arena, nodes, blocks, bdepth, &lex);
    }
    if (mem.eql(u8, kw, "else")) {
        return openElse(arena, nodes, blocks, bdepth.*, &lex);
    }
    if (mem.eql(u8, kw, "if") or mem.eql(u8, kw, "with")) {
        if (bdepth.* >= max_depth) return error.InvalidFormat;
        const expr_id = try comp.parseExpr(&lex);
        const is_if = mem.eql(u8, kw, "if");
        const node: Node = if (is_if)
            .{ .if_node = .{ .cond = expr_id, .else_pc = 0, .end_pc = 0 } }
        else
            .{ .with_node = .{ .expr = expr_id, .else_pc = 0, .end_pc = 0 } };
        const pc = try pushNode(arena, nodes, node);
        blocks[bdepth.*] = .{ .pc = pc, .kind = if (is_if) .if_blk else .with_blk };
        bdepth.* += 1;
        return;
    }
    if (mem.eql(u8, kw, "range")) {
        return openRange(arena, comp, nodes, blocks, bdepth, &lex);
    }
    var full_lex = Lexer{ .src = action };
    const expr_id = try comp.parseExpr(&full_lex);
    _ = try pushNode(arena, nodes, .{ .emit = expr_id });
}

pub fn compile(arena: mem.Allocator, tmpl: Bytes) !Program {
    std.debug.assert(tmpl.len <= max_output_bytes);
    var nodes: std.ArrayList(Node) = .empty;
    var blocks: [max_depth]OpenBlock = undefined;
    var bdepth: usize = 0;
    var comp = Compiler{ .arena = arena };
    var rest = tmpl;
    var trim_next = false;

    while (rest.len > 0) {
        const open_idx = mem.find(u8, rest, "{{") orelse {
            if (mem.find(u8, rest, "}}") != null) return error.InvalidFormat;
            const tail = if (trim_next) mem.trimStart(u8, rest, " \t\r\n") else rest;
            if (tail.len > 0) _ = try pushNode(arena, &nodes, .{ .text = tail });
            break;
        };
        if (mem.find(u8, rest[0..open_idx], "}}") != null) return error.InvalidFormat;
        var lit = if (trim_next)
            mem.trimStart(u8, rest[0..open_idx], " \t\r\n")
        else
            rest[0..open_idx];
        const after_open = rest[open_idx + 2 ..];
        const trim_left = mem.startsWith(u8, after_open, "-");
        if (trim_left) lit = mem.trimEnd(u8, lit, " \t\r\n");
        if (lit.len > 0) _ = try pushNode(arena, &nodes, .{ .text = lit });
        const body_start = if (trim_left) after_open[1..] else after_open;
        const close_idx = mem.find(u8, body_start, "}}") orelse return error.InvalidFormat;
        var action = body_start[0..close_idx];
        trim_next = mem.endsWith(u8, action, "-");
        if (trim_next) action = action[0 .. action.len - 1];
        action = mem.trim(u8, action, " \t\r\n");
        rest = body_start[close_idx + 2 ..];
        try compileAction(arena, &comp, &nodes, &blocks, &bdepth, action);
    }
    if (bdepth != 0) return error.InvalidFormat;
    std.debug.assert(nodes.items.len <= max_nodes);
    return .{ .nodes = nodes.items, .exprs = comp.exprs.items };
}

fn isTruthy(v: json.Value) bool {
    const result = switch (v) {
        .null => false,
        .bool => |b| b,
        .integer => |n| n != 0,
        .float => |f| f != 0,
        .number_string => |s| !mem.eql(u8, s, "0"),
        .string => |s| s.len > 0,
        .array => |a| a.items.len > 0,
        .object => |o| o.count() > 0,
    };
    if (v == .null) std.debug.assert(!result);
    if (v == .bool and v.bool) std.debug.assert(result);
    return result;
}

fn valuesEqual(a: json.Value, b: json.Value) bool {
    if (a == .null and b == .null) return true;
    const eq = switch (a) {
        .null => b == .null,
        .bool => |x| b == .bool and b.bool == x,
        .integer => |x| b == .integer and b.integer == x,
        .string => |x| b == .string and mem.eql(u8, b.string, x),
        else => false,
    };
    if (eq) std.debug.assert(@backingInt(a) == @backingInt(b));
    return eq;
}

fn writeValue(writer: *std.Io.Writer, v: json.Value) !void {
    const prev_len = writer.buffered().len;
    switch (v) {
        .null => {},
        .bool => |b| try writer.writeAll(if (b) "true" else "false"),
        .integer => |n| try writer.print("{d}", .{n}),
        .float => |f| try writer.print("{d}", .{f}),
        .number_string => |s| try writer.writeAll(s),
        .string => |s| try writer.writeAll(s),
        else => try json.Stringify.value(v, .{}, writer),
    }
    if (v == .null) std.debug.assert(writer.buffered().len == prev_len);
    std.debug.assert(writer.buffered().len <= max_output_bytes);
}

fn lookupObject(obj: json.ObjectMap, name: Bytes) json.Value {
    std.debug.assert(name.len > 0);
    std.debug.assert(obj.count() <= std.math.maxInt(u32));
    if (obj.get(name)) |v| return v;
    if (mem.eql(u8, name, "HostIP")) {
        if (obj.get("HostIp")) |v| return v;
    } else if (mem.eql(u8, name, "HostIp")) {
        if (obj.get("HostIP")) |v| return v;
    }
    if (std.ascii.isUpper(name[0])) {
        const lower_first = std.ascii.toLower(name[0]);
        for (obj.keys(), obj.values()) |k, v| {
            if (k.len == name.len and k[0] == lower_first and mem.eql(u8, k[1..], name[1..])) {
                return v;
            }
        }
    }
    std.debug.assert(obj.get(name) == null);
    return .null;
}

fn evalIndex(target: json.Value, key: json.Value, aux_labels: ?json.ObjectMap) json.Value {
    if (key != .string and key != .integer) return .null;
    const out = switch (target) {
        .object => |obj| if (key == .string) obj.get(key.string) orelse .null else .null,
        .array => |arr| blk: {
            if (key != .integer or key.integer < 0) break :blk .null;
            const idx: usize = @intCast(key.integer);
            break :blk if (idx < arr.items.len) arr.items[idx] else .null;
        },
        .string => if (aux_labels != null and key == .string)
            aux_labels.?.get(key.string) orelse .null
        else
            .null,
        else => .null,
    };
    if (target == .null) std.debug.assert(out == .null);
    return out;
}

fn resolveVar(vars: []const VarBinding, name: Bytes) json.Value {
    std.debug.assert(name.len > 0);
    std.debug.assert(vars.len <= max_vars);
    var idx = vars.len;
    while (idx > 0) {
        idx -= 1;
        if (mem.eql(u8, vars[idx].name, name)) return vars[idx].value;
    }
    return .null;
}

fn pushPendingDeps(
    e: Expr,
    done: *const [max_exprs]bool,
    stack: *[max_exprs]u16,
    sp: *usize,
) !bool {
    std.debug.assert(sp.* <= max_exprs);
    var ready = true;
    switch (e) {
        .field => |f| if (!done[f.base]) {
            if (sp.* >= max_exprs) return error.InvalidFormat;
            stack[sp.*] = f.base;
            sp.* += 1;
            ready = false;
        },
        .call => |c| for (c.args) |arg| {
            if (!done[arg]) {
                if (sp.* >= max_exprs) return error.InvalidFormat;
                stack[sp.*] = arg;
                sp.* += 1;
                ready = false;
            }
        },
        else => {},
    }
    std.debug.assert(sp.* <= max_exprs);
    return ready;
}

fn evalExpr(
    arena: mem.Allocator,
    exprs: []const Expr,
    root_expr: u16,
    ctx: Context,
    dot: json.Value,
    vars: []const VarBinding,
) !json.Value {
    std.debug.assert(root_expr < exprs.len);
    std.debug.assert(exprs.len <= max_exprs);
    var vals: [max_exprs]json.Value = @splat(.null);
    var done: [max_exprs]bool = @splat(false);
    var stack: [max_exprs]u16 = undefined;
    var sp: usize = 0;
    stack[sp] = root_expr;
    sp += 1;

    while (sp > 0) {
        const id = stack[sp - 1];
        if (done[id]) {
            sp -= 1;
            continue;
        }
        const e = exprs[id];
        if (!try pushPendingDeps(e, &done, &stack, &sp)) continue;
        sp -= 1;
        done[id] = true;
        vals[id] = switch (e) {
            .dot => dot,
            .root => ctx.root,
            .variable => |name| resolveVar(vars, name),
            .str => |s| .{ .string = s },
            .int => |n| .{ .integer = n },
            .boolean => |b| .{ .bool = b },
            .label_method => |k| if (ctx.labels) |lm|
                lm.get(k) orelse .{ .string = "" }
            else
                .{ .string = "" },
            .field => |f| if (vals[f.base] == .object)
                lookupObject(vals[f.base].object, f.name)
            else
                .null,
            .call => |c| try evalFunc(arena, c.func, c.args, &vals, ctx.labels),
        };
    }
    std.debug.assert(done[root_expr]);
    return vals[root_expr];
}

fn evalPrintf(
    arena: mem.Allocator,
    args: []const u16,
    vals: *const [max_exprs]json.Value,
) !json.Value {
    std.debug.assert(args.len <= max_args);
    if (args.len == 0 or vals[args[0]] != .string) return error.InvalidFormat;
    const fmt = vals[args[0]].string;
    var out = std.Io.Writer.Allocating.init(arena);
    var arg_i: usize = 1;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try out.writer.writeByte(fmt[i]);
            continue;
        }
        i += 1;
        const spec = fmt[i];
        if (spec == '%') {
            try out.writer.writeByte('%');
            continue;
        }
        const v: json.Value = if (arg_i < args.len) vals[args[arg_i]] else .null;
        arg_i += 1;
        switch (spec) {
            's', 'v' => try writeValue(&out.writer, v),
            'd' => if (v == .integer)
                try out.writer.print("{d}", .{v.integer})
            else
                try writeValue(&out.writer, v),
            'q' => try json.Stringify.value(v, .{}, &out.writer),
            else => return error.InvalidFormat,
        }
    }
    std.debug.assert(out.written().len <= max_output_bytes);
    return .{ .string = out.written() };
}

fn evalFunc(
    arena: mem.Allocator,
    func: Func,
    args: []const u16,
    vals: *const [max_exprs]json.Value,
    aux_labels: ?json.ObjectMap,
) !json.Value {
    std.debug.assert(args.len <= max_args);
    for (args) |arg| std.debug.assert(arg < max_exprs);
    return switch (func) {
        .json => blk: {
            if (args.len != 1) return error.InvalidFormat;
            break :blk .{ .string = try json.Stringify.valueAlloc(arena, vals[args[0]], .{}) };
        },
        .index => blk: {
            if (args.len < 2) return error.InvalidFormat;
            var cur = vals[args[0]];
            for (args[1..]) |a| cur = evalIndex(cur, vals[a], aux_labels);
            break :blk cur;
        },
        .len => blk: {
            if (args.len != 1) return error.InvalidFormat;
            const n: i64 = switch (vals[args[0]]) {
                .string => |s| @intCast(s.len),
                .array => |a| @intCast(a.items.len),
                .object => |o| @intCast(o.count()),
                else => 0,
            };
            std.debug.assert(n >= 0);
            break :blk .{ .integer = n };
        },
        .eq => if (args.len == 2)
            .{ .bool = valuesEqual(vals[args[0]], vals[args[1]]) }
        else
            return error.InvalidFormat,
        .ne => if (args.len == 2)
            .{ .bool = !valuesEqual(vals[args[0]], vals[args[1]]) }
        else
            return error.InvalidFormat,
        .not => if (args.len == 1)
            .{ .bool = !isTruthy(vals[args[0]]) }
        else
            return error.InvalidFormat,
        .@"and" => if (args.len == 2)
            (if (isTruthy(vals[args[0]])) vals[args[1]] else vals[args[0]])
        else
            return error.InvalidFormat,
        .@"or" => if (args.len == 2)
            (if (isTruthy(vals[args[0]])) vals[args[0]] else vals[args[1]])
        else
            return error.InvalidFormat,
        .printf => evalPrintf(arena, args, vals),
    };
}

fn pushVar(vars: *[max_vars]VarBinding, vars_len: *u8, name: Bytes, value: json.Value) !void {
    std.debug.assert(name.len > 0);
    std.debug.assert(vars_len.* <= max_vars);
    if (vars_len.* >= max_vars) return error.InvalidFormat;
    vars[vars_len.*] = .{ .name = name, .value = value };
    vars_len.* += 1;
}

fn collectionLen(v: json.Value) usize {
    const n: usize = switch (v) {
        .array => |a| a.items.len,
        .object => |o| o.count(),
        else => 0,
    };
    if (v == .null) std.debug.assert(n == 0);
    return n;
}

fn bindRangeItem(
    v: json.Value,
    idx: usize,
    key_var: ?Bytes,
    val_var: ?Bytes,
    vars: *[max_vars]VarBinding,
    vars_len: *u8,
) !json.Value {
    std.debug.assert(idx < collectionLen(v));
    var item_k: json.Value = .null;
    var item_v: json.Value = .null;
    switch (v) {
        .array => |a| {
            item_k = .{ .integer = @intCast(idx) };
            item_v = a.items[idx];
        },
        .object => |o| {
            item_k = .{ .string = o.keys()[idx] };
            item_v = o.values()[idx];
        },
        else => unreachable,
    }
    if (key_var) |kn| try pushVar(vars, vars_len, kn, item_k);
    if (val_var) |vn| try pushVar(vars, vars_len, vn, item_v);
    std.debug.assert(vars_len.* <= max_vars);
    return item_v;
}

fn advanceRange(
    frames: *[max_depth]Frame,
    fdepth: usize,
    vars: *[max_vars]VarBinding,
    vars_len: *u8,
    dot: *json.Value,
) !?usize {
    std.debug.assert(fdepth <= max_depth);
    if (fdepth == 0) return null;
    const fr = &frames[fdepth - 1];
    if (fr.kind != .range_blk or fr.entered_else) return null;
    if (fr.iter_idx >= collectionLen(fr.iter_val)) return null;
    vars_len.* = fr.saved_vars_len;
    dot.* = try bindRangeItem(fr.iter_val, fr.iter_idx, fr.key_var, fr.val_var, vars, vars_len);
    fr.iter_idx += 1;
    std.debug.assert(fr.iter_idx <= collectionLen(fr.iter_val));
    return fr.loop_pc;
}

const EvalState = struct {
    dot: json.Value,
    vars: [max_vars]VarBinding = undefined,
    vars_len: u8 = 0,
    frames: [max_depth]Frame = undefined,
    fdepth: usize = 0,
    pc: usize = 0,

    fn enterOrElse(self: *EvalState, frame: Frame, cond_ok: bool, else_pc: u16) !void {
        std.debug.assert(self.fdepth <= max_depth);
        if (cond_ok) {
            if (self.fdepth >= max_depth) return error.InvalidFormat;
            self.frames[self.fdepth] = frame;
            self.fdepth += 1;
            self.pc += 1;
            return;
        }
        if (else_pc < frame.end_pc) {
            if (self.fdepth >= max_depth) return error.InvalidFormat;
            var ef = frame;
            ef.entered_else = true;
            ef.saved_dot = self.dot;
            self.frames[self.fdepth] = ef;
            self.fdepth += 1;
        }
        self.pc = else_pc;
    }
    fn nextRange(self: *EvalState) !?usize {
        std.debug.assert(self.fdepth <= max_depth);
        std.debug.assert(self.vars_len <= max_vars);
        return advanceRange(&self.frames, self.fdepth, &self.vars, &self.vars_len, &self.dot);
    }

    fn evalAt(
        self: *EvalState,
        arena: mem.Allocator,
        prog: Program,
        ctx: Context,
        eid: u16,
    ) !json.Value {
        std.debug.assert(eid < prog.exprs.len);
        std.debug.assert(self.vars_len <= max_vars);
        return evalExpr(arena, prog.exprs, eid, ctx, self.dot, self.vars[0..self.vars_len]);
    }

    fn stepRange(
        self: *EvalState,
        arena: mem.Allocator,
        prog: Program,
        ctx: Context,
        expr_id: u16,
        key_var: ?Bytes,
        val_var: ?Bytes,
        else_pc: u16,
        end_pc: u16,
    ) !void {
        std.debug.assert(else_pc <= end_pc);
        std.debug.assert(self.pc < end_pc);
        const v = try self.evalAt(arena, prog, ctx, expr_id);
        const ok = collectionLen(v) > 0;
        const fr: Frame = .{
            .kind = .range_blk,
            .saved_dot = self.dot,
            .saved_vars_len = self.vars_len,
            .end_pc = end_pc,
            .loop_pc = @intCast(self.pc + 1),
            .iter_val = v,
            .iter_idx = 1,
            .key_var = key_var,
            .val_var = val_var,
        };
        if (ok) {
            self.dot = try bindRangeItem(v, 0, key_var, val_var, &self.vars, &self.vars_len);
        }
        try self.enterOrElse(fr, ok, else_pc);
    }

    fn stepNode(
        self: *EvalState,
        arena: mem.Allocator,
        prog: Program,
        ctx: Context,
        w: *std.Io.Writer,
    ) !void {
        std.debug.assert(self.pc < prog.nodes.len);
        std.debug.assert(self.fdepth <= max_depth);
        switch (prog.nodes[self.pc]) {
            .text => |t| {
                try w.writeAll(t);
                self.pc += 1;
            },
            .emit => |eid| {
                try writeValue(w, try self.evalAt(arena, prog, ctx, eid));
                self.pc += 1;
            },
            .if_node => |n| {
                const v = try self.evalAt(arena, prog, ctx, n.cond);
                const fr: Frame = .{
                    .kind = .if_blk,
                    .saved_dot = self.dot,
                    .saved_vars_len = self.vars_len,
                    .end_pc = n.end_pc,
                };
                try self.enterOrElse(fr, isTruthy(v), n.else_pc);
            },
            .with_node => |n| {
                const v = try self.evalAt(arena, prog, ctx, n.expr);
                const fr: Frame = .{
                    .kind = .with_blk,
                    .saved_dot = self.dot,
                    .saved_vars_len = self.vars_len,
                    .end_pc = n.end_pc,
                };
                const ok = isTruthy(v);
                if (ok) self.dot = v;
                try self.enterOrElse(fr, ok, n.else_pc);
            },
            .range_node => |n| {
                try self.stepRange(
                    arena,
                    prog,
                    ctx,
                    n.expr,
                    n.key_var,
                    n.val_var,
                    n.else_pc,
                    n.end_pc,
                );
            },
            .else_jump => |target| self.pc = (try self.nextRange()) orelse target,
            .end_node => {
                if (try self.nextRange()) |lp| {
                    self.pc = lp;
                    return;
                }
                if (self.fdepth > 0) {
                    self.fdepth -= 1;
                    self.dot = self.frames[self.fdepth].saved_dot;
                    self.vars_len = self.frames[self.fdepth].saved_vars_len;
                }
                self.pc += 1;
            },
        }
    }
};

fn eval(arena: mem.Allocator, prog: Program, ctx: Context, writer: *std.Io.Writer) !void {
    std.debug.assert(prog.nodes.len <= max_nodes);
    std.debug.assert(prog.exprs.len <= max_exprs);
    var st = EvalState{ .dot = ctx.root };
    var steps: usize = 0;

    while (st.pc < prog.nodes.len) {
        steps += 1;
        if (steps > max_eval_steps) return error.InvalidFormat;
        try st.stepNode(arena, prog, ctx, writer);
    }
    std.debug.assert(st.fdepth == 0);
}

test "template evaluates Kind v0.33.0 docker templates verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc = try json.parseFromSliceLeaky(json.Value, a,
        \\{
        \\  "SecurityOptions": ["name=seccomp,profile=default","name=userns"],
        \\  "DriverStatus": [["Backing Filesystem", "extfs"]],
        \\  "Endpoints": {"docker": {"Host": "unix:///var/run/docker.sock"}},
        \\  "Options": {"com.docker.network.driver.mtu": "1500"},
        \\  "IPAM": {"Config": [{"Subnet": "10.231.1.0/24"}, {"Subnet": "fd7a::/64"}]},
        \\  "Config": {"Labels": {"io.x-k8s.kind.role": "control-plane"}},
        \\  "NetworkSettings": {
        \\    "Ports": {"6443/tcp": [{"HostIp": "127.0.0.1", "HostPort": "42457"}]},
        \\    "Networks": {"kind": {"IPAddress": "10.231.1.2", "GlobalIPv6Address": "fd7a::2"}}
        \\  },
        \\  "host": {"cgroupVersion": "v2"},
        \\  "Labels": "io.x-k8s.kind.cluster=probe",
        \\  "ID": "abc123",
        \\  "Names": "probe-control-plane"
        \\}
    , .{});
    var lmap = json.ObjectMap.empty;
    try lmap.put(a, "io.x-k8s.kind.cluster", .{ .string = "probe" });
    const ctx: Context = .{ .root = doc, .labels = lmap };

    const cases = [_]struct { tmpl: Bytes, expected: Bytes }{
        .{
            .tmpl = "'{{json .SecurityOptions}}'",
            .expected = "'[\"name=seccomp,profile=default\",\"name=userns\"]'",
        },
        .{
            .tmpl = "{{json .DriverStatus }}",
            .expected = "[[\"Backing Filesystem\",\"extfs\"]]",
        },
        .{
            .tmpl = "{{ (index .Endpoints \"docker\").Host }}",
            .expected = "unix:///var/run/docker.sock",
        },
        .{
            .tmpl = "{{ index .Options \"com.docker.network.driver.mtu\" }}",
            .expected = "1500",
        },
        .{
            .tmpl = "{{range (index (index . \"IPAM\") \"Config\")}}{{index . \"Subnet\"}} {{end}}",
            .expected = "10.231.1.0/24 fd7a::/64 ",
        },
        .{
            .tmpl = "{{range .NetworkSettings.Networks}}" ++
                "{{.IPAddress}},{{.GlobalIPv6Address}}{{end}}",
            .expected = "10.231.1.2,fd7a::2",
        },
        .{
            .tmpl = "{{ with (index (index .NetworkSettings.Ports \"6443/tcp\") 0) }}" ++
                "{{ printf \"%s\t%s\" .HostIp .HostPort }}{{ end }}",
            .expected = "127.0.0.1\t42457",
        },
        .{
            .tmpl = "{{ with (index (index .NetworkSettings.Ports \"6443/tcp\") 0) }}" ++
                "{{ .HostIP }}/{{ .HostPort }}{{ end }}",
            .expected = "127.0.0.1/42457",
        },
        .{
            .tmpl = "{{ index .Config.Labels \"io.x-k8s.kind.role\"}}",
            .expected = "control-plane",
        },
        .{ .tmpl = "{{.Host.CgroupVersion}}", .expected = "v2" },
        .{ .tmpl = "{{.Label \"io.x-k8s.kind.cluster\"}}", .expected = "probe" },
        .{ .tmpl = "{{index .Labels \"io.x-k8s.kind.cluster\"}}", .expected = "probe" },
        .{ .tmpl = "{{.Names}}", .expected = "probe-control-plane" },
        .{ .tmpl = "{{if .ID}}yes{{else}}no{{end}}", .expected = "yes" },
        .{
            .tmpl = "{{range .NetworkSettings.Ports}}{{range .}}" ++
                "{{.HostIP}}/{{.HostPort}}{{end}}{{end}}",
            .expected = "127.0.0.1/42457",
        },
    };

    for (cases) |c| {
        const got = try render(a, c.tmpl, ctx);
        try std.testing.expectEqualStrings(c.expected, got);
    }

    try std.testing.expectError(error.InvalidFormat, render(a, "{{.ID", ctx));
    try std.testing.expectError(error.InvalidFormat, render(a, "{{end}}", ctx));
    try std.testing.expectError(error.InvalidFormat, render(a, "{{else}}", ctx));
    try std.testing.expectError(error.InvalidFormat, render(a, "{{unknown .ID}}", ctx));
    try std.testing.expectError(error.InvalidFormat, render(a, "{{}}", ctx));
    try std.testing.expectEqualStrings("", try render(a, "", ctx));
}
