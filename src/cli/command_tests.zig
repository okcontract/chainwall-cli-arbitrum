//! Black-box command tests: real executable, isolated configuration, Zig-only fixtures.
const std = @import("std");
const c = @import("common.zig");
const abi = @import("abi_codec.zig");
const contracts = @import("contracts.zig");
const mock = @import("test_rpc.zig");
const binaries = @import("executables");
const release_version = @import("release_options").version;
const registry = "0x1111111111111111111111111111111111111111";
const interact = "0x2222222222222222222222222222222222222222";
const safe = "0x3333333333333333333333333333333333333333";
const factory = "0x4444444444444444444444444444444444444444";
const module_address = "0x5555555555555555555555555555555555555555";
const actor = "0x6666666666666666666666666666666666666666";
const hash = "0x0000000000000000000000000000000000000000000000000000000000000001";
const block = "{\"number\":\"0x64\",\"timestamp\":\"0x64\",\"hash\":\"" ++ hash ++ "\"}";

const CastMode = enum { current, legacy, mined };

fn run(a: c.A, dir: []const u8, url: []const u8, args: []const []const u8) !std.process.RunResult {
    return runWithCast(a, dir, url, args, .current);
}
fn runWithCast(a: c.A, dir: []const u8, url: []const u8, args: []const []const u8, mode: CastMode) !std.process.RunResult {
    return runWithFormat(a, dir, url, "arbitrum", args, mode, true);
}
fn runWithFormat(a: c.A, dir: []const u8, url: []const u8, chain: []const u8, args: []const []const u8, mode: CastMode, json: bool) !std.process.RunResult {
    const connection: []const []const u8 = if (url.len == 0) &.{} else &.{ "--instance", registry, "--rpc-url", url };
    const argv = try std.mem.concat(a, []const u8, &.{
        &.{ binaries.cli, "--config-dir", dir, "--chain", chain }, connection, if (json) &.{"--json"} else &.{}, args,
    });
    return runCli(a, argv, mode);
}
fn runCli(a: c.A, argv: []const []const u8, mode: CastMode) !std.process.RunResult {
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    try env.put("PATH", std.fs.path.dirname(binaries.cast).?);
    try env.put("CLICOLOR_FORCE", "1");
    try env.put("FORCE_COLOR", "1");
    if (mode == .legacy) try env.put("CHAINWALL_TEST_LEGACY_CAST", "1");
    if (mode == .mined) try env.put("CHAINWALL_TEST_MINED_SEND", "1");
    return std.process.run(a, std.testing.io, .{
        .argv = argv,
        .environ_map = &env,
        .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(30) } },
    });
}
fn success(output: std.process.RunResult) !void {
    if (output.term != .exited or output.term.exited != 0) std.debug.print("CLI failed: {s}\n{s}\n", .{ output.stdout, output.stderr });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, output.term);
}
fn reply(a: c.A, value: c.Value) !mock.Reply {
    return .{ .body = try c.encode(a, .{.{ .jsonrpc = "2.0", .id = 1, .result = value }}) };
}
fn contractReply(a: c.A, cat: contracts.Catalog, group: []const u8, name: []const u8, values: []const c.Value) !mock.Reply {
    const method = try cat.find(group, name);
    return reply(a, .{ .string = try abi.hex(a, try abi.encode(a, c.field(method.abi, "outputs").?, try abi.array(a, values))) });
}

test "regular Safe help and completion expose options for the selected verb" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const overview = try run(a, dir, "", &.{ "safes", "messages", "--help" });
    try success(overview);
    const message_verbs = [_][]const u8{ "hash", "sign", "prepare", "verify" };
    for (message_verbs) |verb| {
        const usage = try a.print("safes messages {s} SAFE HEX", .{verb});
        try std.testing.expect(std.mem.indexOf(u8, overview.stdout, usage) != null);
        const help = try run(a, dir, "", &.{ "safes", "messages", verb, "--help" });
        try success(help);
        try std.testing.expect(std.mem.indexOf(u8, help.stdout, usage) != null);
        const verifies = c.eq(u8, verb, "verify");
        try std.testing.expectEqual(verifies, std.mem.indexOf(u8, help.stdout, "--signatures-file") != null);
        const completion = try runCli(a, &.{ binaries.cli, "__complete", "--", "safes", "messages", verb, "--sig" }, .current);
        try success(completion);
        try std.testing.expectEqual(verifies, std.mem.indexOf(u8, completion.stdout, "--signatures-file\t") != null);
    }

    const deposit = try runCli(a, &.{ binaries.cli, "__complete", "--", "safes", "deposit", "--v" }, .current);
    try success(deposit);
    try std.testing.expect(std.mem.startsWith(u8, deposit.stdout, "--value\t"));
    try std.testing.expect(std.mem.indexOf(u8, deposit.stdout, "--version") == null);

    const migrate = try runCli(a, &.{ binaries.cli, "__complete", "--", "safes", "migrate", "--safe-variant=" }, .current);
    try success(migrate);
    try std.testing.expectEqualStrings("--safe-variant=l1\tValue\n--safe-variant=l2\tValue\n", migrate.stdout);

    const prepare = try run(a, dir, "", &.{ "safes", "tx", "prepare", "--help" });
    try success(prepare);
    try std.testing.expect(std.mem.indexOf(u8, prepare.stdout, "Signed Safe execution gas, in gas units") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepare.stdout, "Signed refund overhead, in gas units") != null);
    try std.testing.expect(std.mem.indexOf(u8, prepare.stdout, "in wei for native refunds or the token's smallest unit") != null);
}

test "regular Safe commands report missing inputs before reading files or connecting" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    for ([_]struct { args: []const []const u8, code: []const u8, usage: []const u8 }{
        .{ .args = &.{ "safes", "deposit", safe }, .code = "FundingValueRequired", .usage = "safes deposit SAFE --value AMOUNT" },
        .{ .args = &.{ "safes", "owners", "add", "@safe" }, .code = "WrongArgumentCount", .usage = "safes owners add SAFE OWNER" },
        .{ .args = &.{ "safes", "tx", "execute", "missing-intent.json" }, .code = "SafeSignaturesFileRequired", .usage = "safes tx execute INTENT.json --signatures-file SIGNATURES.json" },
        .{ .args = &.{ "safes", "deploy", "--owners", actor }, .code = "SafeSaltRequired", .usage = "safes deploy --owners OWNER,... --salt NONCE" },
        .{ .args = &.{ "safes", "deploy", "--deployment-tx", hash }, .code = "SafeReplayChainsRequired", .usage = "safes deploy --deployment-tx HASH --chains CHAIN,..." },
    }) |case| {
        const output = try run(a, dir, "", case.args);
        try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, output.term);
        const failure = c.field(try c.parse(a, output.stderr), "error").?;
        try std.testing.expectEqualStrings(case.code, try c.string(c.field(failure, "code").?));
        try std.testing.expect(std.mem.indexOf(u8, try c.string(c.field(failure, "detail").?), case.usage) != null);
    }

    const plain = try runWithFormat(a, dir, "", "arbitrum", &.{ "safes", "owners", "add", safe }, .current, false);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, plain.term);
    try std.testing.expect(std.mem.indexOf(u8, plain.stderr, "Usage: chainwall safes owners add SAFE OWNER [options]") != null);

    const estimate = try run(a, dir, "", &.{ "safes", "deposit", safe, "--value", "1", "--estimate" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, estimate.term);
    const failure = c.field(try c.parse(a, estimate.stderr), "error").?;
    try std.testing.expectEqualStrings("SignerRequired", try c.string(c.field(failure, "code").?));
    try std.testing.expect(std.mem.indexOf(u8, try c.string(c.field(failure, "message").?), "--from ADDRESS") != null);

    const unlocked = try run(a, dir, "", &.{ "safes", "deposit", safe, "--value", "1", "--estimate", "--unlocked" });
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, unlocked.term);
    const unlocked_failure = c.field(try c.parse(a, unlocked.stderr), "error").?;
    try std.testing.expectEqualStrings("UnlockedRequiresFrom", try c.string(c.field(unlocked_failure, "code").?));
    try std.testing.expect(std.mem.indexOf(u8, try c.string(c.field(unlocked_failure, "message").?), "--from ADDRESS") != null);
}

fn safeReply(a: c.A, types: []const []const u8, values: []const c.Value) !mock.Reply {
    return reply(a, .{ .string = try abi.hex(a, try abi.encode(a, try abi.parameters(a, types), try abi.array(a, values))) });
}

fn safeStateReplies(a: c.A, version: []const u8, nonce: u256) ![10]mock.Reply {
    const version_reply = try safeReply(a, &.{"string"}, &.{.{ .string = version }});
    return .{
        try reply(a, .{ .string = "0xa4b1" }),
        try reply(a, try c.parse(a, block)),
        try reply(a, .{ .string = "0x6000" }),
        try reply(a, .{ .string = try c.hex(a, try c.word(factory)) }),
        try reply(a, .{ .string = "0x6001" }),
        version_reply,
        version_reply,
        try safeReply(a, &.{"address[]"}, &.{try abi.array(a, &.{.{ .string = actor }})}),
        try safeReply(a, &.{"uint256"}, &.{try abi.uint(a, 1)}),
        try safeReply(a, &.{"uint256"}, &.{try abi.uint(a, nonce)}),
    };
}

test "regular Safe catalog, help and input schemas work offline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const no_rpc = "http://127.0.0.1:1";
    const versions = try run(a, dir, no_rpc, &.{ "safes", "versions" });
    try success(versions);
    try std.testing.expectEqual(@as(usize, 9), (try c.parse(a, versions.stdout)).array.items.len);
    const deployments = try run(a, dir, no_rpc, &.{ "safes", "deployments", "--safe-version", "1.5.0" });
    try success(deployments);
    const entries = c.field(try c.parse(a, deployments.stdout), "deployments").?.array.items;
    try std.testing.expectEqual(@as(usize, 13), entries.len);
    const help = try run(a, dir, no_rpc, &.{ "safes", "owners", "--help" });
    try success(help);
    try std.testing.expect(std.mem.indexOf(u8, help.stdout, "swap SAFE OLD_OWNER NEW_OWNER") != null);
    const schema = try run(a, dir, no_rpc, &.{ "safes", "tx", "execute", "--schema", "--edit-input", "signatures-file" });
    try success(schema);
    try std.testing.expect(std.mem.indexOf(u8, schema.stdout, "eth-sign") != null);
    const verify_schema = try run(a, dir, no_rpc, &.{ "safes", "messages", "verify", "--schema" });
    try success(verify_schema);
    try std.testing.expectEqualStrings("array", try c.string(c.field(try c.parse(a, verify_schema.stdout), "type").?));
    for ([_][]const u8{ "hash", "sign", "prepare" }) |verb| {
        const unsupported = try run(a, dir, no_rpc, &.{ "safes", "messages", verb, "--schema" });
        try std.testing.expect(unsupported.term == .exited and unsupported.term.exited != 0);
        try std.testing.expect(std.mem.indexOf(u8, unsupported.stderr, "NoJsonInput") != null);
    }
    const editor = try run(a, dir, no_rpc, &.{ "safes", "messages", "hash", safe, "0xabcd", "--interactive", "--edit-input", "signatures-file" });
    try std.testing.expect(editor.term == .exited and editor.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, editor.stderr, "UnknownJsonInput") != null);
    const batch_template = try run(a, dir, no_rpc, &.{ "schemas", "template", "safe-batch" });
    try success(batch_template);
    const batch = (try c.parse(a, batch_template.stdout)).array.items[0];
    const intent_template = try run(a, dir, no_rpc, &.{ "schemas", "template", "safe-intent" });
    try success(intent_template);
    const call = c.field(try c.parse(a, intent_template.stdout), "safeTransaction").?;
    for ([_][]const u8{ "to", "value", "data", "operation" }) |key| {
        try std.testing.expect(c.field(batch, key) != null);
        try std.testing.expect(c.field(call, key) != null);
    }
    for ([_][]const u8{ "safeTxGas", "baseGas", "gasPrice", "gasToken", "refundReceiver" }) |key| try std.testing.expect(c.field(call, key) != null);
}

test "regular Safe show preserves both generations of module pagination" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    var modules: [101]c.Value = undefined;
    for (&modules, 0..) |*value, i| value.* = .{ .string = try a.print("0x{x:0>40}", .{i + 256}) };
    const empty_slot: c.Value = .{ .string = try c.hex(a, 0) };
    const sentinel: c.Value = .{ .string = "0x0000000000000000000000000000000000000001" };
    for ([_][]const u8{ "1.3.0", "1.4.1" }, [_]c.Value{ modules[100], modules[99] }) |version, next| {
        const head = try reply(a, try c.parse(a, block));
        const zero_storage = try reply(a, empty_slot);
        const replies = (try safeStateReplies(a, version, 2)) ++ [_]mock.Reply{
            try safeReply(a, &.{ "address[]", "address" }, &.{ try abi.array(a, modules[0..100]), next }),
            try safeReply(a, &.{ "address[]", "address" }, &.{ try abi.array(a, modules[100..]), sentinel }),
            zero_storage,
            zero_storage,
            head,
        };
        var server = try mock.Server.init(std.testing.io, &replies);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const view = try run(a, dir, try server.url(a), &.{ "safes", "show", safe });
        try success(view);
        const result = try c.parse(a, view.stdout);
        try std.testing.expectEqualStrings(version, try c.string(c.field(result, "version").?));
        try std.testing.expectEqual(@as(c.Value, .null), c.field(result, "moduleGuard").?);
        const listed = c.field(result, "modules").?.array.items;
        try std.testing.expectEqual(modules.len, listed.len);
        for (modules, listed) |wanted, actual| try std.testing.expectEqualStrings(wanted.string, try c.string(actual));
        try serving.await(std.testing.io);
        try std.testing.expectEqual(replies.len, server.requests);
    }
}

test "Safe message verification distinguishes reverts from gas exhaustion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const head = try reply(a, try c.parse(a, block));
    const zero: [64]u8 = @splat('0');
    const selector: u32 = @truncate(@import("miniscript").bytecode.hash("checkSignatures(address,bytes32,bytes)") >> 224);
    const neutral_executor = try a.print("0x{x:0>8}{s}", .{ selector, zero });
    const scenarios: []const struct { version: []const u8, outcome: enum { valid, invalid, out_of_gas } } = &.{
        .{ .version = "1.3.0", .outcome = .valid },
        .{ .version = "1.5.0", .outcome = .invalid },
        .{ .version = "1.5.0", .outcome = .out_of_gas },
    };
    for (scenarios) |scenario| {
        var validation: mock.Reply = switch (scenario.outcome) {
            .valid => try reply(a, .{ .string = "0x" }),
            .invalid => .{ .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":3,\"message\":\"execution reverted: GS025\"}}]" },
            .out_of_gas => .{ .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"out of gas\"}}]" },
        };
        validation.request_contains = if (scenario.outcome == .valid) zero[0..63].* ++ "2abcd" else neutral_executor;
        const replies = (try safeStateReplies(a, scenario.version, 0)) ++ [_]mock.Reply{ validation, head };
        const requests = if (scenario.outcome == .out_of_gas) replies[0 .. replies.len - 1] else &replies;
        var server = try mock.Server.init(std.testing.io, requests);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const output = try run(a, dir, try server.url(a), &.{ "safes", "messages", "verify", safe, "0xabcd", "--signature", "0x01", "--from", actor });
        if (scenario.outcome == .out_of_gas) {
            try std.testing.expect(output.term == .exited and output.term.exited != 0);
            try std.testing.expectEqualStrings("", output.stdout);
            const failure = c.field(try c.parse(a, output.stderr), "error").?;
            try std.testing.expectEqualStrings("RpcExecutionOutOfGas", try c.string(c.field(failure, "code").?));
        } else {
            try success(output);
            try std.testing.expectEqual(scenario.outcome == .valid, c.field(try c.parse(a, output.stdout), "valid").?.bool);
        }
        try serving.await(std.testing.io);
    }
    const historical = try run(a, dir, "http://127.0.0.1:1", &.{ "safes", "messages", "sign", safe, "0xabcd", "--block", "42", "--account", "fixture" });
    try std.testing.expect(historical.term == .exited and historical.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, historical.stderr, "TransactionRequiresLatestBlock") != null);
}

test "Safe deposit bounds gas by balance after value and reserves its report" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const file = try a.print("{s}/deposit.json", .{dir});
    const chain = try reply(a, .{ .string = "0xa4b1" });
    const head = try reply(a, try c.parse(a, block));
    var gas_head = try c.parse(a, block);
    try gas_head.object.put(a, "gasLimit", .{ .string = "0x1000000" });
    var estimated = try reply(a, .{ .string = "0x6000" });
    estimated.request_contains = "\"method\": \"eth_estimateGas\"";
    var balance = try reply(a, .{ .string = "0x249f0" }); // 150,000 wei
    balance.request_contains = "eth_getBalance";
    var simulated = try reply(a, .{ .string = "0x" });
    simulated.request_contains = "\"gas\": \"0x61a8\""; // 25,000 gas after reserving value
    const replies = (try safeStateReplies(a, "1.5.0", 0)) ++ [_]mock.Reply{ try reply(a, gas_head), estimated, balance, simulated, head, chain, head, head };
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const output = try run(a, dir, try server.url(a), &.{ "safes", "deposit", safe, "--value", "100000", "--gas-price", "2", "--nonce", "5", "--out", file, "--account", "fixture" });
    try std.testing.expect(output.term == .exited and output.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stderr, "FixtureBroadcastStopped") != null);
    const saved = try c.parse(a, try c.read(a, std.testing.io, file));
    try std.testing.expectEqualStrings("prepared", try c.string(c.field(saved, "state").?));
    const tx = c.field(saved, "transaction").?;
    try std.testing.expectEqualStrings("0x61a8", try c.string(c.field(tx, "gas").?));
    try std.testing.expectEqualStrings("0x2", try c.string(c.field(tx, "gasPrice").?));
    try std.testing.expectEqualStrings("0x5", try c.string(c.field(tx, "nonce").?));
    try std.testing.expectEqualStrings(actor, try c.string(c.field(tx, "from").?));
    try serving.await(std.testing.io);
}

test "Safe previews and ordinary estimates use the active transaction gas cap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try expectActiveGasCap(a, dir, 1, 1_764_798_551);
    try expectActiveGasCap(a, dir, 130, 1_783_526_401);
}

fn expectActiveGasCap(a: c.A, dir: []const u8, chain_id: u64, timestamp: u64) !void {
    const chain_name = try a.print("{d}", .{chain_id});
    const header = try c.parse(a, try c.encode(a, .{
        .number = try a.print("0x{x}", .{23_935_694}),
        .timestamp = try a.print("0x{x}", .{timestamp}),
        .hash = hash,
        .gasLimit = try a.print("0x{x}", .{60_000_000}),
        .baseFeePerGas = "0x1",
    }));
    const chain = try reply(a, .{ .string = try a.print("0x{x}", .{chain_id}) });
    const head = try reply(a, header);
    const balance = try reply(a, .{ .string = "0xde0b6b3a7640000" });
    const cap = "0x1000000";
    var safe_state = try safeStateReplies(a, "1.5.0", 0);
    safe_state[0] = chain;
    safe_state[1] = head;

    var simulated = try reply(a, .{ .string = "0x" });
    simulated.request_contains = "\"gas\": \"" ++ cap ++ "\"";
    const gas_failure: mock.Reply = .{
        .body = "[{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32000,\"message\":\"out of gas\"}}]",
        .request_contains = "\"gas\": \"0xb71b00\"", // 12,000,000
    };
    for ([_]u64{ 15_000_000, 10_000_000 }) |estimate| {
        var estimated = try reply(a, .{ .string = try a.print("0x{x}", .{estimate}) });
        estimated.request_contains = "eth_estimateGas";
        const first_call: []const mock.Reply = if (estimate == 10_000_000) &.{gas_failure} else &.{};
        const replies = try std.mem.concat(a, mock.Reply, &.{ &safe_state, &.{ head, estimated, balance }, first_call, &.{ simulated, head } });
        var server = try mock.Server.init(std.testing.io, replies);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const output = try runWithFormat(a, dir, try server.url(a), chain_name, &.{ "safes", "deposit", safe, "--value", "1", "--from", actor, "--gas-price", "2", "--dry-run" }, .current, true);
        try success(output);
        const report = try c.parse(a, output.stdout);
        try std.testing.expectEqualStrings(cap, try c.string(c.field(c.field(report, "transaction").?, "gas").?));
        try serving.await(std.testing.io);
    }

    const file = try a.print("{s}/transaction-{d}.json", .{ dir, chain_id });
    try c.write(std.testing.io, file, try c.encode(a, .{ .chainId = chain_id, .from = actor, .to = safe, .data = "0x", .value = "1" }), false);
    var estimated = try reply(a, .{ .string = "0xe4e1c0" }); // 15,000,000
    estimated.request_contains = "eth_estimateGas";
    const replies = [_]mock.Reply{ chain, head, head, estimated, balance, head };
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const output = try runWithFormat(a, dir, try server.url(a), chain_name, &.{ "transactions", "estimate", file, "--from", actor, "--gas-price", "2" }, .current, true);
    try success(output);
    const estimate = try c.parse(a, output.stdout);
    try std.testing.expectEqual(@as(u256, 1 << 24), try c.number(a, c.field(estimate, "gasLimit").?));
    try std.testing.expectEqualStrings(cap, try c.string(c.field(c.field(estimate, "transaction").?, "gas").?));
    try serving.await(std.testing.io);
}

test "Safe deployment previews and estimates update a report after successful preflight" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const file = try a.print("{s}/deployment.json", .{dir});
    const keccak = @import("miniscript").bytecode.hash;
    const factory_hash = try c.hex(a, keccak(&.{ 0x60, 0 }));
    const singleton_hash = try c.hex(a, keccak(&.{ 0x60, 1 }));
    var gas_head = try c.parse(a, block);
    try gas_head.object.put(a, "gasLimit", .{ .string = "0x1000000" });
    try gas_head.object.put(a, "baseFeePerGas", .{ .string = "0x1" });
    const head = try reply(a, gas_head);
    const state = [_]mock.Reply{
        try reply(a, .{ .string = "0xa4b1" }),
        head,
        try reply(a, .{ .string = "0x6000" }),
        try reply(a, .{ .string = "0x6001" }),
        try safeReply(a, &.{"string"}, &.{.{ .string = "0.1.0" }}),
    };
    var estimate = try reply(a, .{ .string = "0x20000" });
    estimate.request_contains = "eth_estimateGas";
    var balance = try reply(a, .{ .string = "0x445c0" }); // 280,000 wei
    balance.request_contains = "eth_getBalance";
    const options: []const []const u8 = &.{
        "safes",            "deploy",       "--safe-version",             "0.1.0",
        "--proxy-factory",  factory,        "--proxy-factory-code-hash",  factory_hash,
        "--safe-singleton", module_address, "--safe-singleton-code-hash", singleton_hash,
        "--owners",         actor,          "--max-fee",                  "2",
        "--priority-fee",   "1",            "--dry-run",
    };
    const cases = [_]struct { has_sender: bool, estimate: bool }{
        .{ .has_sender = true, .estimate = false },
        .{ .has_sender = false, .estimate = false },
        .{ .has_sender = false, .estimate = true },
        .{ .has_sender = true, .estimate = true },
    };
    for (cases) |scenario| {
        const has_sender = scenario.has_sender;
        var simulation = try safeReply(a, &.{"address"}, &.{.{ .string = safe }});
        simulation.request_contains = if (has_sender) "\"gas\": \"0x222e0\"" else "\"value\": \"0x0\"\n      }";
        const fee_replies: []const mock.Reply = if (has_sender) &.{ head, estimate, balance } else &.{};
        const estimate_replies: []const mock.Reply = if (has_sender and scenario.estimate) &.{ state[0], head, head, estimate, balance, head } else &.{};
        const replies: []const mock.Reply = if (scenario.estimate and !has_sender)
            &.{}
        else
            try std.mem.concat(a, mock.Reply, &.{ &state, fee_replies, &.{ simulation, head }, estimate_replies });
        var server = try mock.Server.init(std.testing.io, replies);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const from_option: []const []const u8 = if (has_sender) &.{ "--from", actor } else &.{};
        const output_option: []const []const u8 = if (scenario.estimate) &.{ "--estimate", "--out", file } else &.{};
        const output = try run(a, dir, try server.url(a), try std.mem.concat(a, []const u8, &.{ options, from_option, output_option }));
        if (scenario.estimate and !has_sender) {
            try std.testing.expect(output.term == .exited and output.term.exited != 0);
            const failure = c.field(try c.parse(a, output.stderr), "error").?;
            try std.testing.expectEqualStrings("SignerRequired", try c.string(c.field(failure, "code").?));
            try std.testing.expect(std.mem.indexOf(u8, try c.string(c.field(failure, "message").?), "--from ADDRESS") != null);
            try std.testing.expectError(error.FileNotFound, c.read(a, std.testing.io, file));
            try serving.await(std.testing.io);
            continue;
        }
        try success(output);
        const body = try c.parse(a, output.stdout);
        const result = if (scenario.estimate) c.field(body, "prepared").? else body;
        if (scenario.estimate) {
            const saved = try c.parse(a, try c.read(a, std.testing.io, file));
            try std.testing.expectEqualStrings(try c.encode(a, result), try c.encode(a, saved));
            try std.testing.expectEqual(@as(u256, 140_000), try c.number(a, c.field(c.field(body, "estimate").?, "gasLimit").?));
        }
        const deployed = c.field(result, "deployments").?.array.items[0];
        try std.testing.expectEqualStrings(safe, try c.string(c.field(deployed, "address").?));
        const tx = c.field(result, "transaction").?;
        try std.testing.expectEqual(has_sender, c.field(tx, "gas") != null);
        try std.testing.expectEqualStrings("0x2", try c.string(c.field(tx, "maxFeePerGas").?));
        try serving.await(std.testing.io);
    }
}

test "AuthAccount owner signing is available and regular Safe submission routes are rejected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const profile_file = try a.print("{s}/auth.json", .{dir});
    const intent_file = try a.print("{s}/intent.json", .{dir});
    const signatures_file = try a.print("{s}/signatures.json", .{dir});
    const origin = "https://example.test";
    const rp = "example.test";
    var rp_hash: [32]u8 = undefined;
    var credential_hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(rp, &rp_hash, .{});
    std.crypto.hash.sha2.Sha256.hash(&.{1}, &credential_hash, .{});
    const keccak = @import("miniscript").bytecode.hash;
    var id_preimage: [128]u8 = undefined;
    std.mem.writeInt(u256, id_preimage[0..32], keccak("ChainwallWebAuthnAuthIdKey(address registry,bytes32 rpIdHash,bytes32 credHash)"), .big);
    std.mem.writeInt(u256, id_preimage[32..64], try c.word(registry), .big);
    id_preimage[64..96].* = rp_hash;
    id_preimage[96..128].* = credential_hash;
    try c.write(std.testing.io, profile_file, try c.encode(a, .{
        .chainId = 42161,
        .registry = registry,
        .authAccount = actor,
        .origin = origin,
        .rpId = rp,
        .rpIdHash = try abi.hex(a, &rp_hash),
        .credHash = try abi.hex(a, &credential_hash),
        .idKey = try c.hex(a, keccak(&id_preimage)),
        .credentialId = "0x01",
        .requireUserVerification = true,
    }), false);
    try c.write(std.testing.io, intent_file, try c.encode(a, .{
        .schemaVersion = 1,
        .chainId = 42161,
        .safe = safe,
        .safeVersion = "1.5.0",
        .singleton = factory,
        .proxyCodeHash = hash,
        .singletonCodeHash = hash,
        .safeNonce = 0,
        .transactionHash = hash,
        .safeTransaction = .{ .to = actor, .value = 0, .data = "0x", .operation = 0, .safeTxGas = 0, .baseGas = 0, .gasPrice = 0, .gasToken = safe, .refundReceiver = safe },
    }), false);
    try c.write(std.testing.io, signatures_file, try c.encode(a, .{.{ .transactionHash = hash, .signer = actor }}), false);
    const cases: []const []const []const u8 = &.{
        &.{ "safes", "tx", "approve", intent_file, "--dry-run" },
        &.{ "safes", "tx", "approve", intent_file },
        &.{ "safes", "tx", "simulate", intent_file, "--signatures-file", signatures_file },
        &.{ "safes", "tx", "execute", intent_file, "--signatures-file", signatures_file },
        &.{ "safes", "deploy", "--owners", actor, "--salt", "7", "--dry-run" },
        &.{ "safes", "modules", "execute", safe, actor, "--dry-run" },
    };
    const auth_options: []const []const u8 = &.{ "--auth-profile", profile_file, "--no-browser", "--approval-timeout", "1" };
    for ([_][]const []const u8{ &.{ "--account", "fixture" }, &.{ "--bundler-url", "https://bundler.invalid" } }) |route| {
        for (cases) |command| {
            const args = try std.mem.concat(a, []const u8, &.{ command, auth_options, route });
            const output = try run(a, dir, "http://127.0.0.1:1", args);
            try std.testing.expect(output.term == .exited and output.term.exited != 0);
            const failure = c.field(try c.parse(a, output.stderr), "error").?;
            try std.testing.expectEqualStrings("SafeAuthSubmissionUnsupported", try c.string(c.field(failure, "code").?));
            try std.testing.expect(!c.field(c.field(failure, "recovery").?, "submissionAttempted").?.bool);
        }
    }
    const replies = (try safeStateReplies(a, "1.5.0", 0)) ++ [_]mock.Reply{try reply(a, try c.parse(a, block))};
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const output = try run(a, dir, try server.url(a), &.{ "safes", "messages", "sign", safe, "0xabcd", "--dry-run", "--auth-profile", profile_file });
    try success(output);
    const signing = try c.parse(a, output.stdout);
    try std.testing.expectEqualStrings(actor, try c.string(c.field(signing, "signer").?));
    try std.testing.expectEqualStrings("contract", try c.string(c.field(signing, "signatureType").?));
    try serving.await(std.testing.io);
}

test "Safe module simulation uses the module caller without outer fees or nonce" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const state = try safeStateReplies(a, "1.5.0", 0);
    const enabled = try safeReply(a, &.{"bool"}, &.{.{ .bool = true }});
    for ([_]bool{ true, false }) |inner_success| {
        var simulation = try safeReply(a, &.{ "bool", "bytes" }, &.{ .{ .bool = inner_success }, .{ .string = "0xabcd" } });
        simulation.request_contains = "\"from\": \"" ++ module_address ++ "\"";
        const replies = state ++ [_]mock.Reply{ enabled, simulation, try reply(a, try c.parse(a, block)) };
        var server = try mock.Server.init(std.testing.io, replies[0..if (inner_success) replies.len else replies.len - 1]);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const output = try run(a, dir, try server.url(a), &.{ "safes", "modules", "simulate", safe, actor, "--from", module_address, "--return-data", "--gas-price", "1gwei", "--nonce", "2", "--dry-run" });
        if (inner_success) {
            try success(output);
            const result = try c.parse(a, output.stdout);
            const tx = c.field(result, "transaction").?;
            try std.testing.expectEqualStrings(module_address, try c.string(c.field(tx, "from").?));
            try std.testing.expect(c.field(tx, "gasPrice") == null and c.field(tx, "nonce") == null);
            try std.testing.expectEqualStrings("0xabcd", try c.string(c.field(result, "simulatedReturnData").?));
        } else {
            try std.testing.expect(output.term == .exited and output.term.exited != 0);
            const failure = c.field(try c.parse(a, output.stderr), "error").?;
            try std.testing.expectEqualStrings("SafeExecutionSimulationFailed", try c.string(c.field(failure, "code").?));
        }
        try serving.await(std.testing.io);
    }
}

test "doctor fails when cast send does not support raw calldata" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const result = try runWithCast(a, dir, "http://127.0.0.1:1", &.{"doctor"}, .legacy);
    try std.testing.expect(result.term == .exited and result.term.exited != 0);
    const report = try c.parse(a, result.stdout);
    try std.testing.expect(!c.field(report, "ok").?.bool);
    try std.testing.expectEqualStrings(release_version, try c.string(c.field(report, "chainwall").?));
    const cast = c.field(report, "cast").?;
    try std.testing.expectEqualStrings("IncompatibleFoundrySend", try c.string(c.field(cast, "code").?));
    try std.testing.expect(std.mem.indexOf(u8, try c.string(c.field(cast, "action").?), "foundryup --install 1.8.6") != null);
}

test "RPC chain mismatch reaches human and JSON command errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |json| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        var server = try mock.Server.init(std.testing.io, &.{try reply(a, .{ .string = "0x1" })});
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const url = try a.print("{s}/secret-key", .{try server.url(a)});
        try success(try run(a, dir, url, &.{ "rpc", "add", "wrong-chain" }));
        const result = try runWithFormat(a, dir, url, "arbitrum", &.{ "rpc", "use", "wrong-chain" }, .current, json);
        try std.testing.expect(result.term == .exited and result.term.exited != 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "wrong-chain: RpcChainMismatch (endpoint reports 1, profile expects 42161)"));
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "secret-key") == null);
        if (json) {
            const failure = c.field(try c.parse(a, result.stderr), "error").?;
            try std.testing.expectEqualStrings("NoHealthyRpcEndpoint", try c.string(c.field(failure, "code").?));
        }
        try serving.await(std.testing.io);
        try std.testing.expectEqual(@as(usize, 1), server.requests);
    }
}

test "captured contract errors are decoded and redacted in human and JSON output" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    for ([_]bool{ false, true }) |json| {
        const result = try runWithFormat(a, dir, "https://provider.example/secret-key/fixture-revert", "arbitrum", &.{ "registry", "paused" }, .current, json);
        try std.testing.expect(result.term == .exited and result.term.exited != 0);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "Decoded revert:"));
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "InvalidFeedConfiguration") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "0xbed8168a") != null);
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "secret-key") == null);
        if (json) {
            const failure = c.field(try c.parse(a, result.stderr), "error").?;
            try std.testing.expectEqualStrings("CastFailed", try c.string(c.field(failure, "code").?));
        }
    }
}

test "real CLI preserves account, Safe and module routes and envelopes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try c.write(std.testing.io, try a.print("{s}/default.toml", .{dir}), "interact = '" ++ interact ++ "'\n", false);
    const file = try a.print("{s}/operation.json", .{dir});
    try c.write(std.testing.io, file, try c.encode(a, .{ .version = 2, .chainId = 42161, .operationId = 1, .interactionId = hash, .policyId = hash, .safe = safe, .nativeValue = 0, .deadline = 1000, .args = .{}, .executionBindingHash = hash, .payloadHash = hash, .creator = actor, .createdAt = 1 }), false);
    const local = "http://127.0.0.1:1";
    const account = try run(a, dir, local, &.{ "operations", "execute", file, "--via", "account", "--dry-run" });
    try success(account);
    const envelope = try c.parse(a, account.stdout);
    try std.testing.expectEqualStrings(interact, try c.string(c.field(envelope, "to").?));
    const auxiliary = try contracts.Catalog.loadAuxiliary(a);
    const method = try auxiliary.find("interact", "executeFromAccount");
    const expected = try abi.calldata(a, method.abi, try abi.array(a, &.{ try abi.uint(a, 1), .{ .string = hash }, try abi.array(a, &.{}), try abi.uint(a, 100000) }));
    try std.testing.expectEqualStrings(expected, try c.string(c.field(envelope, "data").?));

    const signing = try run(a, dir, local, &.{ "operations", "sign-actor", file, "--via", "safe", "--from", actor, "--dry-run" });
    try success(signing);
    var auth = try c.parse(a, signing.stdout);
    try auth.object.put(a, "signature", .{ .string = "0x12" });
    const signature = try a.print("{s}/actor.json", .{dir});
    try c.write(std.testing.io, signature, try c.encode(a, auth), false);
    const safe_output = try run(a, dir, local, &.{ "operations", "execute", file, "--via", "safe", "--actor-signature-file", signature, "--dry-run" });
    try success(safe_output);
    const safe_tx = c.field(try c.parse(a, safe_output.stdout), "transaction").?;
    try std.testing.expectEqualStrings(safe, try c.string(c.field(safe_tx, "to").?));
    try std.testing.expect(std.mem.startsWith(u8, try c.string(c.field(safe_tx, "data").?), "0x6a761202"));

    const cat = try contracts.Catalog.load(a);
    const releases = try contracts.Catalog.loadReleases(a);
    const ms = @import("miniscript");
    const replies = [_]mock.Reply{
        try reply(a, .{ .string = "0xa4b1" }),                                                                                                                     try reply(a, try c.parse(a, block)),                                                                                                                 try reply(a, .{ .string = "0x6000" }),
        try contractReply(a, cat, "accounts", "isSafeAllowed", &.{.{ .bool = true }}),                                                                             try contractReply(a, cat, "capabilities", "getCapabilityActors", &.{try abi.array(a, &.{.{ .string = factory }})}),                                  try reply(a, .{ .string = "0x6000" }),
        try contractReply(a, releases, "release-safeFactory", "chainwallComponentId", &.{.{ .string = try c.hex(a, ms.bytecode.hash("Chainwall.SafeFactory")) }}), try contractReply(a, releases, "release-safeFactory", "isSafe", &.{.{ .bool = true }}),                                                              try contractReply(a, releases, "release-safeFactory", "INTERACT_CONTRACT", &.{.{ .string = interact }}),
        try contractReply(a, releases, "release-safeFactory", "validateManagedSafe", &.{}),                                                                        try contractReply(a, releases, "release-safeFactory", "MODULE_CONTRACT", &.{.{ .string = module_address }}),                                         try contractReply(a, releases, "release-safeFactory", "INDEXING_ENABLED", &.{.{ .bool = false }}),
        try contractReply(a, auxiliary, "safe", "isModuleEnabled", &.{.{ .bool = true }}),                                                                         try contractReply(a, releases, "release-okModule", "chainwallComponentId", &.{.{ .string = try c.hex(a, ms.bytecode.hash("Chainwall.OKModule")) }}), try contractReply(a, releases, "release-okModule", "INTERACTION", &.{.{ .string = interact }}),
        try contractReply(a, releases, "release-okModule", "validateSafeExtensions", &.{}),                                                                        try reply(a, try c.parse(a, block)),                                                                                                                 try reply(a, try c.parse(a, block)),
    };
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const module_output = try run(a, dir, try server.url(a), &.{ "operations", "execute", file, "--via", "module", "--from", actor, "--dry-run" });
    try success(module_output);
    const result = try c.parse(a, module_output.stdout);
    try std.testing.expectEqualStrings("module", try c.string(c.field(result, "via").?));
    const transaction = c.field(result, "transaction").?;
    try std.testing.expectEqualStrings(module_address, try c.string(c.field(transaction, "to").?));
    const module_method = try releases.find("release-okModule", "executeInteraction");
    try std.testing.expectEqualStrings(module_method.signature, try c.string(c.field(transaction, "function").?));
    try serving.await(std.testing.io);
    try std.testing.expectEqual(replies.len, server.requests);
}

test "real CLI rejects inapplicable flags before changing configuration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const doctor = try run(a, dir, "http://127.0.0.1:1", &.{"doctor"});
    try success(doctor);
    const report = try c.parse(a, doctor.stdout);
    try std.testing.expect(c.field(report, "ok").?.bool);
    try std.testing.expectEqualStrings(release_version, try c.string(c.field(report, "chainwall").?));
    const source = try a.print("{s}/source.ls", .{dir});
    const settings = try a.print("{s}/settings.json", .{dir});
    try c.write(std.testing.io, source, "1", false);
    try c.write(std.testing.io, settings, "{\"optimizationTypo\":\"size\"}", false);
    const invalid_settings = try run(a, dir, "http://127.0.0.1:1", &.{ "compile", source, "--settings", settings });
    try std.testing.expect(invalid_settings.term == .exited and invalid_settings.term.exited != 0);
    const input_error = c.field(try c.parse(a, invalid_settings.stderr), "error").?;
    try std.testing.expectEqualStrings("/optimizationTypo", try c.string(c.field(input_error, "field").?));
    try std.testing.expectEqualStrings("JsonInputValidationFailed", try c.string(c.field(input_error, "code").?));
    const failed = try run(a, dir, "http://127.0.0.1:1", &.{ "config", "set", "editor", "review-editor", "--estimate" });
    try std.testing.expect(failed.term == .exited and failed.term.exited != 0);
    const error_record = try c.parse(a, failed.stderr);
    try std.testing.expectEqual(@as(u256, 1), try c.number(a, c.field(error_record, "schemaVersion").?));
    try std.testing.expect(!c.field(error_record, "ok").?.bool);
    const path = try a.print("{s}/default.toml", .{dir});
    try std.testing.expectError(error.FileNotFound, c.read(a, std.testing.io, path));
    try success(try run(a, dir, "http://127.0.0.1:1", &.{ "config", "set", "editor", "review-editor" }));
    try std.testing.expect(std.mem.indexOf(u8, try c.read(a, std.testing.io, path), "review-editor") != null);
}

test "config updates explain when a command option shadows the saved value" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const changed = try run(a, dir, "http://127.0.0.1:1", &.{ "config", "set", "instance", interact });
    try success(changed);
    const explanation = try run(a, dir, "http://127.0.0.1:1", &.{ "config", "explain", "instance" });
    try success(explanation);
    const entry = c.field(try c.parse(a, explanation.stdout), "settings").?.array.items[0];
    try std.testing.expectEqualStrings(registry, try c.string(c.field(entry, "value").?));
    try std.testing.expectEqualStrings("instance", try c.string(c.field(entry, "source").?));
    try std.testing.expectEqualStrings("instance", try c.string(c.field(entry, "shadowedProfileKeys").?.array.items[0]));
    const saved = try @import("config.zig").load(a, std.testing.io, dir, "default");
    try std.testing.expectEqualStrings(interact, saved.get("instance").?);
}

test "a stopped broadcast retains the actual signer nonce and block in its recovery journal" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const replies = [_]mock.Reply{
        try reply(a, .{ .string = "0xa4b1" }), try reply(a, try c.parse(a, block)),
        try reply(a, .{ .string = "0x5" }),    try reply(a, try c.parse(a, block)),
    };
    var server = try mock.Server.init(std.testing.io, &replies);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const output = try run(a, dir, try server.url(a), &.{ "registry", "pause", "--account", "fixture" });
    try std.testing.expect(output.term == .exited and output.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, output.stderr, "FixtureBroadcastStopped") != null);
    const journals = try @import("logs.zig").list(a, std.testing.io, dir);
    try std.testing.expectEqual(@as(usize, 1), journals.len);
    const journal = try c.parse(a, try c.read(a, std.testing.io, journals[0].path));
    const intent = c.field(c.field(journal, "submissions").?.array.items[0], "transaction").?;
    try std.testing.expectEqualStrings(actor, try c.string(c.field(intent, "from").?));
    try std.testing.expectEqual(@as(u256, 5), try c.number(a, c.field(intent, "nonce").?));
    try std.testing.expectEqual(@as(u256, 42161), try c.number(a, c.field(intent, "chainId").?));
    try std.testing.expectEqualStrings(hash, try c.string(c.field(c.field(intent, "submissionBlock").?, "hash").?));
    try serving.await(std.testing.io);
}

test "explicit terms document verification works offline and rejects changed bytes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const file = try a.print("{s}/terms.txt", .{dir});
    const output = try a.print("{s}/verified.txt", .{dir});
    const document = "Example terms\r\n";
    try c.write(std.testing.io, file, document, false);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(document, &digest, .{});
    const expected = try abi.hex(a, &digest);
    const uri = "ipfs://QmYwAPJzv5CZsnAzt8auVZRnGgWNxT5P8M28DQ4NhM5wq6/terms.txt";
    const checked = try run(a, dir, "not-an-rpc-url", &.{ "terms", "document", uri, expected, "--document-file", file, "--offline", "--out", output });
    try success(checked);
    const report = try c.parse(a, checked.stdout);
    try std.testing.expectEqualStrings("not-checked", try c.string(c.field(report, "publicationStatus").?));
    try std.testing.expect(c.field(report, "block") == null);
    try std.testing.expectEqualStrings(document, try c.read(a, std.testing.io, output));
    const automatic = try run(a, dir, "not-an-rpc-url", &.{ "terms", "document", uri, expected, "--document-file", file });
    try success(automatic);
    try c.write(std.testing.io, file, "Example terms\n", true);
    const mismatch = try run(a, dir, "not-an-rpc-url", &.{ "terms", "document", uri, expected, "--document-file", file });
    try std.testing.expect(mismatch.term == .exited and mismatch.term.exited != 0);
    try std.testing.expect(std.mem.indexOf(u8, mismatch.stderr, "TermsDocumentHashMismatch") != null);
    const missing = try run(a, dir, "not-an-rpc-url", &.{ "terms", "document", "--offline" });
    try std.testing.expect(std.mem.indexOf(u8, missing.stderr, "OfflineTermsInputsRequired") != null);
}

test "proposal reconciliation recovers prepared files idempotently and rejects unrelated evidence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    try c.write(std.testing.io, try a.print("{s}/default.toml", .{dir}), "interact = '" ++ interact ++ "'\n", false);
    const cat = try contracts.Catalog.loadAuxiliary(a);
    const method = try cat.find("interact", "getPayloadHash");
    var params = std.json.Array.init(a);
    try params.appendSlice(c.field(method.abi, "inputs").?.array.items);
    try params.appendSlice((try abi.parameters(a, &.{"bytes32"})).array.items);
    const payload_hash = try c.hex(a, @import("miniscript").bytecode.hash(try abi.encode(a, .{ .array = params }, try abi.array(a, &.{ .{ .string = hash }, try abi.array(a, &.{}), .{ .string = hash }, try abi.uint(a, 1000), try abi.uint(a, 0), .{ .string = safe }, .{ .string = hash } }))));
    const payload = try c.parse(a, try c.encode(a, .{ .version = 2, .chainId = 42161, .operationId = 0, .interactionId = hash, .policyId = hash, .safe = safe, .nativeValue = 0, .deadline = 1000, .args = [_]c.Value{}, .executionBindingHash = hash, .payloadHash = payload_hash, .creator = actor, .createdAt = 0 }));
    const file = try a.print("{s}/prepared.json", .{dir});
    try c.write(std.testing.io, file, try c.encode(a, .{ .payload = payload, .state = "prepared" }), false);
    const calldata = try abi.calldata(a, (try cat.find("interact", "propose")).abi, try abi.array(a, &.{ .{ .string = payload_hash }, .{ .string = hash }, try abi.uint(a, 1000), try abi.uint(a, 0), .{ .string = safe } }));
    const topic = try c.hex(a, @import("miniscript").bytecode.hash("OperationProposed(uint256)"));
    var saved: ?[]const u8 = null;
    for (0..4) |scenario| {
        const tx = try c.parse(a, try c.encode(a, .{ .hash = hash, .to = interact, .from = actor, .value = "0x0", .chainId = "0xa4b1", .blockHash = hash, .blockNumber = "0x64", .input = if (scenario == 2) "0x1234" else calldata }));
        const receipt = try c.parse(a, try c.encode(a, .{ .transactionHash = hash, .status = if (scenario == 3) "0x0" else "0x1", .blockHash = hash, .blockNumber = "0x64", .logs = .{.{ .address = interact, .topics = .{ topic, try c.hex(a, @as(u256, 7)) }, .data = "0x", .transactionHash = hash, .blockHash = hash, .blockNumber = "0x64" }} }));
        const replies = [_]mock.Reply{
            try reply(a, .{ .string = "0xa4b1" }),
            try reply(a, try c.parse(a, block)),
            try reply(a, .{ .string = "0x6000" }),
            .{ .body = try c.encode(a, .{ .{ .jsonrpc = "2.0", .id = 1, .result = try c.hex(a, @import("miniscript").bytecode.hash("Chainwall.Interact")) }, .{ .jsonrpc = "2.0", .id = 2, .result = try c.hex(a, try c.word(registry)) } }) },
            try reply(a, tx),
            try reply(a, receipt),
            try reply(a, try c.parse(a, block)),
            try reply(a, try c.parse(a, block)),
            try reply(a, try c.parse(a, block)),
        };
        var server = try mock.Server.init(std.testing.io, replies[0..(if (scenario < 2) @as(usize, 9) else 7)]);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const output = try run(a, dir, try server.url(a), if (scenario == 0) &.{ "operations", "reconcile", file, "--proposal-tx", hash } else &.{ "operations", "reconcile", file });
        if (scenario < 2) {
            try success(output);
            const record = try c.parse(a, try c.read(a, std.testing.io, file));
            try std.testing.expectEqual(7, try c.number(a, c.field(c.field(record, "payload").?, "operationId").?));
            try std.testing.expectEqual(100, try c.number(a, c.field(c.field(record, "payload").?, "createdAt").?));
            try std.testing.expect(!c.field(try c.parse(a, output.stdout), "submitted").?.bool);
            if (saved) |previous| try std.testing.expectEqualStrings(previous, try c.read(a, std.testing.io, file));
            saved = try c.read(a, std.testing.io, file);
        } else {
            try std.testing.expect(output.term == .exited and output.term.exited != 0);
            try std.testing.expectEqualStrings(saved.?, try c.read(a, std.testing.io, file));
        }
        try serving.await(std.testing.io);
    }
}

test "submitted transaction links appear once per hash including repriced replacements" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const input = "0xb3de648b0000000000000000000000000000000000000000000000000000000000000001";
    const replacement_hash = "0x0000000000000000000000000000000000000000000000000000000000000002";
    for ([_]bool{ false, true }) |repriced| {
        const receipt_hash = if (repriced) replacement_hash else hash;
        const transaction = try c.parse(a, try c.encode(a, .{ .hash = receipt_hash, .from = actor, .to = registry, .nonce = "0x5", .value = "0x0", .input = input, .chainId = "0xa4b1", .blockHash = hash, .blockNumber = "0x64" }));
        const receipt = try c.parse(a, try c.encode(a, .{ .transactionHash = receipt_hash, .status = "0x1", .from = actor, .to = registry, .blockHash = hash, .blockNumber = "0x64", .logs = .{} }));
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
        var replies: std.ArrayList(mock.Reply) = .empty;
        try replies.appendSlice(a, &.{
            try reply(a, .{ .string = "0xa4b1" }),                                                                                                                                                                       try reply(a, try c.parse(a, block)),
            try reply(a, .{ .string = "0x5" }),                                                                                                                                                                          try reply(a, try c.parse(a, block)),
            try reply(a, .{ .string = "0xa4b1" }),                                                                                                                                                                       try reply(a, try c.parse(a, block)),
            .{ .body = try c.encode(a, .{ .{ .jsonrpc = "2.0", .id = 1, .result = if (repriced) c.Value.null else transaction }, .{ .jsonrpc = "2.0", .id = 2, .result = if (repriced) c.Value.null else receipt } }) },
        });
        if (repriced) {
            const full_block = try c.parse(a, try c.encode(a, .{ .number = "0x64", .timestamp = "0x64", .hash = hash, .transactions = .{transaction} }));
            try replies.appendSlice(a, &.{ try reply(a, .{ .string = "0x6" }), try reply(a, full_block), try reply(a, receipt) });
        }
        try replies.appendSlice(a, &.{ try reply(a, try c.parse(a, block)), try reply(a, try c.parse(a, block)) });
        var server = try mock.Server.init(std.testing.io, replies.items);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const result = try runWithCast(a, dir, try server.url(a), &.{ "registry", "pause", "--account", "fixture" }, .mined);
        try success(result);
        const report = try c.parse(a, result.stdout);
        try std.testing.expectEqualStrings("confirmed", try c.string(c.field(report, "status").?));
        try std.testing.expectEqualStrings(receipt_hash, try c.string(c.field(c.field(report, "receipt").?, "transactionHash").?));
        const expected: usize = if (repriced) 2 else 1;
        try std.testing.expectEqual(expected, std.mem.count(u8, result.stderr, "Transaction:"));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "Submitted:"));
        try std.testing.expect(std.mem.indexOf(u8, result.stderr, "https://arbiscan.io/tx/" ++ hash) != null);
        if (repriced) try std.testing.expect(std.mem.indexOf(u8, result.stderr, "https://arbiscan.io/tx/" ++ replacement_hash) != null);
        try serving.await(std.testing.io);
        try std.testing.expectEqual(replies.items.len, server.requests);
    }
}

test "independent owners review actual Safe fields and pin the hash before signing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const file = try a.print("{s}/intent.json", .{dir});
    const saved = try a.print("{s}/review.json", .{dir});
    // Independently computed from the two ABI-encoded EIP-712 hashes.
    const digest = "0xa3d6a89a6d8a43435b9aaabfdde48b585779a2f0e06fd502b315fa6efcb33633";
    const zero = "0x0000000000000000000000000000000000000000";
    const doc = .{
        .schemaVersion = 1,
        .safe = safe,
        .safeVersion = "1.5.0",
        .chainId = 42161,
        .singleton = factory,
        .proxyCodeHash = "0x07ad118d6cc8642c86c03827f276d8b791a65e5c99a3845faf186be720a1455d",
        .singletonCodeHash = "0x309c67890bde4c575dc23d2cc3b5c3a3d599e312e980e9b61b5bc8f3cd87c8bb",
        .safeNonce = 7,
        .transactionHash = digest,
        .safeTransaction = .{ .to = actor, .value = "10000000000000000", .data = "0x", .operation = 0, .safeTxGas = 0, .baseGas = 0, .gasPrice = 0, .gasToken = zero, .refundReceiver = zero },
        .threshold = 9,
        .typedData = .{ .message = .{ .to = module_address, .value = "123456" } },
    };
    try c.write(std.testing.io, file, try c.encode(a, doc), false);
    const state = try safeStateReplies(a, "1.5.0", 6);
    var hash_response = try reply(a, .{ .string = digest });
    hash_response.request_contains = "0xd8d11f78"; // getTransactionHash
    const replies = state ++ [_]mock.Reply{ hash_response, try reply(a, try c.parse(a, block)) };
    for ([_]bool{ false, true }) |signing| {
        var server = try mock.Server.init(std.testing.io, &replies);
        defer server.deinit();
        var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
        defer _ = serving.cancel(std.testing.io) catch {};
        const argv: []const []const u8 = if (signing)
            &.{ "safes", "tx", "sign", file, "--from", actor, "--dry-run", "--expect-hash", digest }
        else
            &.{ "safes", "tx", "review", file, "--out", saved, "--block", "100" };
        const output = try runWithFormat(a, dir, try server.url(a), "arbitrum", argv, .current, false);
        try success(output);
        const review_text = if (signing) output.stderr else output.stdout;
        for ([_][]const u8{ "1 of 1 owners", "future nonce", actor, "0.01", digest }) |expected| {
            try std.testing.expect(std.mem.indexOf(u8, review_text, expected) != null);
        }
        try std.testing.expect(std.mem.indexOf(u8, review_text, module_address) == null);
        if (signing) {
            const preview = try c.parse(a, output.stdout);
            try std.testing.expectEqualStrings(digest, try c.string(c.field(preview, "transactionHash").?));
        }
        try serving.await(std.testing.io);
    }
    const report = try c.parse(a, try c.read(a, std.testing.io, saved));
    try std.testing.expectEqualStrings(digest, try c.string(c.field(report, "transactionHash").?));
    const call = c.field(report, "call").?;
    try std.testing.expectEqualStrings("10000000000000000", try c.string(c.field(call, "valueWei").?));
    const mismatch = state ++ [_]mock.Reply{try reply(a, .{ .string = hash })};
    var server = try mock.Server.init(std.testing.io, &mismatch);
    defer server.deinit();
    var serving = try std.testing.io.concurrent(mock.Server.serve, .{&server});
    defer _ = serving.cancel(std.testing.io) catch {};
    const failed = try run(a, dir, try server.url(a), &.{ "safes", "tx", "review", file });
    try std.testing.expect(failed.term == .exited and failed.term.exited != 0);
    try std.testing.expectEqualStrings("SafeTransactionMismatch", try c.string(c.field(c.field(try c.parse(a, failed.stderr), "error").?, "code").?));
    try serving.await(std.testing.io);
    for ([_][]const u8{ "sign", "approve" }) |verb| {
        const rejected = try run(a, dir, "http://127.0.0.1:1", &.{ "safes", "tx", verb, file, "--expect-hash", hash });
        try std.testing.expect(rejected.term == .exited and rejected.term.exited != 0);
        try std.testing.expectEqualStrings("SafeReviewHashMismatch", try c.string(c.field(c.field(try c.parse(a, rejected.stderr), "error").?, "code").?));
    }
}
