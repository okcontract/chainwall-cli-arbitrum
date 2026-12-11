const std = @import("std");
const c = @import("common.zig");
const p = @import("safe_protocol.zig");
const abi = @import("abi_codec.zig");
const signatures = @import("safe_transactions.zig");
const rpc = @import("rpc.zig");
const fees = @import("transaction_fees.zig");
const Args = @import("args.zig").Args;
const Cast = @import("cast.zig").Cast;

pub const Operation = enum(u8) { call, delegatecall, create };

pub const Call = struct {
    to: p.Address,
    value: u256 = 0,
    data: []const u8 = "0x",
    operation: Operation = .call,

    pub fn read(a: c.A, value: c.Value) !Call {
        const operation = try p.uint(a, try p.field(value, "operation"));
        const call: Call = .{
            .to = try p.address(try p.text(value, "to")),
            .value = try p.uint(a, try p.field(value, "value")),
            .data = try p.text(value, "data"),
            .operation = std.enums.fromInt(Operation, operation) orelse return error.InvalidSafeOperation,
        };
        try call.validate(a);
        return call;
    }

    pub fn options(a: c.A, io: std.Io, args: *Args, to: p.Address) !Call {
        const raw = args.get("data");
        const file = args.get("data-file");
        if (raw != null and file != null) return error.ConflictingArguments;
        const call: Call = .{
            .to = to,
            .value = try @import("amounts.zig").native(args.get("value") orelse "0"),
            .data = if (file) |path| c.trim(try c.read(a, io, path)) else raw orelse "0x",
            .operation = std.meta.stringToEnum(Operation, args.get("operation") orelse "call") orelse return error.InvalidSafeOperation,
        };
        try call.validate(a);
        return call;
    }

    fn validate(call: Call, a: c.A) !void {
        a.free(try p.bytes(a, call.data));
        if (call.operation == .delegatecall and call.value != 0) return error.SafeDelegateCallValue;
        if (call.operation == .create and (call.value != 0 or call.to != 0 or c.eq(u8, call.data, "0x"))) return error.InvalidSafeCreateCall;
    }

    pub fn checkVersion(call: Call, version: p.Version) !void {
        if (call.operation == .create and !version.capabilities().native_create) return error.UnsupportedSafeCapability;
    }

    pub fn values(call: Call, a: c.A) ![4]c.Value {
        return .{ try p.addr(a, call.to), try abi.uint(a, call.value), .{ .string = call.data }, try abi.uint(a, @backingInt(call.operation)) };
    }
};

const tx_types = [_][]const u8{ "address", "uint256", "bytes", "uint8", "uint256", "uint256", "uint256", "address", "address", "uint256" };
const hash_call: p.Function = .{ .name = "getTransactionHash", .inputs = &tx_types, .outputs = &.{"bytes32"} };
const exec_types = tx_types[0..9].* ++ [_][]const u8{"bytes"};
const exec_call: p.Function = .{ .name = "execTransaction", .inputs = &exec_types, .outputs = &.{"bool"} };
const approve_call: p.Function = .{ .name = "approveHash", .inputs = &.{"bytes32"} };
const approved_hashes: p.Function = .{ .name = "approvedHashes", .inputs = &.{ "address", "bytes32" }, .outputs = &.{"uint256"} };

pub const Gas = struct {
    safe: u256 = 0,
    base: u256 = 0,
    price: u256 = 0,
    token: p.Address = 0,
    receiver: p.Address = 0,

    fn read(a: c.A, value: c.Value) !Gas {
        return .{
            .safe = try p.uint(a, try p.field(value, "safeTxGas")),
            .base = try p.uint(a, try p.field(value, "baseGas")),
            .price = try p.uint(a, try p.field(value, "gasPrice")),
            .token = try p.address(try p.text(value, "gasToken")),
            .receiver = try p.address(try p.text(value, "refundReceiver")),
        };
    }

    fn options(args: *Args) !Gas {
        return .{
            .safe = try c.word(args.get("safe-tx-gas") orelse "0"),
            .base = try c.word(args.get("safe-base-gas") orelse "0"),
            .price = try c.word(args.get("safe-gas-price") orelse "0"),
            .token = if (args.get("safe-gas-token")) |value| try p.address(value) else 0,
            .receiver = if (args.get("safe-refund-receiver")) |value| try p.address(value) else 0,
        };
    }
};

pub const Intent = struct {
    chain: u64,
    safe: p.Address,
    version: p.Version,
    singleton: p.Address,
    proxy_hash: u256,
    singleton_hash: u256,
    nonce: u256,
    call: Call,
    gas: Gas,

    pub fn prepare(remote: *p.Remote, account: p.Account, args: *Args, call: Call) !c.Value {
        const a = remote.rpc.a;
        const intent: Intent = .{
            .chain = remote.rpc.chain,
            .safe = account.address,
            .version = account.version,
            .singleton = account.singleton,
            .proxy_hash = account.proxy_hash,
            .singleton_hash = account.singleton_hash,
            .nonce = if (args.get("safe-nonce")) |value| try c.word(value) else account.nonce,
            .call = call,
            .gas = try Gas.options(args),
        };
        try args.finish();
        try call.validate(a);
        try intent.check(remote, account, false);
        return intent.document(a, account.threshold);
    }

    fn read(a: c.A, input: c.Value) !Intent {
        if (try p.uint(a, try p.field(input, "schemaVersion")) != 1) return error.UnsupportedSafeDocumentVersion;
        const call = try p.field(input, "safeTransaction");
        const intent: Intent = .{
            .chain = std.math.cast(u64, try p.uint(a, try p.field(input, "chainId"))) orelse return error.InvalidChainId,
            .safe = try p.address(try p.text(input, "safe")),
            .version = try p.Version.parse(try p.text(input, "safeVersion")),
            .singleton = try p.address(try p.text(input, "singleton")),
            .proxy_hash = try p.digest(try p.text(input, "proxyCodeHash")),
            .singleton_hash = try p.digest(try p.text(input, "singletonCodeHash")),
            .nonce = try p.uint(a, try p.field(input, "safeNonce")),
            .call = try Call.read(a, call),
            .gas = try Gas.read(a, call),
        };
        if (try intent.hash(a) != try p.digest(try p.text(input, "transactionHash"))) return error.SafeTransactionMismatch;
        return intent;
    }

    fn document(intent: Intent, a: c.A, threshold: u256) !c.Value {
        return c.parse(a, try c.encode(a, .{
            .schemaVersion = 1,
            .chainId = intent.chain,
            .safe = try p.addressText(a, intent.safe),
            .safeVersion = @tagName(intent.version),
            .singleton = try p.addressText(a, intent.singleton),
            .proxyCodeHash = try c.hex(a, intent.proxy_hash),
            .singletonCodeHash = try c.hex(a, intent.singleton_hash),
            .safeNonce = try abi.uint(a, intent.nonce),
            .threshold = try abi.uint(a, threshold),
            .transactionHash = try c.hex(a, try intent.hash(a)),
            .safeTransaction = try intent.message(a, false),
            .typedData = try intent.typedData(a),
        }));
    }

    fn values(intent: Intent, a: c.A) ![10]c.Value {
        return (try intent.call.values(a)) ++ .{
            try abi.uint(a, intent.gas.safe), try abi.uint(a, intent.gas.base),   try abi.uint(a, intent.gas.price),
            try p.addr(a, intent.gas.token),  try p.addr(a, intent.gas.receiver), try abi.uint(a, intent.nonce),
        };
    }

    fn names(intent: Intent, typed: bool) [10][]const u8 {
        return .{ "to", "value", "data", "operation", "safeTxGas", if (typed and intent.version == .@"0.1.0") "dataGas" else "baseGas", "gasPrice", "gasToken", "refundReceiver", "nonce" };
    }

    fn message(intent: Intent, a: c.A, typed: bool) !c.Value {
        const fields = intent.names(typed);
        var out: c.Value = .{ .object = .empty };
        const values_ = try intent.values(a);
        const count: usize = if (typed) fields.len else fields.len - 1;
        for (fields[0..count], values_[0..count]) |name, value| try out.object.put(a, name, value);
        return out;
    }

    fn typedData(intent: Intent, a: c.A) !c.Value {
        const fields = intent.names(true);
        var items = std.json.Array.init(a);
        for (fields, tx_types) |name, kind| try items.append(try c.parse(a, try c.encode(a, .{ .name = name, .type = kind })));
        return signatures.typed(a, "SafeTx", .{ .array = items }, try domain(a, intent.version, intent.chain, intent.safe), try intent.message(a, true));
    }

    fn hash(intent: Intent, a: c.A) !u256 {
        const data = try p.bytes(a, intent.call.data);
        defer a.free(data);
        const type_hash = if (intent.version == .@"0.1.0")
            p.hash("SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 dataGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)")
        else
            p.hash("SafeTx(address to,uint256 value,bytes data,uint8 operation,uint256 safeTxGas,uint256 baseGas,uint256 gasPrice,address gasToken,address refundReceiver,uint256 nonce)");
        const words = [_]u256{ type_hash, intent.call.to, intent.call.value, p.hash(data), @backingInt(intent.call.operation), intent.gas.safe, intent.gas.base, intent.gas.price, intent.gas.token, intent.gas.receiver, intent.nonce };
        return digest(intent.version, intent.chain, intent.safe, hashWords(&words));
    }

    fn check(intent: Intent, remote: *p.Remote, account: p.Account, current: bool) !void {
        const a = remote.rpc.a;
        try intent.call.checkVersion(account.version);
        if (intent.chain != remote.rpc.chain) return error.SafeChainMismatch;
        if (intent.safe != account.address or intent.version != account.version or intent.singleton != account.singleton or
            intent.proxy_hash != account.proxy_hash or intent.singleton_hash != account.singleton_hash) return error.SafeSingletonMismatch;
        if (intent.nonce < account.nonce or (current and intent.nonce != account.nonce)) return error.SafeNonceMismatch;
        const hash_on_chain = try p.digest(try c.string(try remote.first(intent.safe, hash_call, &(try intent.values(a)))));
        if (hash_on_chain != try intent.hash(a)) return error.SafeTransactionMismatch;
    }
};

pub fn hashWords(words: []const u256) u256 {
    var keccak = std.crypto.hash.sha3.Keccak256.init(.{});
    for (words) |word| {
        var raw: [32]u8 = undefined;
        std.mem.writeInt(u256, &raw, word, .big);
        keccak.update(&raw);
    }
    return std.mem.readInt(u256, &keccak.finalResult(), .big);
}

pub fn digest(version: p.Version, chain: u64, safe: p.Address, struct_hash: u256) u256 {
    return p.hash(&encodeTyped(version, chain, safe, struct_hash));
}

pub fn encodeTyped(version: p.Version, chain: u64, safe: p.Address, struct_hash: u256) [66]u8 {
    const separator = if (version.capabilities().chain_domain)
        hashWords(&.{ p.hash("EIP712Domain(uint256 chainId,address verifyingContract)"), chain, safe })
    else
        hashWords(&.{ p.hash("EIP712Domain(address verifyingContract)"), safe });
    var raw: [66]u8 = undefined;
    raw[0..2].* = .{ 0x19, 0x01 };
    std.mem.writeInt(u256, raw[2..34], separator, .big);
    std.mem.writeInt(u256, raw[34..66], struct_hash, .big);
    return raw;
}

pub fn domain(a: c.A, version: p.Version, chain: u64, safe: p.Address) !c.Value {
    return c.parse(a, try c.encode(a, .{ .chainId = if (version.capabilities().chain_domain) chain else null, .verifyingContract = try p.addressText(a, safe) }));
}

pub fn signer(cast: *Cast, preview: bool) !p.Address {
    return p.address(if (preview) try cast.callerAddress() else try cast.signerAddress());
}

pub fn sign(cast: *Cast, account: p.Account, typed_data: c.Value, tx_hash: u256, dry: bool) !c.Value {
    const a = cast.a;
    const owner = try signer(cast, dry);
    if (!account.hasOwner(owner)) return error.SafeSignerNotOwner;
    if (cast.auth != null and !account.version.atLeast(.@"1.5.0")) return error.SafeLegacyContractSignature;
    return c.parse(a, try c.encode(a, .{
        .signer = try p.addressText(a, owner),
        .signatureType = if (cast.auth != null) "contract" else "eoa",
        .transactionHash = try c.hex(a, tx_hash),
        .typedData = typed_data,
        .signature = if (dry) c.Value.null else c.Value{ .string = try cast.signTypedData(typed_data) },
    }));
}

fn approved(remote: *p.Remote, safe: p.Address, owner: p.Address, tx_hash: u256) !bool {
    const a = remote.rpc.a;
    return try p.uint(a, try remote.first(safe, approved_hashes, &.{ try p.addr(a, owner), .{ .string = try c.hex(a, tx_hash) } })) != 0;
}

pub fn pack(remote: *p.Remote, account: p.Account, input: c.Value, tx_hash: u256, sender: p.Address) ![]const u8 {
    const a = remote.rpc.a;
    if (input != .array) return error.InvalidSafeSignatures;
    if (input.array.items.len < account.threshold) return error.SafeSignaturesBelowThreshold;
    if (input.array.items.len > account.owners.len) return error.InvalidSafeSignatures;
    const entries = try a.alloc(signatures.Signature, input.array.items.len);
    for (input.array.items, entries) |entry, *out| {
        if (try p.digest(try p.text(entry, "transactionHash")) != tx_hash) return error.SafeTransactionMismatch;
        const owner = try p.address(try p.text(entry, "signer"));
        if (!account.hasOwner(owner)) return error.SafeSignerNotOwner;
        const kind = if (c.field(entry, "signatureType")) |value| try c.string(value) else "eoa";
        const entry_bytes = c.field(entry, "signature") orelse .null;
        if (c.eq(u8, kind, "approved")) {
            if (entry_bytes != .null or sender == owner) return error.InvalidSafeApprovalSignature;
            if (!try approved(remote, account.address, owner, tx_hash)) return error.SafeHashNotApproved;
            out.* = .{ .address = owner, .signature = &.{}, .kind = .approved };
            continue;
        }
        const raw = try p.bytes(a, try c.string(entry_bytes));
        if (c.eq(u8, kind, "contract")) {
            out.* = .{ .address = owner, .signature = raw, .kind = .contract };
            continue;
        }
        if (raw.len != 65) return error.InvalidSafeSignatures;
        const recovery = &raw[64];
        if (recovery.* <= 1) recovery.* += 27;
        if (c.eq(u8, kind, "eth-sign")) {
            if (!account.version.atLeast(.@"1.1.0")) return error.UnsupportedSafeSignatureType;
            if (recovery.* == 27 or recovery.* == 28) recovery.* += 4;
            if (recovery.* != 31 and recovery.* != 32) return error.InvalidSafeSignatures;
        } else if (!c.eq(u8, kind, "eoa") or (recovery.* != 27 and recovery.* != 28)) return error.InvalidSafeSignatures;
        out.* = .{ .address = owner, .signature = raw, .kind = .ecdsa };
    }
    return signatures.encodeSignatures(a, entries);
}

pub fn requireDirectRelay(cast: *const Cast) !void {
    if (cast.auth != null) return error.SafeAuthSubmissionUnsupported;
}

pub fn relayEnvelope(cast: *const Cast, safe: p.Address, data: []const u8, sender: ?p.Address) !c.Value {
    var tx = try p.envelope(cast.a, cast.chain, safe, data, sender);
    if (cast.nonce) |nonce| try tx.object.put(cast.a, "nonce", .{ .string = try rpc.quantity(cast.a, nonce) });
    try cast.fees.overlay(cast.a, &tx);
    return tx;
}

pub const ExpectedResult = enum { abi_result, success_flag };

fn simulationError(cast: *Cast, remote: *p.Remote, expected: ExpectedResult, err: anyerror) anyerror {
    switch (remote.callFailure(err)) {
        .out_of_gas => return error.RpcExecutionOutOfGas,
        .other => return err,
        .reverted => if (expected == .abi_result) return err,
    }
    const detail = c.field(remote.rpc.last_error.?, "detail") orelse .null;
    const code = c.field(detail, "safeCode") orelse .null;
    if (code == .string) cast.diagnostic = cast.a.print("Safe reverted with {s}.", .{code.string}) catch |format_err| return format_err;
    return error.SafeExecutionSimulationFailed;
}

pub fn checkCall(cast: *Cast, remote: *p.Remote, method: p.Function, tx: c.Value, expected: ExpectedResult) ![]const c.Value {
    const result = remote.simulate(method, tx, remote.block) catch |err| return simulationError(cast, remote, expected, err);
    if (expected == .success_flag and !result[0].bool) return error.SafeExecutionSimulationFailed;
    return result;
}

pub fn simulateRelay(cast: *Cast, remote: *p.Remote, method: p.Function, tx: *c.Value, expected: ExpectedResult) ![]const c.Value {
    const a = cast.a;
    const from = c.field(tx.*, "from") orelse .null;
    if (from == .null) {
        // A deployment preview can inspect the factory before choosing a payer.
        if (cast.fees.gas_limit) |limit| try fees.validateGasLimit(limit, try fees.maxGasLimit(&remote.rpc));
        var call = tx.*;
        call.object = try tx.object.clone(a);
        for ([_][]const u8{ "type", "gasPrice", "maxFeePerGas", "maxPriorityFeePerGas" }) |key| _ = call.object.orderedRemove(key);
        return checkCall(cast, remote, method, call, expected);
    }
    const quote = try fees.prices(&remote.rpc, cast.fees);
    cast.fees = .{
        .gas_limit = cast.fees.gas_limit,
        .legacy = quote.legacy,
        .gas_price = if (quote.legacy) quote.maximum else null,
        .max_fee = if (quote.legacy) null else quote.maximum,
        .priority_fee = if (quote.legacy) null else quote.priority,
    };
    try cast.fees.overlay(a, tx);
    if (cast.fees.gas_limit) |limit| {
        try fees.validateGasLimit(limit, quote.max_gas);
        return checkCall(cast, remote, method, tx.*, expected);
    }

    // An unbounded eth_call can charge the sender against the node's gas cap.
    // Start at the estimate and test the method at an affordable limit.
    const estimated = remote.request("eth_estimateGas", &.{ try remote.rpcEnvelope(tx.*), remote.block }) catch |err| return simulationError(cast, remote, expected, err);
    const estimate = try rpc.integer(a, estimated);
    var maximum = quote.max_gas;
    try fees.validateGasLimit(estimate, maximum);
    if (quote.maximum != 0) {
        const balance = try p.uint(a, try remote.request("eth_getBalance", &.{ from, remote.block }));
        const value = try p.uint(a, try p.field(tx.*, "value"));
        maximum = @intCast(@min(maximum, (balance -| value) / quote.maximum));
        if (estimate > maximum) return error.InsufficientSafeRelayBalance;
    }
    var limit = try fees.gasLimit(estimate, null, maximum);
    while (true) {
        try tx.object.put(a, "gas", .{ .string = try rpc.quantity(a, limit) });
        const diagnostic = cast.diagnostic;
        const result = checkCall(cast, remote, method, tx.*, expected) catch |err| {
            if (limit == maximum or (err != error.RpcExecutionOutOfGas and err != error.SafeExecutionSimulationFailed)) return err;
            cast.diagnostic = diagnostic;
            limit = @min(limit *| 2, maximum);
            continue;
        };
        cast.fees.gas_limit = limit;
        return result;
    }
}

pub const Report = struct {
    path: ?[]const u8,
    reserved: bool = false,
    receipts: std.ArrayList(c.Value) = .empty,

    pub fn write(report: *Report, cast: *const Cast, value: anytype) !void {
        const path = report.path orelse return;
        try c.write(cast.io, path, try c.encode(cast.a, value), report.reserved);
        report.reserved = true;
    }
};

pub fn submit(cast: *Cast, report: *Report, tx: c.Value) !c.Value {
    try requireDirectRelay(cast);
    if (cast.block != null) return error.TransactionRequiresLatestBlock;
    if (cast.no_broadcast) return error.PreviewCannotBroadcast;
    var scoped = cast.*;
    scoped.instance = try p.text(tx, "to");
    scoped.from = try p.text(tx, "from");
    scoped.checked = true;
    const data = try p.text(tx, "data");
    const amount = try p.uint(cast.a, try p.field(tx, "value"));
    const value = if (amount == 0) null else try cast.a.print("{d}", .{amount});
    defer cast.diagnostic = scoped.diagnostic;
    try report.write(cast, .{ .state = "prepared", .transaction = tx, .receipts = report.receipts.items });
    const receipt = try scoped.send(data, value);
    if (report.path != null) {
        try report.receipts.append(cast.a, try c.parse(cast.a, try c.encode(cast.a, .{ .chainId = cast.chain, .receipt = receipt })));
        try report.write(cast, .{ .state = "mined", .transaction = tx, .receipt = receipt, .receipts = report.receipts.items });
    }
    return receipt;
}

const review = @import("safe_review.zig");
const decode = @import("transaction_decode.zig");
pub const Action = enum { review, sign, approve, simulate, execute };
pub const ActionResult = union(enum) { review: review.Review, document: c.Value };

pub fn run(cast: *Cast, args: *Args, action: Action, path: []const u8, dry: bool, report: *Report, human: bool) !ActionResult {
    const a = cast.a;
    const signatures_file = if (action == .simulate or action == .execute) args.get("signatures-file") orelse return error.SafeSignaturesFileRequired else null;
    const owner_action = action == .sign or action == .approve;
    const expected_hash = if (owner_action) args.get("expect-hash") else null;
    const abis = if (action == .review or owner_action) try decode.localAbis(a, cast.io, args) else decode.Abis.empty;
    try args.finish();
    if (action != .sign and action != .review) try requireDirectRelay(cast);
    const intent = try Intent.read(a, try c.parse(a, try c.read(a, cast.io, path)));
    if (intent.chain != cast.chain) return error.SafeChainMismatch;
    const tx_hash = try intent.hash(a);
    if (expected_hash) |raw| if (try p.digest(raw) != tx_hash) return error.SafeReviewHashMismatch;
    const preview = dry or action == .simulate or action == .review;
    if (!preview and cast.block != null) return error.TransactionRequiresLatestBlock;
    var remote: p.Remote = undefined;
    try remote.open(cast);
    defer remote.deinit();
    const account = try p.Account.read(&remote, intent.safe);
    try intent.check(&remote, account, action == .execute or action == .simulate);
    if (action == .review or (owner_action and human)) {
        const verified = try review.build(&remote, account, intent, tx_hash, abis);
        try remote.canonical();
        if (action == .review) return .{ .review = verified };
        try std.Io.File.stderr().writeStreamingAll(cast.io, try verified.text(a));
    }
    if (action == .sign) {
        if (!human) try remote.canonical();
        return .{ .document = try sign(cast, account, try intent.typedData(a), tx_hash, dry) };
    }
    const sender = try signer(cast, preview);
    if (action == .approve) {
        if (!account.hasOwner(sender)) return error.SafeSignerNotOwner;
        const data = try approve_call.data(a, &.{.{ .string = try c.hex(a, tx_hash) }});
        var tx = try relayEnvelope(cast, intent.safe, data, sender);
        _ = try simulateRelay(cast, &remote, approve_call, &tx, .abi_result);
        try remote.canonical();
        const receipt = if (dry) c.Value.null else try submit(cast, report, tx);
        if (!dry) {
            try remote.pinReceipt(receipt);
            if (!try approved(&remote, intent.safe, sender, tx_hash)) return error.SafeHashNotApproved;
            try remote.canonical();
        }
        return .{ .document = try c.parse(a, try c.encode(a, .{
            .signer = try p.addressText(a, sender),
            .signatureType = "approved",
            .transactionHash = try c.hex(a, tx_hash),
            .transaction = tx,
            .receipt = receipt,
        })) };
    }
    const signatures_hex = try pack(&remote, account, try c.parse(a, try c.read(a, cast.io, signatures_file.?)), tx_hash, sender);
    var values_ = try intent.values(a);
    values_[9] = .{ .string = signatures_hex };
    const data = try exec_call.data(a, &values_);
    var tx = try relayEnvelope(cast, intent.safe, data, sender);
    _ = try simulateRelay(cast, &remote, exec_call, &tx, .success_flag);
    try remote.canonical();
    const receipt = if (preview) c.Value.null else try submit(cast, report, tx);
    if (!preview) try verifyReceipt(a, intent.version, intent.safe, tx_hash, receipt);
    return .{ .document = try c.parse(a, try c.encode(a, .{ .transactionHash = try c.hex(a, tx_hash), .safeNonce = try abi.uint(a, intent.nonce), .transaction = tx, .receipt = receipt })) };
}

fn verifyReceipt(a: c.A, version: p.Version, safe: p.Address, expected: u256, receipt: c.Value) !void {
    switch (version.capabilities().execution_event) {
        .success_in_data => try signatures.verifySuccess(a, receipt, safe, expected, .in_data),
        .indexed_success => try signatures.verifySuccess(a, receipt, safe, expected, .indexed),
        .failure_only => for (try p.logsFrom(a, receipt, safe, p.hash("ExecutionFailed(bytes32)"))) |log| {
            const topics = (try p.field(log, "topics")).array.items;
            const data = try p.bytes(a, try p.text(log, "data"));
            defer a.free(data);
            if (topics.len != 1 or data.len != 32) return error.InvalidSafeExecutionEvent;
            if (std.mem.readInt(u256, data[0..32], .big) == expected) return error.SafeExecutionFailed;
        },
    }
}

test "Safe EIP-712 domains and transaction fields follow the contract release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var intent: Intent = .{ .chain = 1, .safe = 42, .version = .@"0.1.0", .singleton = 33, .proxy_hash = 12, .singleton_hash = 13, .nonce = 2, .call = .{ .to = 34, .data = "0x1234" }, .gas = .{} };
    const first = try intent.hash(a);
    const old = try intent.typedData(a);
    try std.testing.expect(c.field(try p.field(old, "domain"), "chainId") == null);
    try std.testing.expect(c.field(try p.field(old, "message"), "dataGas") != null);
    intent.chain = 42161;
    try std.testing.expectEqual(first, try intent.hash(a));
    intent.version = .@"1.0.0";
    try std.testing.expect(first != try intent.hash(a));
    intent.version = .@"1.3.0";
    const modern = try intent.hash(a);
    intent.chain = 1;
    try std.testing.expect(modern != try intent.hash(a));
    try std.testing.expectEqualStrings("baseGas", intent.names(true)[5]);
    const document = try intent.document(a, 1);
    try std.testing.expectEqual(try intent.hash(a), try (try Intent.read(a, document)).hash(a));
    var changed = try p.field(document, "safeTransaction");
    try changed.object.put(a, "value", try abi.uint(a, 1));
    try std.testing.expectError(error.SafeTransactionMismatch, Intent.read(a, document));
}

test "regular Safe execution receipts distinguish legacy failure and both success layouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const expected = try c.hex(a, 54);
    const emitter = try p.addressText(a, 42);
    const success = try c.hex(a, p.hash("ExecutionSuccess(bytes32,uint256)"));
    const failure = try c.hex(a, p.hash("ExecutionFailed(bytes32)"));
    const payment = try c.hex(a, 7);
    const legacy = try c.parse(a, "{\"logs\":[]}");
    try verifyReceipt(a, .@"0.1.0", 42, 54, legacy);
    const failed = try c.parse(a, try c.encode(a, .{ .logs = .{.{ .address = emitter, .topics = .{failure}, .data = expected }} }));
    try std.testing.expectError(error.SafeExecutionFailed, verifyReceipt(a, .@"1.0.0", 42, 54, failed));
    try verifyReceipt(a, .@"1.0.0", 42, 55, failed);
    const in_data = try c.parse(a, try c.encode(a, .{ .logs = .{.{ .address = emitter, .topics = .{success}, .data = try a.print("{s}{s}", .{ expected, payment[2..] }) }} }));
    try verifyReceipt(a, .@"1.3.0", 42, 54, in_data);
    const indexed = try c.parse(a, try c.encode(a, .{ .logs = .{.{ .address = emitter, .topics = .{ success, expected }, .data = payment }} }));
    try verifyReceipt(a, .@"1.4.1", 42, 54, indexed);
    try std.testing.expectError(error.SafeExecutionFailed, verifyReceipt(a, .@"1.5.0", 42, 55, indexed));
}

test "Safe relay estimates first and retries the inner call within the relayer balance" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mock = @import("test_rpc.zig");
    const prefix = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":";
    const suffix = "}]";
    const zero_digits: [64]u8 = @splat('0');
    const one_word = "0x" ++ zero_digits[0..63].* ++ "1";
    const head = "{\"number\":\"0x1\",\"hash\":\"" ++ one_word ++ "\",\"timestamp\":\"0x1\",\"gasLimit\":\"0x1000000\",\"baseFeePerGas\":\"0x64\"}";
    const inner_success = "\"" ++ one_word ++ "\"";
    const inner_failure = "\"0x" ++ zero_digits ++ "\"";
    const balance = try a.print("\"0x{x}\"", .{202 * 100_000});
    const replies = [_]mock.Reply{
        .{ .body = prefix ++ "\"0x1\"" ++ suffix },
        .{ .body = prefix ++ head ++ suffix },
        .{ .body = prefix ++ head ++ suffix },
        .{ .body = prefix ++ "\"0x2\"" ++ suffix, .request_contains = "eth_maxPriorityFeePerGas" },
        .{ .body = prefix ++ "\"0x6000\"" ++ suffix, .request_contains = "eth_estimateGas" },
        .{ .body = try std.mem.concat(a, u8, &.{ prefix, balance, suffix }), .request_contains = "eth_getBalance" },
        .{ .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"out of gas\"}}]", .request_contains = "\"gas\": \"0x7334\"" },
        .{ .body = prefix ++ inner_failure ++ suffix, .request_contains = "\"gas\": \"0xe668\"" },
        .{ .body = prefix ++ inner_success ++ suffix, .request_contains = "\"gas\": \"0x186a0\"" },
    };
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var cast: Cast = .{ .a = a, .io = std.testing.io, .env = &env, .rpc = try server.url(a), .chain = 1, .nonce = 12 };
    var remote: p.Remote = undefined;
    try remote.open(&cast);
    defer remote.deinit();
    var tx = try relayEnvelope(&cast, 42, "0xabcd", 43);
    _ = try simulateRelay(&cast, &remote, exec_call, &tx, .success_flag);
    try std.testing.expectEqual(@as(?u64, 100_000), cast.fees.gas_limit);
    try std.testing.expectEqual(@as(u256, 100_000), try p.uint(a, try p.field(tx, "gas")));
    try std.testing.expectEqualStrings("0xca", try p.text(tx, "maxFeePerGas"));
    try std.testing.expectEqualStrings("0x2", try p.text(tx, "maxPriorityFeePerGas"));
    try std.testing.expectEqualStrings("0xc", try p.text(tx, "nonce"));
    var argv: std.ArrayList([]const u8) = .empty;
    try cast.fees.append(a, &argv);
    for ([_][]const u8{ "--gas-limit", "100000", "--gas-price", "202", "--priority-gas-price", "2" }, argv.items) |expected, actual| try std.testing.expectEqualStrings(expected, actual);
    try serving.await(std.testing.io);
}
