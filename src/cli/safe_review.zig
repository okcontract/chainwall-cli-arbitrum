//! Render only fields derived from the checked Safe intent and its pinned RPC snapshot.
const std = @import("std");
const c = @import("common.zig");
const abi = @import("abi_codec.zig");
const decode = @import("transaction_decode.zig");
const intents = @import("safe_intents.zig");
const p = @import("safe_protocol.zig");
const registry = @import("safe_registry.zig");
const formatUnits = @import("amounts.zig").formatUnits;

const Method = struct {
    function: p.Function,
    arguments: []const []const u8,
    description: []const u8,
    since: p.Version = .@"0.1.0",
};

const management = [_]Method{
    .{ .function = p.add_owner, .arguments = &.{ "newOwner", "newThreshold" }, .description = "Add an owner and set the signature threshold" },
    .{ .function = p.remove_owner, .arguments = &.{ "previousOwnerInList", "ownerToRemove", "newThreshold" }, .description = "Remove an owner and set the signature threshold" },
    .{ .function = p.swap_owner, .arguments = &.{ "previousOwnerInList", "ownerToRemove", "newOwner" }, .description = "Replace an owner" },
    .{ .function = p.change_threshold, .arguments = &.{"newThreshold"}, .description = "Change the number of signatures required" },
    .{ .function = p.enable_module, .arguments = &.{"module"}, .description = "Enable a module that can execute transactions from the Safe" },
    .{ .function = p.disable_module, .arguments = &.{ "previousModuleInList", "moduleToDisable" }, .description = "Disable a module" },
    .{ .function = p.set_guard, .since = .@"1.3.0", .arguments = &.{"guard"}, .description = "Set the transaction guard (zero removes it)" },
    .{ .function = p.set_module_guard, .since = .@"1.5.0", .arguments = &.{"guard"}, .description = "Set the module guard (zero removes it)" },
    .{ .function = p.set_fallback, .since = .@"1.1.0", .arguments = &.{"handler"}, .description = "Set the fallback handler (zero removes it)" },
};
const token = [_]Method{
    .{ .function = .{ .name = "transfer", .inputs = &.{ "address", "uint256" } }, .arguments = &.{ "recipient", "amountInBaseUnits" }, .description = "Token transfer request" },
    .{ .function = .{ .name = "approve", .inputs = &.{ "address", "uint256" } }, .arguments = &.{ "spender", "allowanceOrTokenId" }, .description = "Token approval request (ERC-20 allowance or ERC-721 token ID)" },
    .{ .function = .{ .name = "transferFrom", .inputs = &.{ "address", "address", "uint256" } }, .arguments = &.{ "from", "recipient", "amountOrTokenId" }, .description = "Token transfer request from the specified address (amount or NFT ID)" },
    .{ .function = .{ .name = "setApprovalForAll", .inputs = &.{ "address", "bool" } }, .arguments = &.{ "operator", "approved" }, .description = "Set operator approval for all tokens in this collection" },
    .{ .function = .{ .name = "safeTransferFrom", .inputs = &.{ "address", "address", "uint256" } }, .arguments = &.{ "from", "recipient", "tokenId" }, .description = "NFT transfer request" },
    .{ .function = .{ .name = "safeTransferFrom", .inputs = &.{ "address", "address", "uint256", "bytes" } }, .arguments = &.{ "from", "recipient", "tokenId", "data" }, .description = "NFT transfer request with receiver data" },
};

const CallReview = struct {
    operation: intents.Operation,
    to: []const u8,
    valueWei: []const u8,
    data: []const u8,
    selector: ?[]const u8,
    description: []const u8,
    source: enum { envelope, undecoded, safe_abi, token_selector, local_abi, verified_multisend },
    method: ?[]const u8 = null,
    arguments: ?c.Value = null,
    warning: ?[]const u8 = null,
    calls: ?[]const CallReview = null,
    helperVersion: ?p.Version = null,
    encodedTo: ?[]const u8 = null,
    ignoredValueWei: ?[]const u8 = null,

    fn write(call: CallReview, a: c.A, w: *std.Io.Writer, indent: []const u8) !void {
        try w.print("{s}{s}\n{s}  {s} {s}\n", .{ indent, call.description, indent, @tagName(call.operation), call.to });
        if (call.helperVersion) |version| try w.print("{s}  Verified MultiSend release  {s}\n", .{ indent, @tagName(version) });
        if (call.encodedTo) |to| try w.print("{s}  Encoded destination  {s} (the helper resolves this to the Safe)\n", .{ indent, to });
        if (call.ignoredValueWei) |value| try w.print("{s}  MultiSend ignores the packed value of {s} wei for this delegatecall.\n", .{ indent, value });
        if (!c.eq(u8, call.valueWei, "0")) try w.print("{s}  Native value  {s} ({s} wei)\n", .{ indent, try formatUnits(a, try c.word(call.valueWei), 18), call.valueWei });
        if (call.method) |name| {
            // ABI names and decoded strings can come from a file. Escape them for a terminal.
            const source = switch (call.source) {
                .local_abi => "Local ABI",
                .token_selector => "Token selector",
                .safe_abi => "Safe ABI",
                else => unreachable,
            };
            try w.print("{s}  {s}  ", .{ indent, source });
            try std.json.Stringify.encodeJsonStringChars(name, .{ .escape_unicode = true }, w);
            try w.writeByte('\n');
            if (call.arguments) |args| {
                if (args == .object) {
                    for (args.object.keys(), args.object.values()) |key, value| {
                        try w.print("{s}    ", .{indent});
                        try std.json.Stringify.encodeJsonStringChars(key, .{ .escape_unicode = true }, w);
                        try w.writeAll("  ");
                        try writeArgument(a, w, value);
                    }
                } else {
                    try w.print("{s}  Arguments  ", .{indent});
                    try writeArgument(a, w, args);
                }
            }
        }
        if (call.warning) |warning| try w.print("{s}  {s}\n", .{ indent, warning });
        if (call.operation == .delegatecall) try w.print("{s}  Delegatecall runs the target's code with the Safe's storage and authority.\n", .{indent});
        if (call.source == .undecoded) {
            const max_chars = 2 + 64 * 2;
            try w.print("{s}  Calldata ({d} bytes)  {s}{s}\n", .{ indent, (call.data.len - 2) / 2, call.data[0..@min(max_chars, call.data.len)], if (call.data.len > max_chars) "… (full bytes in --json)" else "" });
        }
        if (call.calls) |calls| for (calls, 1..) |child, i| {
            try w.print("  [{d}] ", .{i});
            try child.write(a, w, "  ");
        };
    }
};

fn writeArgument(a: c.A, w: *std.Io.Writer, value: c.Value) !void {
    const printable = try std.json.Stringify.valueAlloc(a, value, .{ .escape_unicode = true });
    if (printable.len <= 256) return w.print("{s}\n", .{printable});
    try w.print("{s}… (full argument in --json)\n", .{printable[0..256]});
}

pub const Review = struct {
    transactionHash: []const u8,
    chainId: u64,
    chainIdSigned: bool,
    safe: []const u8,
    safeVersion: []const u8,
    singleton: []const u8,
    proxyCodeHash: []const u8,
    singletonCodeHash: []const u8,
    singletonMatchesRegistry: bool,
    block: @import("rpc.zig").Block,
    safeNonce: []const u8,
    currentNonce: []const u8,
    threshold: usize,
    ownerCount: usize,
    call: CallReview,
    refund: struct { safeTxGas: []const u8, baseGas: []const u8, gasPrice: []const u8, gasToken: []const u8, refundReceiver: []const u8 },

    pub fn text(r: Review, a: c.A) ![]const u8 {
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try w.print("Safe {s} (v{s})\n", .{ r.safe, r.safeVersion });
        const name = @import("config.zig").chainName(r.chainId);
        if (name) |chain| try w.print("Chain {s} ({d})\n", .{ chain, r.chainId }) else try w.print("Chain {d}\n", .{r.chainId});
        try w.print("Nonce {s}  |  {d} of {d} owners required\n", .{ r.safeNonce, r.threshold, r.ownerCount });
        if (!c.eq(u8, r.safeNonce, r.currentNonce)) try w.print("Queued for a future nonce. The Safe is currently at {s}.\n", .{r.currentNonce});
        if (!r.singletonMatchesRegistry) try w.print("Unrecognized singleton bytecode. Check the implementation at {s}.\n", .{r.singleton});
        if (!r.chainIdSigned) try w.writeAll("This Safe version omits the chain ID from the signature. Compare the chain and Safe address separately.\n");
        try w.writeByte('\n');
        try r.call.write(a, w, "");
        try w.print("\nSigned gas  {s} execution, {s} base\n", .{ r.refund.safeTxGas, r.refund.baseGas });
        if (c.eq(u8, r.refund.gasPrice, "0")) {
            try w.writeAll("Refund disabled (gas price 0)\n");
        } else {
            const native = try p.address(r.refund.gasToken) == 0;
            try w.print("Signed refund price  {s} {s} per gas", .{ r.refund.gasPrice, if (native) "wei" else "base units" });
            if (!native) try w.print(" of token {s}", .{r.refund.gasToken});
            try w.print(". Receiver  {s}\n", .{if (try p.address(r.refund.refundReceiver) == 0) "outer transaction origin (zero address)" else r.refund.refundReceiver});
        }
        try w.print("Hash matched getTransactionHash at block {d}\n{s}\n", .{ r.block.number, r.transactionHash });
        return out.toOwnedSlice();
    }
};

fn unknown(view: CallReview, reason: []const u8) CallReview {
    var result = view;
    result.source = .undecoded;
    result.description = reason;
    return result;
}

fn describeApproval(a: c.A, view: *CallReview, values: []const c.Value) !void {
    if (view.operation != .call) return;
    const method = view.method.?;
    if (c.eq(u8, method, "approve(address,uint256)") and try p.uint(a, values[1]) == std.math.maxInt(u256)) {
        view.warning = "Maximum uint256. For an ERC-20 this requests an unlimited allowance. Verify the token and spender.";
    } else if (c.eq(u8, method, "setApprovalForAll(address,bool)")) {
        view.description = if (values[1].bool) "Grant an operator access to every token in this collection" else "Revoke an operator's approval for this collection";
    }
}

fn describeCall(a: c.A, version: p.Version, safe: p.Address, call: intents.Call, abis: decode.Abis) !CallReview {
    var view: CallReview = .{
        .operation = call.operation,
        .to = try p.addressText(a, call.to),
        .valueWei = try a.print("{d}", .{call.value}),
        .data = call.data,
        .selector = if (call.data.len >= 10) call.data[0..10] else null,
        .description = "Call with empty calldata",
        .source = .envelope,
    };
    if (call.operation == .create) return unknown(view, "Create a contract from initialization bytecode");
    if (call.operation == .call and call.data.len == 2) {
        if (call.value != 0) view.description = "Send native currency (the recipient can run code)";
        if (call.value == 0 and call.to == safe) view.description = "Empty self-call at this Safe nonce";
        return view;
    }
    const selector = view.selector orelse return unknown(view, "Undecoded call without a full selector");
    if (abis.get(view.to)) |catalog| {
        const decoded = decode.call(a, catalog, call.data) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return unknown(view, "Calldata has no unambiguous decoding in the supplied ABI"),
        };
        if (decoded == .null or !(try p.field(decoded, "canonical")).bool) return unknown(view, "Calldata does not match a complete method in the supplied ABI");
        view.source = .local_abi;
        view.description = "Call decoded with the ABI supplied for this address";
        view.method = try p.text(decoded, "signature");
        view.arguments = try p.field(decoded, "namedArgs");
        try describeApproval(a, &view, (try p.field(decoded, "args")).array.items);
        return view;
    }
    if (call.operation == .delegatecall) return unknown(view, "Undecoded delegatecall");
    const methods: []const Method = if (call.to == safe) &management else &token;
    const id = try std.fmt.parseInt(u32, selector[2..], 16);
    for (methods) |method| {
        const f = method.function;
        if (!version.atLeast(method.since) or id != try f.selector(a)) continue;
        const values = f.decodeArgs(a, call.data) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return unknown(view, "Recognized selector with malformed or trailing arguments"),
        };
        view.description = method.description;
        view.source = if (call.to == safe) .safe_abi else .token_selector;
        view.method = try a.print("{s}({s})", .{ f.name, try std.mem.join(a, ",", f.inputs) });
        var args: c.Value = .{ .object = .empty };
        for (method.arguments, values) |name, value| try args.object.put(a, name, value);
        view.arguments = args;
        if (call.to != safe) view.warning = "The selector matches a token ABI. Verify the target contract and units.";
        try describeApproval(a, &view, values);
        return view;
    }
    return unknown(view, "Undecoded contract call");
}

// Parse the complete packed payload before displaying any of its calls.
fn batchCalls(a: c.A, version: p.Version, safe: p.Address, helper: registry.MultiSend, data: []const u8, abis: decode.Abis) ![]const CallReview {
    const values = try p.multi_send.decodeArgs(a, data);
    var packed_calls = try p.bytes(a, try c.string(values[0]));
    var result: std.ArrayList(CallReview) = .empty;
    while (packed_calls.len != 0) {
        if (result.items.len >= 256) return error.SafeReviewBatchLimit;
        if (packed_calls.len < 85) return error.InvalidSafeBatch;
        const op = std.enums.fromInt(intents.Operation, packed_calls[0]) orelse return error.InvalidSafeBatch;
        const to = std.mem.readInt(p.Address, packed_calls[1..21], .big);
        const value = std.mem.readInt(u256, packed_calls[21..53], .big);
        const len = std.mem.readInt(u256, packed_calls[53..85], .big);
        if (len > packed_calls.len - 85 or op == .create or (op == .delegatecall and helper.call_only)) return error.InvalidSafeBatch;
        const end = 85 + @as(usize, @intCast(len));
        const self = to == 0 and helper.version.atLeast(.@"1.5.0");
        var child = try describeCall(a, version, safe, .{
            .operation = op,
            .to = if (self) safe else to,
            .value = if (op == .delegatecall) 0 else value,
            .data = try abi.hex(a, packed_calls[85..end]),
        }, abis);
        if (self) child.encodedTo = try p.addressText(a, to);
        if (op == .delegatecall and value != 0) child.ignoredValueWei = try a.print("{d}", .{value});
        try result.append(a, child);
        packed_calls = packed_calls[end..];
    }
    return result.items;
}

pub fn build(remote: *p.Remote, account: p.Account, intent: intents.Intent, tx_hash: u256, abis: decode.Abis) !Review {
    const a = remote.rpc.a;
    const book = try registry.Registry.load(a);
    var call = try describeCall(a, intent.version, intent.safe, intent.call, abis);
    if (call.operation == .delegatecall and call.selector != null and
        try std.fmt.parseInt(u32, call.selector.?[2..], 16) == try p.multi_send.selector(a))
    {
        const runtime = try remote.code(intent.call.to);
        if (try book.identifyMultiSend(intent.chain, intent.call.to, p.hash(runtime))) |helper| {
            call = try describeBatch(a, intent.version, intent.safe, call, helper, abis);
        } else call.warning = "The helper address and runtime code do not match a bundled MultiSend deployment.";
    }
    return .{
        .transactionHash = try c.hex(a, tx_hash),
        .chainId = intent.chain,
        .chainIdSigned = intent.version.capabilities().chain_domain,
        .safe = try p.addressText(a, intent.safe),
        .safeVersion = @tagName(intent.version),
        .singleton = try p.addressText(a, account.singleton),
        .proxyCodeHash = try c.hex(a, account.proxy_hash),
        .singletonCodeHash = try c.hex(a, account.singleton_hash),
        .singletonMatchesRegistry = try book.identifySingleton(account) != null,
        .block = remote.rpc.block,
        .safeNonce = try a.print("{d}", .{intent.nonce}),
        .currentNonce = try a.print("{d}", .{account.nonce}),
        .threshold = @intCast(account.threshold),
        .ownerCount = account.owners.len,
        .call = call,
        .refund = .{
            .safeTxGas = try a.print("{d}", .{intent.gas.safe}),
            .baseGas = try a.print("{d}", .{intent.gas.base}),
            .gasPrice = try a.print("{d}", .{intent.gas.price}),
            .gasToken = try p.addressText(a, intent.gas.token),
            .refundReceiver = try p.addressText(a, intent.gas.receiver),
        },
    };
}

fn describeBatch(a: c.A, version: p.Version, safe: p.Address, view: CallReview, helper: registry.MultiSend, abis: decode.Abis) !CallReview {
    var result = view;
    result.arguments = null;
    result.method = null;
    result.warning = null;
    result.helperVersion = helper.version;
    result.calls = batchCalls(a, version, safe, helper, view.data, abis) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.SafeReviewBatchLimit => return unknown(result, "Batch exceeds the review limit of 256 calls"),
        else => return unknown(result, "MultiSend payload could not be fully decoded"),
    };
    result.description = if (result.calls.?.len == 0) "Empty MultiSend batch" else if (helper.call_only) "MultiSendCallOnly batch in execution order" else "MultiSend batch in execution order";
    result.source = .verified_multisend;
    return result;
}

test "signer review interprets canonical calldata in the correct context" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const threshold: p.Function = .{ .name = "changeThreshold", .inputs = &.{"uint256"} };
    const data = try threshold.data(a, &.{try abi.uint(a, 2)});
    const guard = try p.set_module_guard.data(a, &.{try p.addr(a, 0)});
    try std.testing.expectEqual(.undecoded, (try describeCall(a, .@"1.4.1", 42, .{ .to = 42, .data = guard }, .empty)).source);
    const self = try describeCall(a, .@"1.5.0", 42, .{ .to = 42, .data = data }, .empty);
    try std.testing.expectEqual(.safe_abi, self.source);
    try std.testing.expectEqualStrings("2", try p.text(self.arguments.?, "newThreshold"));
    try std.testing.expectEqual(.undecoded, (try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = data }, .empty)).source);
    try std.testing.expectEqual(.undecoded, (try describeCall(a, .@"1.5.0", 42, .{ .to = 42, .data = try a.print("{s}00", .{data}) }, .empty)).source);
    const approve: p.Function = .{ .name = "approve", .inputs = &.{ "address", "uint256" } };
    const approval = try approve.data(a, &.{ try p.addr(a, 44), try abi.uint(a, std.math.maxInt(u256)) });
    const request = try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = approval }, .empty);
    try std.testing.expectEqual(.token_selector, request.source);
    try std.testing.expect(std.mem.indexOf(u8, request.warning.?, "unlimited allowance") != null);
    try std.testing.expectEqual(.undecoded, (try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = approval, .operation = .delegatecall }, .empty)).source);
}

test "local ABIs are address scoped and untrusted strings stay escaped in text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const custom = try c.parse(a,
        \\[{"type":"function","name":"memo","stateMutability":"nonpayable","inputs":[{"name":"memo","type":"string"}],"outputs":[]}]
    );
    const memo: p.Function = .{ .name = "memo", .inputs = &.{"string"} };
    const data = try memo.data(a, &.{.{ .string = "a\x1b[2J\u{202e}b\n" }});
    var abis: decode.Abis = .empty;
    try abis.put(a, try p.addressText(a, 43), custom);
    try std.testing.expectEqual(.undecoded, (try describeCall(a, .@"1.5.0", 42, .{ .to = 44, .data = data }, abis)).source);
    const call = try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = data }, abis);
    try std.testing.expectEqual(.local_abi, call.source);
    try std.testing.expectEqualStrings(data, call.data);
    var out: std.Io.Writer.Allocating = .init(a);
    try call.write(a, &out.writer, "");
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\x1b") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.written(), "\u{202e}") == null);
    const trailed = try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = try a.print("{s}00", .{data}) }, abis);
    try std.testing.expectEqual(.undecoded, trailed.source);
}

test "a local token ABI preserves approval warnings with unnamed arguments" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const catalog = try c.parse(a,
        \\[
        \\  {"type":"function","name":"approve","stateMutability":"nonpayable","inputs":[{"type":"address"},{"type":"uint256"}],"outputs":[]},
        \\  {"type":"function","name":"setApprovalForAll","stateMutability":"nonpayable","inputs":[{"type":"address"},{"type":"bool"}],"outputs":[]}
        \\]
    );
    var abis: decode.Abis = .empty;
    try abis.put(a, try p.addressText(a, 43), catalog);
    const spender = try p.addr(a, 44);
    const approval = try abi.calldata(a, catalog.array.items[0], try abi.array(a, &.{ spender, try abi.uint(a, std.math.maxInt(u256)) }));
    const unlimited = try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = approval }, abis);
    try std.testing.expectEqual(.local_abi, unlimited.source);
    try std.testing.expect(std.mem.indexOf(u8, unlimited.warning.?, "unlimited allowance") != null);
    for ([_]bool{ true, false }) |approved| {
        const data = try abi.calldata(a, catalog.array.items[1], try abi.array(a, &.{ spender, .{ .bool = approved } }));
        const operator = try describeCall(a, .@"1.5.0", 42, .{ .to = 43, .data = data }, abis);
        try std.testing.expect(std.mem.startsWith(u8, operator.description, if (approved) "Grant" else "Revoke"));
    }
}

test "MultiSend expansion verifies the helper and consumes the complete batch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const book = try registry.Registry.load(a);
    const helper = try book.require(.multi_send_call_only, .@"1.4.1", 1, .canonical);
    const deployment = (try book.identifyMultiSend(1, helper.address, helper.code_hash)).?;
    try std.testing.expect(deployment.call_only);
    try std.testing.expectEqual(p.Version.@"1.4.1", deployment.version);
    try std.testing.expectEqual(null, try book.identifyMultiSend(1, helper.address, 0));
    try std.testing.expectEqual(null, try book.identifyMultiSend(1, 42, helper.code_hash));
    var payload: [170]u8 = @splat(0);
    payload[20] = 43;
    payload[52] = 8;
    payload[105] = 44;
    payload[137] = 9;
    for ([_][]const u8{ &payload, payload[0..169] }, 0..) |raw, i| {
        const data = try p.multi_send.data(a, &.{.{ .string = try abi.hex(a, raw) }});
        const view = try describeCall(a, .@"1.5.0", 42, .{ .to = helper.address, .operation = .delegatecall, .data = data }, .empty);
        try std.testing.expectEqual(.undecoded, view.source);
        const batch = try describeBatch(a, .@"1.5.0", 42, view, deployment, .empty);
        try std.testing.expectEqualStrings(data, batch.data);
        if (i == 0) {
            try std.testing.expectEqual(.verified_multisend, batch.source);
            const calls = batch.calls.?;
            try std.testing.expectEqual(@as(usize, 2), calls.len);
            try std.testing.expectEqualStrings("8", calls[0].valueWei);
            try std.testing.expectEqualStrings(try p.addressText(a, 44), calls[1].to);
        } else {
            try std.testing.expectEqual(.undecoded, batch.source);
            try std.testing.expectEqual(null, batch.calls);
        }
    }
}

test "MultiSend decodes zero targets by helper release and ignores packed delegatecall value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var packed_call: [85]u8 = @splat(0);
    packed_call[52] = 8;
    const zero = try p.addressText(a, 0);
    const safe = try p.addressText(a, 42);
    const payment = try p.multi_send.data(a, &.{.{ .string = try abi.hex(a, &packed_call) }});
    for ([_]p.Version{ .@"1.4.1", .@"1.5.0" }) |helper_version| {
        const helper: registry.MultiSend = .{ .version = helper_version, .call_only = true };
        const calls = try batchCalls(a, .@"1.3.0", 42, helper, payment, .empty);
        try std.testing.expectEqual(@as(usize, 1), calls.len);
        try std.testing.expectEqualStrings("8", calls[0].valueWei);
        if (helper_version == .@"1.5.0") {
            try std.testing.expectEqualStrings(safe, calls[0].to);
            try std.testing.expectEqualStrings(zero, calls[0].encodedTo.?);
        } else {
            try std.testing.expectEqualStrings(zero, calls[0].to);
            try std.testing.expectEqual(null, calls[0].encodedTo);
        }
    }
    packed_call[0] = @backingInt(intents.Operation.delegatecall);
    const delegate = try p.multi_send.data(a, &.{.{ .string = try abi.hex(a, &packed_call) }});
    try std.testing.expectError(error.InvalidSafeBatch, batchCalls(a, .@"1.3.0", 42, .{ .version = .@"1.5.0", .call_only = true }, delegate, .empty));
    const calls = try batchCalls(a, .@"1.3.0", 42, .{ .version = .@"1.5.0", .call_only = false }, delegate, .empty);
    try std.testing.expectEqualStrings("0", calls[0].valueWei);
    try std.testing.expectEqualStrings("8", calls[0].ignoredValueWei.?);
}
