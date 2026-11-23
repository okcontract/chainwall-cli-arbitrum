const std = @import("std");
const c = @import("common.zig");
const abi = @import("abi_codec.zig");
const p = @import("safe_protocol.zig");
const Client = @import("contract_client.zig").Client;
fn required(value: c.Value, name: []const u8) !c.Value {
    return c.field(value, name) orelse error.InvalidSafeTransaction;
}

pub const SuccessLayout = enum { in_data, indexed, either };

fn decodeSuccess(a: c.A, log: c.Value) !struct { hash: u256, layout: SuccessLayout } {
    const topics = (try p.field(log, "topics")).array.items;
    const data = try abi.unhex(a, try p.text(log, "data"));
    defer a.free(data);
    if (topics.len == 1 and data.len == 64) return .{ .hash = std.mem.readInt(u256, data[0..32], .big), .layout = .in_data };
    if (topics.len == 2 and data.len == 32) return .{ .hash = try p.digest(try c.string(topics[1])), .layout = .indexed };
    return error.InvalidSafeExecutionEvent;
}

/// Require one success for the intended hash. Nested executions of another
/// Safe transaction can emit their own success in the same receipt.
pub fn verifySuccess(a: c.A, receipt: c.Value, safe: p.Address, expected: u256, layout: SuccessLayout) !void {
    var found = false;
    for (try p.logsFrom(a, receipt, safe, p.hash("ExecutionSuccess(bytes32,uint256)"))) |log| {
        const event = try decodeSuccess(a, log);
        if (event.hash != expected) continue;
        if (layout != .either and event.layout != layout) return error.InvalidSafeExecutionEvent;
        if (found) return error.SafeTransactionMismatch;
        found = true;
    }
    if (!found) return error.SafeExecutionFailed;
}
pub fn typed(a: c.A, primary: []const u8, fields: c.Value, domain: c.Value, message: c.Value) !c.Value {
    var types: c.Value = .{ .object = .empty };
    const safe = c.eq(u8, primary, "SafeTx") or c.eq(u8, primary, "SafeMessage");
    const domain_fields = if (!safe)
        "[{\"name\":\"name\",\"type\":\"string\"},{\"name\":\"version\",\"type\":\"string\"},{\"name\":\"chainId\",\"type\":\"uint256\"},{\"name\":\"verifyingContract\",\"type\":\"address\"}]"
    else if (c.field(domain, "chainId") != null)
        "[{\"name\":\"chainId\",\"type\":\"uint256\"},{\"name\":\"verifyingContract\",\"type\":\"address\"}]"
    else
        "[{\"name\":\"verifyingContract\",\"type\":\"address\"}]";
    try types.object.put(a, "EIP712Domain", try c.parse(a, domain_fields));
    try types.object.put(a, primary, fields);
    return c.parse(a, try c.encode(a, .{ .types = types, .primaryType = primary, .domain = domain, .message = message }));
}
pub fn sign(safe: Client, values: []const c.Value, dry: bool) !c.Value {
    const cast = safe.cast;
    const a = cast.a;
    const nonce = values[9];
    const tx_hash = try safe.first("getTransactionHash", values);
    const method = try safe.cat.find("safe", "getTransactionHash");
    var fields = (try required(method.abi, "inputs")).array;
    // Safe's helper calls this parameter _nonce; EIP-712 calls it nonce.
    fields.items = try a.dupe(c.Value, fields.items);
    fields.items[9].object = try fields.items[9].object.clone(a);
    try fields.items[9].object.put(a, "name", .{ .string = "nonce" });
    const tx_message = try abi.named(a, .{ .array = fields }, try abi.array(a, values));
    const tx_domain = try c.parse(a, try c.encode(a, .{ .chainId = cast.chain, .verifyingContract = cast.instance }));
    const typed_data = try typed(a, "SafeTx", .{ .array = fields }, tx_domain, tx_message);
    return try c.parse(a, try c.encode(a, .{ .signer = try cast.signerAddress(), .signatureType = if (cast.auth != null) "contract" else "eoa", .transactionHash = tx_hash, .safeNonce = nonce, .typedData = typed_data, .signature = if (dry) @as(?[]const u8, null) else try cast.signTypedData(typed_data) }));
}
pub fn pack(a: c.A, signatures: c.Value, tx_hash: c.Value) ![]const u8 {
    if (signatures != .array or signatures.array.items.len == 0) return error.InvalidSafeSignatures;
    var sorted: std.ArrayList(Signature) = .empty;
    for (signatures.array.items) |entry| {
        if (try c.number(a, try required(entry, "transactionHash")) != try c.number(a, tx_hash)) return error.SafeTransactionMismatch;
        const signer = try c.string(try required(entry, "signer"));
        try c.address(signer);
        const sig = try c.string(try required(entry, "signature"));
        const bytes = try abi.unhex(a, sig);
        const kind = if (c.field(entry, "signatureType")) |v| try c.string(v) else "eoa";
        const contract = c.eq(u8, kind, "contract");
        if (!contract and !c.eq(u8, kind, "eoa")) return error.InvalidSafeSignatures;
        if (if (contract) bytes.len == 0 or bytes.len > 16384 else bytes.len != 65 or (bytes[64] != 27 and bytes[64] != 28)) return error.InvalidSafeSignatures;
        try sorted.append(a, .{ .address = @intCast(try c.word(signer)), .signature = bytes, .kind = if (contract) .contract else .ecdsa });
    }
    return encodeSignatures(a, sorted.items);
}

pub const Signature = struct {
    address: u160,
    signature: []const u8,
    kind: enum { ecdsa, contract, approved },
};

pub fn encodeSignatures(a: c.A, signatures: []Signature) ![]const u8 {
    std.mem.sort(Signature, signatures, {}, struct {
        fn less(_: void, l: Signature, r: Signature) bool {
            return l.address < r.address;
        }
    }.less);
    var fixed: std.ArrayList(u8) = .empty;
    var dynamic: std.ArrayList(u8) = .empty;
    for (signatures, 0..) |entry, i| {
        if (i > 0 and signatures[i - 1].address == entry.address) return error.DuplicateSafeSigner;
        if (entry.kind == .ecdsa) {
            try fixed.appendSlice(a, entry.signature);
            continue;
        }
        // Safe contract-owner signatures use an address and a dynamic offset
        // in the 65-byte static slot, followed by length-prefixed ERC-1271 data.
        var slot: [65]u8 = @splat(0);
        std.mem.writeInt(u256, slot[0..32], entry.address, .big);
        if (entry.kind == .approved) {
            slot[64] = 1;
            try fixed.appendSlice(a, &slot);
            continue;
        }
        std.mem.writeInt(u256, slot[32..64], signatures.len * 65 + dynamic.items.len, .big);
        try fixed.appendSlice(a, &slot);
        var length: [32]u8 = undefined;
        std.mem.writeInt(u256, &length, entry.signature.len, .big);
        try dynamic.appendSlice(a, &length);
        try dynamic.appendSlice(a, entry.signature);
    }
    try fixed.appendSlice(a, dynamic.items);
    return abi.hex(a, fixed.items);
}

test "Safe receipt success matches exactly one intended hash among nested executions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const topic = try c.hex(a, p.hash("ExecutionSuccess(bytes32,uint256)"));
    const safe: p.Address = 42;
    const address = try p.addressText(a, safe);
    const expected = try c.hex(a, 54);
    const other = try c.hex(a, 55);
    const payment = try c.hex(a, 0);
    const unindexed = try c.parse(a, try c.encode(a, .{ .address = address, .topics = .{topic}, .data = try a.print("{s}{s}", .{ expected, payment[2..] }) }));
    const indexed = try c.parse(a, try c.encode(a, .{ .address = address, .topics = .{ topic, other }, .data = payment }));
    const receipt = try c.parse(a, try c.encode(a, .{ .logs = .{ indexed, unindexed } }));
    try verifySuccess(a, receipt, safe, 54, .either);
    try verifySuccess(a, receipt, safe, 54, .in_data);
    try verifySuccess(a, receipt, safe, 55, .indexed);
    try std.testing.expectError(error.InvalidSafeExecutionEvent, verifySuccess(a, receipt, safe, 54, .indexed));
    try std.testing.expectError(error.SafeExecutionFailed, verifySuccess(a, receipt, safe, 56, .either));
    const duplicate = try c.parse(a, try c.encode(a, .{ .logs = .{ indexed, unindexed, indexed } }));
    try std.testing.expectError(error.SafeTransactionMismatch, verifySuccess(a, duplicate, safe, 55, .either));
}

test "Safe signature packing sorts approval and dynamic contract entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var entries: [2]Signature = .{
        .{ .address = 123, .signature = &.{ 0xab, 0xcd }, .kind = .contract },
        .{ .address = 10, .signature = &.{}, .kind = .approved },
    };
    const encoded = try abi.unhex(a, try encodeSignatures(a, &entries));
    try std.testing.expectEqual(@as(usize, 164), encoded.len);
    try std.testing.expectEqual(@as(u256, 10), std.mem.readInt(u256, encoded[0..32], .big));
    try std.testing.expectEqual(@as(u8, 1), encoded[64]);
    try std.testing.expectEqual(@as(u256, 123), std.mem.readInt(u256, encoded[65..97], .big));
    try std.testing.expectEqual(@as(u256, 130), std.mem.readInt(u256, encoded[97..129], .big));
    try std.testing.expectEqual(@as(u8, 0), encoded[129]);
    try std.testing.expectEqual(@as(u256, 2), std.mem.readInt(u256, encoded[130..162], .big));
    try std.testing.expectEqualSlices(u8, &.{ 0xab, 0xcd }, encoded[162..]);
    entries[0].address = entries[1].address;
    try std.testing.expectError(error.DuplicateSafeSigner, encodeSignatures(a, &entries));
}
