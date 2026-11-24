const std = @import("std");
const c = @import("common.zig");
const abi = @import("abi_codec.zig");
const rpc = @import("rpc.zig");
const Cast = @import("cast.zig").Cast;
pub const hash = @import("miniscript").bytecode.hash;
pub const Address = u160;
pub const sentinel: Address = 1;

pub const Version = enum {
    @"0.1.0",
    @"1.0.0",
    @"1.1.0",
    @"1.1.1",
    @"1.2.0",
    @"1.3.0",
    @"1.4.0",
    @"1.4.1",
    @"1.5.0",

    pub fn parse(raw: []const u8) !Version {
        return std.meta.stringToEnum(Version, c.trim(raw)) orelse error.UnsupportedSafeVersion;
    }

    pub fn capabilities(version: Version) Capabilities {
        return .{
            .setup = switch (version) {
                .@"0.1.0" => .owners_only,
                .@"1.0.0" => .payment,
                else => .fallback_and_payment,
            },
            .modules = switch (version) {
                .@"0.1.0", .@"1.0.0", .@"1.1.0" => .unpaginated,
                .@"1.1.1", .@"1.2.0", .@"1.3.0" => .first_unreturned,
                else => .last_returned,
            },
            .execution_event = switch (version) {
                .@"0.1.0", .@"1.0.0" => .failure_only,
                .@"1.1.0", .@"1.1.1", .@"1.2.0", .@"1.3.0" => .success_in_data,
                else => .indexed_success,
            },
            .chain_domain = version.atLeast(.@"1.3.0"),
            .fallback_handler = version.atLeast(.@"1.1.0"),
            .transaction_guard = version.atLeast(.@"1.3.0"),
            .module_guard = version.atLeast(.@"1.5.0"),
            .module_return_data = version.atLeast(.@"1.1.0"),
            .module_enabled_method = version.atLeast(.@"1.2.0"),
            .safe_l2 = version.atLeast(.@"1.3.0"),
            .deterministic = version != .@"0.1.0",
            .chain_specific = version.atLeast(.@"1.4.0"),
            .native_create = !version.atLeast(.@"1.1.0"),
        };
    }

    pub fn atLeast(version: Version, minimum: Version) bool {
        return @backingInt(version) >= @backingInt(minimum);
    }
};

pub const Capabilities = struct {
    setup: enum { owners_only, payment, fallback_and_payment },
    modules: enum { unpaginated, first_unreturned, last_returned },
    execution_event: enum { failure_only, success_in_data, indexed_success },
    chain_domain: bool,
    fallback_handler: bool,
    transaction_guard: bool,
    module_guard: bool,
    module_return_data: bool,
    module_enabled_method: bool,
    safe_l2: bool,
    deterministic: bool,
    chain_specific: bool,
    native_create: bool,
};

pub fn address(raw: []const u8) !Address {
    if (raw.len != 42 or !std.mem.startsWith(u8, raw, "0x")) return error.InvalidAddress;
    for (raw[2..]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidAddress;
    return @intCast(try c.word(raw));
}

pub fn member(value: Address, safe: Address) !Address {
    if (value <= sentinel or value == safe) return error.InvalidSafeMember;
    return value;
}

pub fn addressText(a: c.A, value: Address) ![]const u8 {
    return a.print("0x{x:0>40}", .{value});
}

pub fn addr(a: c.A, value: Address) !c.Value {
    return .{ .string = try addressText(a, value) };
}

pub fn bytes(a: c.A, raw: []const u8) ![]u8 {
    return abi.unhex(a, raw);
}

pub fn digest(raw: []const u8) !u256 {
    if (raw.len != 66 or !std.mem.startsWith(u8, raw, "0x")) return error.InvalidSafeHash;
    for (raw[2..]) |ch| if (!std.ascii.isHex(ch)) return error.InvalidSafeHash;
    return c.word(raw);
}

pub fn field(value: c.Value, name: []const u8) !c.Value {
    return c.field(value, name) orelse error.InvalidSafeDocument;
}

pub fn text(value: c.Value, name: []const u8) ![]const u8 {
    return c.string(try field(value, name));
}

pub fn uint(a: c.A, value: c.Value) !u256 {
    return switch (value) {
        .integer, .number_string, .string => c.number(a, value),
        else => error.InvalidSafeInteger,
    };
}

pub fn addresses(a: c.A, values: []const Address) ![]const c.Value {
    const result = try a.alloc(c.Value, values.len);
    for (values, result) |value, *item| item.* = try addr(a, value);
    return result;
}

pub fn addressList(a: c.A, value: c.Value) ![]Address {
    if (value != .array) return error.InvalidSafeAddressList;
    const result = try a.alloc(Address, value.array.items.len);
    for (value.array.items, result) |item, *entry| entry.* = try address(try c.string(item));
    return result;
}

pub fn unique(a: c.A, values: []const Address, reserved: Address) !void {
    var seen: std.AutoHashMapUnmanaged(Address, void) = .empty;
    defer seen.deinit(a);
    for (values) |value| {
        _ = try member(value, reserved);
        if ((try seen.getOrPut(a, value)).found_existing) return error.DuplicateSafeMember;
    }
}

pub fn predecessor(values: []const Address, value: Address) !Address {
    const index = std.mem.indexOfScalar(Address, values, value) orelse return error.SafeMemberNotFound;
    return if (index == 0) sentinel else values[index - 1];
}

pub fn threshold(value: u256, count: usize) !void {
    if (value == 0 or value > count) return error.InvalidSafeThreshold;
}

pub const Function = struct {
    name: []const u8,
    inputs: []const []const u8 = &.{},
    outputs: []const []const u8 = &.{},

    pub fn selector(f: Function, a: c.A) !u32 {
        return @truncate(hash(try a.print("{s}({s})", .{ f.name, try std.mem.join(a, ",", f.inputs) })) >> 224);
    }

    pub fn data(f: Function, a: c.A, values: []const c.Value) ![]const u8 {
        return abi.calldataWithSelector(a, try f.selector(a), try abi.parameters(a, f.inputs), try abi.array(a, values));
    }

    pub fn decodeArgs(f: Function, a: c.A, input: []const u8) ![]const c.Value {
        const raw = try bytes(a, input);
        if (raw.len < 4 or std.mem.readInt(u32, raw[0..4], .big) != try f.selector(a)) return error.InvalidSafeCalldata;
        const values = (try abi.decode(a, try abi.parameters(a, f.inputs), raw[4..])).array.items;
        if (!std.ascii.eqlIgnoreCase(input, try f.data(a, values))) return error.InvalidSafeCalldata;
        return values;
    }

    pub fn decode(f: Function, a: c.A, result: c.Value) ![]const c.Value {
        return (try abi.decode(a, try abi.parameters(a, f.outputs), try bytes(a, try c.string(result)))).array.items;
    }
};

pub const version_call: Function = .{ .name = "VERSION", .outputs = &.{"string"} };
pub const owners_call: Function = .{ .name = "getOwners", .outputs = &.{"address[]"} };
pub const threshold_call: Function = .{ .name = "getThreshold", .outputs = &.{"uint256"} };
pub const nonce_call: Function = .{ .name = "nonce", .outputs = &.{"uint256"} };
pub const modules_call: Function = .{ .name = "getModules", .outputs = &.{"address[]"} };
pub const modules_page: Function = .{ .name = "getModulesPaginated", .inputs = &.{ "address", "uint256" }, .outputs = &.{ "address[]", "address" } };
pub const module_enabled: Function = .{ .name = "isModuleEnabled", .inputs = &.{"address"}, .outputs = &.{"bool"} };
pub const add_owner: Function = .{ .name = "addOwnerWithThreshold", .inputs = &.{ "address", "uint256" } };
pub const remove_owner: Function = .{ .name = "removeOwner", .inputs = &.{ "address", "address", "uint256" } };
pub const swap_owner: Function = .{ .name = "swapOwner", .inputs = &.{ "address", "address", "address" } };
pub const change_threshold: Function = .{ .name = "changeThreshold", .inputs = &.{"uint256"} };
pub const enable_module: Function = .{ .name = "enableModule", .inputs = &.{"address"} };
pub const disable_module: Function = .{ .name = "disableModule", .inputs = &.{ "address", "address" } };
pub const set_guard: Function = .{ .name = "setGuard", .inputs = &.{"address"} };
pub const set_module_guard: Function = .{ .name = "setModuleGuard", .inputs = &.{"address"} };
pub const set_fallback: Function = .{ .name = "setFallbackHandler", .inputs = &.{"address"} };
pub const multi_send: Function = .{ .name = "multiSend", .inputs = &.{"bytes"} };

pub const fallback_slot = storageSlot("fallback_manager.handler.address");
pub const guard_slot = storageSlot("guard_manager.guard.address");
pub const module_guard_slot = storageSlot("module_manager.module_guard.address");

fn storageSlot(comptime key: []const u8) u256 {
    @setEvalBranchQuota(20_000);
    return hash(key);
}

pub const Remote = struct {
    pub const CallFailure = enum { reverted, out_of_gas, other };

    rpc: rpc.Rpc,
    block: c.Value = .null,

    pub fn open(remote: *Remote, cast: *const Cast) !void {
        // HTTP connections retain a pointer to their client after the first
        // request, so pin the block only after placing it in caller storage.
        remote.* = .{ .rpc = try rpc.Rpc.initEndpoint(cast.a, cast.io, cast.rpc, cast.chain) };
        errdefer remote.deinit();
        try remote.pin(cast.block);
    }

    pub fn deinit(remote: *Remote) void {
        remote.rpc.deinit();
    }

    pub fn pin(remote: *Remote, selector_: ?[]const u8) !void {
        try remote.rpc.pinBlock(selector_, 0);
        // Numeric block tags also work on older networks and EraVM. Check
        // canonicality before using the snapshot for a report or submission.
        remote.block = .{ .string = try rpc.quantity(remote.rpc.a, remote.rpc.block.number) };
    }

    pub fn canonical(remote: *Remote) !void {
        if (!try remote.rpc.canonical(remote.rpc.block)) return error.SafeBlockChanged;
    }

    pub fn pinReceipt(remote: *Remote, receipt: c.Value) !void {
        const height = try rpc.integer(remote.rpc.a, try field(receipt, "blockNumber"));
        try remote.pin(try rpc.quantity(remote.rpc.a, height));
        if (try digest(remote.rpc.block.hash) != try digest(try text(receipt, "blockHash"))) return error.SafeBlockChanged;
    }

    pub fn request(remote: *Remote, method: []const u8, params: []const c.Value) !c.Value {
        return remote.rpc.one(method, try abi.array(remote.rpc.a, params));
    }

    pub fn call(remote: *Remote, to: Address, f: Function, values: []const c.Value) ![]const c.Value {
        const a = remote.rpc.a;
        return remote.simulate(f, try envelope(a, remote.rpc.chain, to, try f.data(a, values), null), remote.block);
    }

    pub fn first(remote: *Remote, to: Address, f: Function, values: []const c.Value) !c.Value {
        return (try remote.call(to, f, values))[0];
    }

    pub fn simulate(remote: *Remote, f: Function, envelope_: c.Value, block: c.Value) ![]const c.Value {
        return f.decode(remote.rpc.a, try remote.request("eth_call", &.{ try remote.rpcEnvelope(envelope_), block }));
    }

    pub fn rpcEnvelope(remote: *Remote, envelope_: c.Value) !c.Value {
        var tx = envelope_;
        tx.object = try tx.object.clone(remote.rpc.a);
        _ = tx.object.orderedRemove("chainId");
        // The relayer nonce belongs to the outer submission, including a
        // possible replacement. Simulate the Safe call at the pinned block.
        _ = tx.object.orderedRemove("nonce");
        return tx;
    }

    pub fn callFailure(remote: *const Remote, err: anyerror) CallFailure {
        if (err != error.RpcRejectedRequest) return .other;
        const failure = remote.rpc.last_error orelse return .other;
        const rpc_code = c.number(remote.rpc.a, c.field(failure, "code") orelse .null) catch 0;
        const message = c.string(c.field(failure, "message") orelse .null) catch "";
        const reverted = rpc_code == 3 or std.ascii.findIgnoreCase(message, "revert") != null;
        const detail = c.field(failure, "detail") orelse .null;
        const decoded = c.field(detail, "decoded") orelse .null;
        if (reverted and decoded == .bool and decoded.bool) return .reverted;
        if (std.ascii.findIgnoreCase(message, "out of gas") != null or
            std.ascii.findIgnoreCase(message, "gas required exceeds allowance") != null or
            std.ascii.findIgnoreCase(message, "intrinsic gas too low") != null) return .out_of_gas;
        return if (reverted) .reverted else .other;
    }

    pub fn code(remote: *Remote, at: Address) ![]const u8 {
        const a = remote.rpc.a;
        return bytes(a, try c.string(try remote.request("eth_getCode", &.{ try addr(a, at), remote.block })));
    }

    pub fn codeHash(remote: *Remote, at: Address) !u256 {
        const raw = try remote.code(at);
        if (raw.len == 0) return error.SafeContractHasNoCode;
        return hash(raw);
    }

    pub fn addressAt(remote: *Remote, at: Address, slot: u256) !Address {
        const a = remote.rpc.a;
        const raw = try remote.request("eth_getStorageAt", &.{ try addr(a, at), .{ .string = try a.print("0x{x}", .{slot}) }, remote.block });
        const word = try digest(try c.string(raw));
        return @truncate(word);
    }
};

pub fn envelope(a: c.A, chain: u64, to: Address, data: []const u8, from: ?Address) !c.Value {
    return c.parse(a, try c.encode(a, .{
        .chainId = chain,
        .to = try addressText(a, to),
        .data = data,
        .from = if (from) |sender| try addressText(a, sender) else null,
        .value = "0x0",
    }));
}

pub fn logsFrom(a: c.A, receipt: c.Value, emitter: Address, topic: u256) ![]const c.Value {
    const logs = c.field(receipt, "logs") orelse return error.InvalidTransactionReceipt;
    if (logs != .array) return error.InvalidTransactionReceipt;
    var result: std.ArrayList(c.Value) = .empty;
    for (logs.array.items) |log| {
        if (try address(try text(log, "address")) != emitter) continue;
        const topics = try field(log, "topics");
        if (topics != .array) return error.InvalidTransactionReceipt;
        if (topics.array.items.len != 0 and try digest(try c.string(topics.array.items[0])) == topic) try result.append(a, log);
    }
    return result.items;
}

pub const Account = struct {
    address: Address,
    version: Version,
    singleton: Address,
    proxy_hash: u256,
    singleton_hash: u256,
    owners: []const Address,
    threshold: u256,
    nonce: u256,

    pub fn read(remote: *Remote, at: Address) !Account {
        const a = remote.rpc.a;
        const proxy = try remote.code(at);
        if (proxy.len == 0) return error.SafeContractHasNoCode;
        const singleton = try member(try remote.addressAt(at, 0), at);
        const singleton_hash = try remote.codeHash(singleton);
        const version = try Version.parse(try c.string(try remote.first(singleton, version_call, &.{})));
        // The accessor depends on the proxy's release, which can differ from
        // the singleton after migration. The 1.0.0 proxy has no accessor.
        for ([_][]const u8{ "masterCopy", "implementation" }) |name| {
            const accessor: Function = .{ .name = name, .outputs = &.{"address"} };
            var selector_bytes: [4]u8 = undefined;
            std.mem.writeInt(u32, &selector_bytes, try accessor.selector(a), .big);
            if (std.mem.indexOf(u8, proxy, &selector_bytes) == null) continue;
            if (singleton != try safeAddress(try remote.first(at, accessor, &.{}))) return error.SafeSingletonMismatch;
            break;
        }
        if (version != try Version.parse(try c.string(try remote.first(at, version_call, &.{})))) return error.SafeSingletonMismatch;
        const owners = try addressList(a, try remote.first(at, owners_call, &.{}));
        try unique(a, owners, 0);
        const required = try uint(a, try remote.first(at, threshold_call, &.{}));
        try threshold(required, owners.len);
        return .{
            .address = at,
            .version = version,
            .singleton = singleton,
            .proxy_hash = hash(proxy),
            .singleton_hash = singleton_hash,
            .owners = owners,
            .threshold = required,
            .nonce = try uint(a, try remote.first(at, nonce_call, &.{})),
        };
    }

    pub fn hasOwner(account: Account, owner: Address) bool {
        return std.mem.indexOfScalar(Address, account.owners, owner) != null;
    }

    pub fn modules(account: Account, remote: *Remote) ![]const Address {
        const a = remote.rpc.a;
        const mode = account.version.capabilities().modules;
        if (mode == .unpaginated) {
            const list = try addressList(a, try remote.first(account.address, modules_call, &.{}));
            try unique(a, list, 0);
            return list;
        }
        var result: std.ArrayList(Address) = .empty;
        var seen: std.AutoHashMapUnmanaged(Address, void) = .empty;
        defer seen.deinit(a);
        var cursor = sentinel;
        var expected_first: ?Address = null;
        const page_size = 100;
        for (0..1000) |_| {
            const page = try remote.call(account.address, modules_page, &.{ try addr(a, cursor), try abi.uint(a, page_size) });
            const list = try addressList(a, page[0]);
            const next = try safeAddress(page[1]);
            if (list.len > page_size) return error.InvalidSafeModules;
            if (expected_first) |expected| {
                if (list.len == 0 or list[0] != expected) return error.InvalidSafeModules;
            }
            for (list) |entry| {
                if (entry <= sentinel or (try seen.getOrPut(a, entry)).found_existing) return error.InvalidSafeModules;
                try result.append(a, entry);
            }
            if (next == sentinel) return result.items;
            if (list.len != page_size or next == 0) return error.InvalidSafeModules;
            cursor = list[list.len - 1];
            switch (mode) {
                .first_unreturned => {
                    if (seen.contains(next)) return error.InvalidSafeModules;
                    expected_first = next;
                },
                .last_returned => if (next != cursor) return error.InvalidSafeModules,
                .unpaginated => unreachable,
            }
        }
        return error.SafeModulePaginationLimit;
    }

    pub fn moduleEnabled(account: Account, remote: *Remote, module: Address) !bool {
        if (account.version.capabilities().module_enabled_method) return (try remote.first(account.address, module_enabled, &.{try addr(remote.rpc.a, module)})).bool;
        return std.mem.indexOfScalar(Address, try account.modules(remote), module) != null;
    }

    pub fn extension(account: Account, remote: *Remote, slot: u256) !?Address {
        const capabilities = account.version.capabilities();
        const available = switch (slot) {
            fallback_slot => capabilities.fallback_handler,
            guard_slot => capabilities.transaction_guard,
            module_guard_slot => capabilities.module_guard,
            else => unreachable,
        };
        return if (available) try remote.addressAt(account.address, slot) else null;
    }
};

pub fn safeAddress(value: c.Value) !Address {
    return address(try c.string(value));
}

pub fn nullableAddress(a: c.A, value: ?Address) !c.Value {
    return if (value) |entry| try addr(a, entry) else .null;
}

test "complete Safe release matrix advertises contract capabilities" {
    const releases = [_][]const u8{ "0.1.0", "1.0.0", "1.1.0", "1.1.1", "1.2.0", "1.3.0", "1.4.0", "1.4.1", "1.5.0" };
    for (releases, std.enums.values(Version), 0..) |label, version, index| {
        try std.testing.expectEqual(version, try Version.parse(label));
        const caps = version.capabilities();
        try std.testing.expectEqual(index >= 5, caps.chain_domain);
        try std.testing.expectEqual(index >= 5, caps.transaction_guard);
        try std.testing.expectEqual(index >= 8, caps.module_guard);
        try std.testing.expectEqual(index >= 2, caps.fallback_handler);
        try std.testing.expectEqual(index >= 1, caps.deterministic);
        try std.testing.expectEqual(index >= 6, caps.chain_specific);
        const module_mode: @TypeOf(caps.modules) = if (index < 3) .unpaginated else if (index < 6) .first_unreturned else .last_returned;
        try std.testing.expectEqual(module_mode, caps.modules);
    }
    try std.testing.expectError(error.UnsupportedSafeVersion, Version.parse("1.5.1"));
}

test "Safe predecessors preserve linked-list order" {
    try std.testing.expectEqual(sentinel, try predecessor(&.{ 12, 9, 66 }, 12));
    try std.testing.expectEqual(@as(Address, 12), try predecessor(&.{ 12, 9, 66 }, 9));
    try std.testing.expectEqual(@as(Address, 9), try predecessor(&.{ 12, 9, 66 }, 66));
    try std.testing.expectError(error.SafeMemberNotFound, predecessor(&.{ 12, 9, 66 }, sentinel));
    try std.testing.expectError(error.InvalidSafeThreshold, threshold(2, 1));
}
