const std = @import("std");
const c = @import("common.zig");
const p = @import("safe_protocol.zig");
const abi = @import("abi_codec.zig");
const intents = @import("safe_intents.zig");
const safe_commands = @import("safe_commands.zig");
const store = @import("safe_registry.zig");
const Args = @import("args.zig").Args;
const Cast = @import("cast.zig").Cast;

pub const Command = enum { versions, deployments, deploy, show, deposit, owners, threshold, guards, modules, fallback, tx, messages, migrate };

pub fn command(positional: []const []const u8) ?Command {
    if (positional.len < 2 or !c.eq(u8, positional[0], "safes")) return null;
    return std.meta.stringToEnum(Command, positional[1]);
}

pub fn requireInputs(category: Command, args: Args) !void {
    const match = safe_commands.find(args.positional) orelse
        return if (args.positional.len == 2) error.WrongArgumentCount else error.UnknownCommand;
    if (match.operands.len != match.verb.operands.len) return error.WrongArgumentCount;
    if (match.verb.required) |required| {
        const value = @import("json_inputs.zig").peek(args, required.key) orelse "";
        if (value.len == 0) return required.missing;
    }
    if (category == .deploy) try @import("safe_deploy.zig").requireInputs(args);
}

pub fn versions(a: c.A, args: *Args) !c.Value {
    try args.finish();
    var result = std.json.Array.init(a);
    for (std.enums.values(p.Version)) |version| try result.append(try c.parse(a, try c.encode(a, .{ .version = @tagName(version), .capabilities = version.capabilities(), .multichain = version.atLeast(.@"1.3.0"), .registry = switch (version) {
        .@"0.1.0", .@"1.1.0", .@"1.4.0" => false,
        else => true,
    } })));
    return .{ .array = result };
}

pub fn deployments(cast: *const Cast, args: *Args) !c.Value {
    const version = if (args.get("safe-version")) |value| try p.Version.parse(value) else null;
    try args.finish();
    return (try store.Registry.load(cast.a)).list(cast.chain, version);
}

pub fn run(cast: *Cast, args: *Args, category: Command, pos: []const []const u8, dry: bool, report: *intents.Report) !c.Value {
    if (category == .tx and pos.len > 0) {
        if (std.meta.stringToEnum(intents.Action, pos[0])) |action| {
            if (pos.len != 2) return error.WrongArgumentCount;
            return intents.run(cast, args, action, pos[1], dry, report);
        }
    }
    const reads_safe = category == .show or category == .deposit or category == .migrate;
    const address_index: usize = if (reads_safe) 0 else 1;
    if (pos.len <= address_index) return error.WrongArgumentCount;
    const address = try p.member(try p.address(pos[address_index]), 0);
    const rest = pos[address_index + 1 ..];
    const verb = pos[0];
    if (category == .messages and c.eq(u8, verb, "sign") and !dry and cast.block != null) return error.TransactionRequiresLatestBlock;
    if (category == .deposit and cast.auth != null) return error.AuthProtocolCallCannotCarryValue;
    if (category == .modules and c.eq(u8, verb, "execute")) try intents.requireDirectRelay(cast);
    var remote: p.Remote = undefined;
    try remote.open(cast);
    defer remote.deinit();
    const account = try p.Account.read(&remote, address);
    const value = switch (category) {
        .show => try show(&remote, account, args, rest),
        .deposit => try deposit(cast, &remote, account, args, rest, dry, report),
        .owners => try owners(&remote, account, args, verb, rest),
        .threshold => try threshold(&remote, account, args, verb, rest),
        .guards, .fallback => try extensions(&remote, account, args, category, verb, rest),
        .modules => try modules(cast, &remote, account, args, verb, rest, dry, report),
        .tx => try transaction(&remote, account, cast.io, args, verb, rest),
        .messages => try messages(cast, &remote, account, args, verb, rest, dry),
        .migrate => try migrate(&remote, account, args, rest, cast.block != null),
        else => unreachable,
    };
    return value;
}

fn deposit(cast: *Cast, remote: *p.Remote, account: p.Account, args: *Args, rest: []const []const u8, dry: bool, report: *intents.Report) !c.Value {
    if (rest.len != 0) return error.WrongArgumentCount;
    const amount = try @import("amounts.zig").native(args.get("value") orelse return error.FundingValueRequired);
    if (amount == 0) return error.FundingValueRequired;
    try args.finish();
    if (!dry and cast.block != null) return error.TransactionRequiresLatestBlock;
    const a = cast.a;
    const sender = try intents.signer(cast, dry);
    var tx = try intents.relayEnvelope(cast, account.address, "0x", sender);
    try tx.object.put(a, "value", .{ .string = try a.print("0x{x}", .{amount}) });
    _ = try intents.simulateRelay(cast, remote, .{ .name = "receive" }, &tx, .abi_result);
    try remote.canonical();
    const receipt = if (dry) c.Value.null else try intents.submit(cast, report, tx);
    return c.parse(a, try c.encode(a, .{ .transaction = tx, .receipt = receipt }));
}

fn show(remote: *p.Remote, account: p.Account, args: *Args, rest: []const []const u8) !c.Value {
    if (rest.len != 0) return error.WrongArgumentCount;
    try args.finish();
    const a = remote.rpc.a;
    const module_list = try account.modules(remote);
    const fallback = try account.extension(remote, p.fallback_slot);
    const guard = try account.extension(remote, p.guard_slot);
    const module_guard = try account.extension(remote, p.module_guard_slot);
    try remote.canonical();
    return c.parse(a, try c.encode(a, .{
        .chainId = remote.rpc.chain,
        .block = remote.rpc.block,
        .safe = try p.addressText(a, account.address),
        .version = @tagName(account.version),
        .capabilities = account.version.capabilities(),
        .singleton = try p.addressText(a, account.singleton),
        .proxyCodeHash = try c.hex(a, account.proxy_hash),
        .singletonCodeHash = try c.hex(a, account.singleton_hash),
        .owners = try p.addresses(a, account.owners),
        .threshold = try abi.uint(a, account.threshold),
        .nonce = try abi.uint(a, account.nonce),
        .modules = try p.addresses(a, module_list),
        .fallbackHandler = try p.nullableAddress(a, fallback),
        .guard = try p.nullableAddress(a, guard),
        .moduleGuard = try p.nullableAddress(a, module_guard),
    }));
}

fn selfCall(a: c.A, account: p.Account, f: p.Function, values: []const c.Value) !intents.Call {
    return .{ .to = account.address, .data = try f.data(a, values) };
}

fn owners(remote: *p.Remote, account: p.Account, args: *Args, verb: []const u8, rest: []const []const u8) !c.Value {
    const action = std.meta.stringToEnum(enum { list, add, remove, swap }, verb) orelse return error.UnknownCommand;
    const count: usize = switch (action) {
        .list => 0,
        .add, .remove => 1,
        .swap => 2,
    };
    if (rest.len != count) return error.WrongArgumentCount;
    const a = remote.rpc.a;
    if (action == .list) {
        try args.finish();
        try remote.canonical();
        return c.parse(a, try c.encode(a, .{ .owners = try p.addresses(a, account.owners), .threshold = try abi.uint(a, account.threshold) }));
    }
    const owner = try p.member(try p.address(rest[0]), 0);
    const reserved_new_owner = if (account.version.atLeast(.@"1.3.0")) account.address else 0;
    const owner_value = try p.addr(a, owner);
    const change = switch (action) {
        .add => blk: {
            _ = try p.member(owner, reserved_new_owner);
            if (account.hasOwner(owner)) return error.DuplicateSafeMember;
            const selected = if (args.get("threshold")) |raw| try c.word(raw) else account.threshold;
            try p.threshold(selected, account.owners.len + 1);
            break :blk try selfCall(a, account, .{ .name = "addOwnerWithThreshold", .inputs = &.{ "address", "uint256" } }, &.{ owner_value, try abi.uint(a, selected) });
        },
        .remove => blk: {
            const previous = try p.predecessor(account.owners, owner);
            const selected = if (args.get("threshold")) |raw| try c.word(raw) else account.threshold;
            try p.threshold(selected, account.owners.len - 1);
            break :blk try selfCall(a, account, .{ .name = "removeOwner", .inputs = &.{ "address", "address", "uint256" } }, &.{ try p.addr(a, previous), owner_value, try abi.uint(a, selected) });
        },
        .swap => blk: {
            const previous = try p.predecessor(account.owners, owner);
            const replacement = try p.member(try p.address(rest[1]), reserved_new_owner);
            if (account.hasOwner(replacement)) return error.DuplicateSafeMember;
            break :blk try selfCall(a, account, .{ .name = "swapOwner", .inputs = &.{ "address", "address", "address" } }, &.{ try p.addr(a, previous), owner_value, try p.addr(a, replacement) });
        },
        .list => unreachable,
    };
    const result = try intents.Intent.prepare(remote, account, args, change);
    try remote.canonical();
    return result;
}

fn threshold(remote: *p.Remote, account: p.Account, args: *Args, verb: []const u8, rest: []const []const u8) !c.Value {
    const a = remote.rpc.a;
    if (c.eq(u8, verb, "get")) {
        if (rest.len != 0) return error.WrongArgumentCount;
        try args.finish();
        try remote.canonical();
        return c.parse(a, try c.encode(a, .{ .threshold = try abi.uint(a, account.threshold) }));
    }
    if (!c.eq(u8, verb, "set")) return error.UnknownCommand;
    if (rest.len != 1) return error.WrongArgumentCount;
    const value = try c.word(rest[0]);
    try p.threshold(value, account.owners.len);
    const result = try intents.Intent.prepare(remote, account, args, try selfCall(a, account, .{ .name = "changeThreshold", .inputs = &.{"uint256"} }, &.{try abi.uint(a, value)}));
    try remote.canonical();
    return result;
}

fn extensions(remote: *p.Remote, account: p.Account, args: *Args, category: Command, verb: []const u8, rest: []const []const u8) !c.Value {
    const a = remote.rpc.a;
    const fallback = category == .fallback;
    if (c.eq(u8, verb, if (fallback) "get" else "list")) {
        if (rest.len != 0) return error.WrongArgumentCount;
        try args.finish();
        const result = if (fallback)
            try c.encode(a, .{ .fallbackHandler = try p.nullableAddress(a, try account.extension(remote, p.fallback_slot)) })
        else
            try c.encode(a, .{ .guard = try p.nullableAddress(a, try account.extension(remote, p.guard_slot)), .moduleGuard = try p.nullableAddress(a, try account.extension(remote, p.module_guard_slot)) });
        try remote.canonical();
        return c.parse(a, result);
    }
    const set = c.eq(u8, verb, "set");
    if (!set and !c.eq(u8, verb, "clear")) return error.UnknownCommand;
    if (rest.len != @as(usize, if (set) 1 else 0)) return error.WrongArgumentCount;
    const guard = if (!fallback) std.meta.stringToEnum(enum { transaction, module }, args.get("guard-type") orelse "transaction") orelse return error.InvalidSafeGuardType else .transaction;
    const caps = account.version.capabilities();
    const method = if (fallback) "setFallbackHandler" else if (guard == .module) "setModuleGuard" else "setGuard";
    if (!(if (fallback) caps.fallback_handler else if (guard == .module) caps.module_guard else caps.transaction_guard)) return error.UnsupportedSafeCapability;
    const address = if (!set) 0 else if (fallback and c.eq(u8, rest[0], "default")) blk: {
        const book = try store.Registry.load(a);
        const release = if (account.version == .@"1.2.0" or account.version == .@"1.1.0") .@"1.1.1" else account.version;
        const handler = try helper(remote, account, args, book, .fallback_handler, &.{release});
        break :blk handler.address;
    } else try p.member(try p.address(rest[0]), if (fallback) account.address else 0);
    if (address != 0) _ = try remote.codeHash(address);
    const result = try intents.Intent.prepare(remote, account, args, try selfCall(a, account, .{ .name = method, .inputs = &.{"address"} }, &.{try p.addr(a, address)}));
    try remote.canonical();
    return result;
}

const enable_module: p.Function = .{ .name = "enableModule", .inputs = &.{"address"} };
const disable_module: p.Function = .{ .name = "disableModule", .inputs = &.{ "address", "address" } };

fn modules(cast: *Cast, remote: *p.Remote, account: p.Account, args: *Args, verb: []const u8, rest: []const []const u8, dry: bool, report: *intents.Report) !c.Value {
    const action = std.meta.stringToEnum(enum { list, enabled, enable, disable, replace, simulate, execute }, verb) orelse return error.UnknownCommand;
    const count: usize = switch (action) {
        .list => 0,
        .replace => 2,
        else => 1,
    };
    if (rest.len != count) return error.WrongArgumentCount;
    const a = cast.a;
    if (action == .list) {
        try args.finish();
        const result = try account.modules(remote);
        try remote.canonical();
        return c.parse(a, try c.encode(a, .{ .modules = try p.addresses(a, result) }));
    }
    if (action == .simulate or action == .execute) return moduleExecution(cast, remote, account, args, try p.address(rest[0]), action == .simulate, dry, report);
    const address = try p.member(try p.address(rest[0]), 0);
    if (action == .enabled) {
        try args.finish();
        const result = try account.moduleEnabled(remote, address);
        try remote.canonical();
        return c.parse(a, try c.encode(a, .{ .module = try p.addressText(a, address), .enabled = result }));
    }

    const call = if (action == .enable) blk: {
        if (try account.moduleEnabled(remote, address)) return error.DuplicateSafeMember;
        break :blk try selfCall(a, account, enable_module, &.{try p.addr(a, address)});
    } else blk: {
        const list = try account.modules(remote);
        const previous = try p.predecessor(list, address);
        const disable = try selfCall(a, account, disable_module, &.{ try p.addr(a, previous), try p.addr(a, address) });
        if (action == .disable) break :blk disable;
        const replacement = try p.member(try p.address(rest[1]), 0);
        if (std.mem.indexOfScalar(p.Address, list, replacement) != null) return error.DuplicateSafeMember;
        const enable = try selfCall(a, account, enable_module, &.{try p.addr(a, replacement)});
        break :blk try batch(remote, account, args, &.{ disable, enable });
    };
    const result = try intents.Intent.prepare(remote, account, args, call);
    try remote.canonical();
    return result;
}

fn moduleExecution(cast: *Cast, remote: *p.Remote, account: p.Account, args: *Args, to: p.Address, simulate_only: bool, dry: bool, report: *intents.Report) !c.Value {
    const a = cast.a;
    const preview = simulate_only or dry;
    const call = try intents.Call.options(a, cast.io, args, to);
    try call.checkVersion(account.version);
    const include_data = args.flag("return-data");
    try args.finish();
    if (include_data and !account.version.capabilities().module_return_data) return error.UnsupportedSafeCapability;
    if (!preview and cast.block != null) return error.TransactionRequiresLatestBlock;
    const sender = try intents.signer(cast, preview);
    if (!try account.moduleEnabled(remote, sender)) return error.SafeModuleNotEnabled;
    const method: p.Function = .{
        .name = if (include_data) "execTransactionFromModuleReturnData" else "execTransactionFromModule",
        .inputs = &.{ "address", "uint256", "bytes", "uint8" },
        .outputs = if (include_data) &.{ "bool", "bytes" } else &.{"bool"},
    };
    const data = try method.data(a, &(try call.values(a)));
    var tx = if (simulate_only) try p.envelope(a, cast.chain, account.address, data, sender) else try intents.relayEnvelope(cast, account.address, data, sender);
    const response = if (simulate_only) blk: {
        if (cast.fees.gas_limit) |limit| try tx.object.put(a, "gas", .{ .string = try a.print("0x{x}", .{limit}) });
        break :blk try intents.checkCall(cast, remote, method, tx, .success_flag);
    } else try intents.simulateRelay(cast, remote, method, &tx, .success_flag);
    try remote.canonical();
    const receipt = if (preview) c.Value.null else try intents.submit(cast, report, tx);
    const verifiable = !preview and account.version.atLeast(.@"1.1.0");
    if (verifiable) {
        var found = false;
        for (try p.logsFrom(a, receipt, account.address, p.hash("ExecutionFromModuleSuccess(address)"))) |log| {
            const topics = (try p.field(log, "topics")).array.items;
            if (topics.len != 2 or !c.eq(u8, try p.text(log, "data"), "0x")) return error.InvalidSafeExecutionEvent;
            if (try p.digest(try c.string(topics[1])) == sender) found = true;
        }
        if (!found) return error.SafeExecutionFailed;
    }
    return c.parse(a, try c.encode(a, .{ .transaction = tx, .receipt = receipt, .moduleExecutionVerified = verifiable, .simulatedReturnData = if (include_data) response[1] else c.Value.null }));
}

fn transaction(remote: *p.Remote, account: p.Account, io: std.Io, args: *Args, verb: []const u8, rest: []const []const u8) !c.Value {
    const a = remote.rpc.a;
    const call: intents.Call = if (c.eq(u8, verb, "prepare")) blk: {
        if (rest.len != 1) return error.WrongArgumentCount;
        break :blk try intents.Call.options(a, io, args, try p.address(rest[0]));
    } else if (c.eq(u8, verb, "cancel")) blk: {
        if (rest.len != 0) return error.WrongArgumentCount;
        break :blk .{ .to = account.address };
    } else if (c.eq(u8, verb, "batch")) blk: {
        if (rest.len != 1) return error.WrongArgumentCount;
        const input = try c.parse(a, try c.read(a, io, rest[0]));
        if (input != .array) return error.InvalidSafeBatch;
        const calls = try a.alloc(intents.Call, input.array.items.len);
        for (input.array.items, calls) |item, *entry| entry.* = try intents.Call.read(a, item);
        break :blk try batch(remote, account, args, calls);
    } else return error.UnknownCommand;
    const result = try intents.Intent.prepare(remote, account, args, call);
    try remote.canonical();
    return result;
}

fn pinnedHelper(args: *Args) !?store.Contract {
    const address = args.get("helper");
    const hash = args.get("helper-code-hash");
    if (address == null and hash == null) return null;
    return .{
        .address = try p.member(try p.address(address orelse return error.SafeDeploymentPinsRequired), 0),
        .code_hash = try p.digest(hash orelse return error.SafeDeploymentPinsRequired),
    };
}

fn helper(remote: *p.Remote, account: p.Account, args: *Args, book: store.Registry, role: store.Role, releases: []const p.Version) !store.Contract {
    if (try pinnedHelper(args)) |contract| {
        try contract.verify(remote);
        return contract;
    }
    return try findHelper(remote, account, book, role, releases) orelse error.SafeDeploymentNotFound;
}

fn findHelper(remote: *p.Remote, account: p.Account, book: store.Registry, role: store.Role, releases: []const p.Version) !?store.Contract {
    const source = try book.identifySingleton(account);
    const era = source != null and source.?.variant == .zksync;
    for (releases) |release| {
        for (store.variants) |variant| {
            if ((variant == .zksync) != era) continue;
            const contract = try book.find(role, release, remote.rpc.chain, variant) orelse continue;
            try contract.verify(remote);
            return contract;
        }
    }
    return null;
}

fn batch(remote: *p.Remote, account: p.Account, args: *Args, calls: []const intents.Call) !intents.Call {
    if (calls.len == 0) return error.InvalidSafeBatch;
    const a = remote.rpc.a;
    var serialized: std.Io.Writer.Allocating = .init(a);
    var delegatecalls = false;
    for (calls) |call| {
        if (call.operation == .create) return error.InvalidSafeBatch;
        if (call.to == 0) return error.InvalidSafeBatchDestination;
        delegatecalls = delegatecalls or call.operation == .delegatecall;
        const data = try p.bytes(a, call.data);
        var fields: [85]u8 = undefined;
        fields[0] = @backingInt(call.operation);
        std.mem.writeInt(p.Address, fields[1..21], call.to, .big);
        std.mem.writeInt(u256, fields[21..53], call.value, .big);
        std.mem.writeInt(u256, fields[53..85], data.len, .big);
        try serialized.writer.writeAll(&fields);
        try serialized.writer.writeAll(data);
    }
    const contract = if (try pinnedHelper(args)) |custom| blk: {
        try custom.verify(remote);
        break :blk custom;
    } else blk: {
        const book = try store.Registry.load(a);
        const releases = [_]p.Version{ account.version, .@"1.5.0", .@"1.4.1", .@"1.3.0", .@"1.1.1" };
        if (!delegatecalls) {
            if (try findHelper(remote, account, book, .multi_send_call_only, &releases)) |call_only| break :blk call_only;
        }
        break :blk try findHelper(remote, account, book, .multi_send, &releases) orelse return error.SafeDeploymentNotFound;
    };
    const method: p.Function = .{ .name = "multiSend", .inputs = &.{"bytes"} };
    return .{ .to = contract.address, .operation = .delegatecall, .data = try method.data(a, &.{.{ .string = try abi.hex(a, serialized.written()) }}) };
}

fn messages(cast: *Cast, remote: *p.Remote, account: p.Account, args: *Args, verb: []const u8, rest: []const []const u8, dry: bool) !c.Value {
    const action = std.meta.stringToEnum(enum { hash, sign, prepare, verify }, verb) orelse return error.UnknownCommand;
    if (rest.len != 1) return error.WrongArgumentCount;
    const a = cast.a;
    const message = try p.bytes(a, rest[0]);
    const value: c.Value = .{ .string = rest[0] };
    const preimage = intents.encodeTyped(account.version, cast.chain, account.address, intents.hashWords(&.{ p.hash("SafeMessage(bytes message)"), p.hash(message) }));
    if (action == .verify) return verifyMessage(cast, remote, account, args, value, message.len, &preimage);
    const typed_hash = p.hash(&preimage);
    if (action == .prepare) {
        const method: p.Function = .{ .name = "signMessage", .inputs = &.{"bytes"} };
        var call = try selfCall(a, account, method, &.{value});
        if (account.version.atLeast(.@"1.3.0")) {
            const book = try store.Registry.load(a);
            const library = try helper(remote, account, args, book, .sign_message, &.{ account.version, .@"1.4.1", .@"1.3.0" });
            call.to = library.address;
            call.operation = .delegatecall;
        }
        const result = try intents.Intent.prepare(remote, account, args, call);
        try remote.canonical();
        return result;
    }
    try args.finish();
    try remote.canonical();
    const typed = try @import("safe_transactions.zig").typed(a, "SafeMessage", try c.parse(a, "[{\"name\":\"message\",\"type\":\"bytes\"}]"), try intents.domain(a, account.version, cast.chain, account.address), try c.parse(a, try c.encode(a, .{ .message = value })));
    if (action == .sign) return intents.sign(cast, account, typed, typed_hash, dry);
    return c.parse(a, try c.encode(a, .{ .messageHash = try c.hex(a, typed_hash), .typedData = typed }));
}

fn verifyMessage(cast: *Cast, remote: *p.Remote, account: p.Account, args: *Args, message: c.Value, len: usize, preimage: *const [66]u8) !c.Value {
    const a = cast.a;
    const raw_signature = args.get("signature");
    const file = args.get("signatures-file");
    const use_hash = args.flag("message-hash");
    if (use_hash and (len != 32 or !account.version.atLeast(.@"1.3.0"))) return error.InvalidSafeMessageHash;
    if (raw_signature != null and file != null) return error.ConflictingArguments;
    try args.finish();
    if (use_hash and (try account.extension(remote, p.fallback_slot) orelse 0) == 0) return error.SafeFallbackHandlerRequired;
    // Older Safes use msg.sender and 1.5 uses an explicit executor for v=1
    // signatures. A neutral caller requires independent on-chain approval.
    const verifier: p.Address = 0;
    const typed_hash = p.hash(preimage);
    const signatures_hex = if (file) |path| try intents.pack(remote, account, try c.parse(a, try c.read(a, cast.io, path)), typed_hash, verifier) else raw_signature orelse "0x";
    const value: c.Value = .{ .string = signatures_hex };
    const hash: c.Value = .{ .string = try c.hex(a, typed_hash) };
    const method: p.Function, const values: []const c.Value = if (use_hash)
        .{ .{ .name = "isValidSignature", .inputs = &.{ "bytes32", "bytes" }, .outputs = &.{"bytes4"} }, &.{ message, value } }
    else if (c.eq(u8, signatures_hex, "0x"))
        .{ .{ .name = "signedMessages", .inputs = &.{"bytes32"}, .outputs = &.{"uint256"} }, &.{hash} }
    else if (account.version.atLeast(.@"1.5.0"))
        .{ .{ .name = "checkSignatures", .inputs = &.{ "address", "bytes32", "bytes" } }, &.{ try p.addr(a, verifier), hash, value } }
    else if (account.version.atLeast(.@"1.3.0"))
        .{ .{ .name = "checkSignatures", .inputs = &.{ "bytes32", "bytes", "bytes" } }, &.{ hash, if (account.version == .@"1.3.0") message else .{ .string = try abi.hex(a, preimage) }, value } }
    else
        .{ .{ .name = "isValidSignature", .inputs = &.{ "bytes", "bytes" }, .outputs = if (account.version == .@"0.1.0") &.{"bool"} else &.{"bytes4"} }, &.{ message, value } };
    const tx = try p.envelope(a, cast.chain, account.address, try method.data(a, values), verifier);
    const result = remote.simulate(method, tx, remote.block) catch |err| switch (remote.callFailure(err)) {
        .reverted => null,
        .out_of_gas => return error.RpcExecutionOutOfGas,
        .other => return err,
    };
    const valid = if (result) |decoded| blk: {
        if (c.eq(u8, method.name, "checkSignatures")) break :blk true;
        if (c.eq(u8, method.name, "signedMessages")) break :blk try p.uint(a, decoded[0]) != 0;
        if (decoded[0] == .bool) break :blk decoded[0].bool;
        break :blk c.eq(u8, try c.string(decoded[0]), if (use_hash) "0x1626ba7e" else "0x20c13b0b");
    } else false;
    try remote.canonical();
    return c.parse(a, try c.encode(a, .{ .valid = valid, .messageHash = hash }));
}

fn migrate(remote: *p.Remote, account: p.Account, args: *Args, rest: []const []const u8, historical: bool) !c.Value {
    if (rest.len != 1) return error.WrongArgumentCount;
    const a = remote.rpc.a;
    const target = try p.Version.parse(rest[0]);
    if (!target.atLeast(account.version)) return error.UnsupportedSafeMigration;
    const book = try store.Registry.load(a);
    const source = try book.identifySingleton(account);
    const l2 = std.meta.stringToEnum(enum { l1, l2 }, args.get("safe-variant") orelse if (source != null and source.?.l2) "l2" else "l1") orelse return error.InvalidSafeSingletonVariant;
    if (l2 == .l2 and !target.capabilities().safe_l2) return error.UnsupportedSafeCapability;
    const role: store.Role = if (l2 == .l2) .singleton_l2 else .singleton;
    const era = source != null and source.?.variant == .zksync;
    const variant: store.Variant = if (args.get("safe-deployment")) |raw|
        std.meta.stringToEnum(store.Variant, raw) orelse return error.InvalidSafeDeploymentVariant
    else if (era)
        .zksync
    else if (try book.find(role, target, remote.rpc.chain, .canonical) != null)
        .canonical
    else
        .eip155;
    if (source != null and era != (variant == .zksync)) return error.UnsupportedSafeMigration;
    const singleton = try book.require(role, target, remote.rpc.chain, variant);
    try singleton.verify(remote);
    if (singleton.address == account.singleton) return error.SafeSingletonAlreadySelected;
    const replace_handler = args.flag("with-fallback-handler");
    const call = if (!account.version.atLeast(.@"1.3.0") and !replace_handler) blk: {
        break :blk try selfCall(a, account, .{ .name = "changeMasterCopy", .inputs = &.{"address"} }, &.{try p.addr(a, singleton.address)});
    } else if (try book.find(.migration, target, remote.rpc.chain, variant)) |library| blk: {
        try library.verify(remote);
        const getter: p.Function = .{ .name = if (l2 == .l2) "SAFE_L2_SINGLETON" else "SAFE_SINGLETON", .outputs = &.{"address"} };
        if (try p.safeAddress(try remote.first(library.address, getter, &.{})) != singleton.address) return error.SafeSingletonMismatch;
        if (replace_handler) {
            const fallback = try book.require(.fallback_handler, target, remote.rpc.chain, variant);
            try fallback.verify(remote);
            if (try p.safeAddress(try remote.first(library.address, .{ .name = "SAFE_FALLBACK_HANDLER", .outputs = &.{"address"} }, &.{})) != fallback.address) return error.SafeCodeHashMismatch;
        }
        const method: p.Function = .{ .name = if (l2 == .l2)
            if (replace_handler) "migrateL2WithFallbackHandler" else "migrateL2Singleton"
        else if (replace_handler) "migrateWithFallbackHandler" else "migrateSingleton" };
        break :blk intents.Call{ .to = library.address, .operation = .delegatecall, .data = try method.data(a, &.{}) };
    } else if (target == .@"1.3.0" and account.version == target and l2 == .l2 and !replace_handler) blk: {
        try firstMigrationNonce(account.nonce, @import("json_inputs.zig").peek(args.*, "safe-nonce"));
        if (historical) {
            const tx = try p.envelope(a, remote.rpc.chain, account.address, try p.nonce_call.data(a, &.{}), null);
            const nonce = (try remote.simulate(p.nonce_call, tx, .{ .string = "latest" }))[0];
            try firstMigrationNonce(try p.uint(a, nonce), null);
        }
        const library = try book.require(.l2_migration, .@"1.4.1", remote.rpc.chain, if (variant == .zksync) .zksync else .canonical);
        try library.verify(remote);
        const method: p.Function = .{ .name = "migrateToL2", .inputs = &.{"address"} };
        break :blk intents.Call{ .to = library.address, .operation = .delegatecall, .data = try method.data(a, &.{try p.addr(a, singleton.address)}) };
    } else return error.UnsupportedSafeMigration;
    const result = try intents.Intent.prepare(remote, account, args, call);
    try remote.canonical();
    return result;
}

fn firstMigrationNonce(live: u256, selected: ?[]const u8) !void {
    if (live != 0 or (if (selected) |raw| try c.word(raw) else 0) != 0) return error.SafeMigrationRequiresZeroNonce;
}

test "first-transaction L2 migration requires both current and selected nonce zero" {
    try firstMigrationNonce(0, null);
    try firstMigrationNonce(0, "0x0");
    try std.testing.expectError(error.SafeMigrationRequiresZeroNonce, firstMigrationNonce(0, "1"));
    try std.testing.expectError(error.SafeMigrationRequiresZeroNonce, firstMigrationNonce(1, "0"));
}

test "AuthAccount deposit preview rejects value before connecting to RPC" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const safe = "0x1234567890123456789012345678901234567890";
    var cast: Cast = .{ .a = a, .io = std.testing.io, .env = &env, .auth = .{ .profile = .null, .registry = "" }, .no_broadcast = true };
    var args = try Args.parse(a, &.{ "safes", "deposit", safe, "--value", "1" });
    var report: intents.Report = .{ .path = null };
    try std.testing.expectError(error.AuthProtocolCallCannotCarryValue, run(&cast, &args, .deposit, &.{safe}, true, &report));
}
