const std = @import("std");
const c = @import("common.zig");
const p = @import("safe_protocol.zig");
const abi = @import("abi_codec.zig");
const registry = @import("safe_registry.zig");
const intents = @import("safe_intents.zig");
const config = @import("config.zig");
const rpc = @import("rpc.zig");
const Cast = @import("cast.zig").Cast;
const Args = @import("args.zig").Args;

const Singleton = enum { l1, l2, @"chain-aware" };
const default_version = "1.5.0";
const Handler = union(enum) { address: p.Address, default };
const creation_code: p.Function = .{ .name = "proxyCreationCode", .outputs = &.{"bytes"} };
const setup_l2: p.Function = .{ .name = "setupToL2", .inputs = &.{"address"} };

const Method = enum {
    createProxy,
    createProxyWithNonce,
    createProxyWithCallback,
    createProxyWithNonceL2,
    createChainSpecificProxyWithNonce,
    createChainSpecificProxyWithNonceL2,

    fn function(method: Method) p.Function {
        return .{ .name = @tagName(method), .inputs = switch (method) {
            .createProxy => &.{ "address", "bytes" },
            .createProxyWithCallback => &.{ "address", "bytes", "uint256", "address" },
            else => &.{ "address", "bytes", "uint256" },
        }, .outputs = &.{"address"} };
    }

    fn chainSpecific(method: Method) bool {
        return method == .createChainSpecificProxyWithNonce or method == .createChainSpecificProxyWithNonceL2;
    }
};

const Recipe = struct {
    version: p.Version,
    variant: ?registry.Variant = null,
    replay_factory: ?registry.FactoryDeployment = null,
    singleton: Singleton = .l1,
    override_factory: ?registry.Contract = null,
    override_singleton: ?registry.Contract = null,
    owners: []const p.Address,
    threshold: u256,
    salt: u256,
    method: Method,
    handler: Handler,
    payment_token: p.Address = 0,
    payment_receiver: p.Address = 0,

    fn factoryDeployment(recipe: Recipe, variant: registry.Variant) registry.FactoryDeployment {
        return recipe.replay_factory orelse .{
            .version = if (recipe.version == .@"1.2.0") .@"1.1.1" else recipe.version,
            .variant = variant,
        };
    }

    fn parse(a: c.A, args: *Args) !Recipe {
        const version = try p.Version.parse(args.get("safe-version") orelse default_version);
        const caps = version.capabilities();
        const variant = if (args.get("safe-deployment")) |raw| std.meta.stringToEnum(registry.Variant, raw) orelse return error.InvalidSafeDeploymentVariant else null;
        const singleton = std.meta.stringToEnum(Singleton, args.get("safe-variant") orelse "l1") orelse return error.InvalidSafeSingletonVariant;
        if (singleton != .l1 and !caps.safe_l2) return error.UnsupportedSafeCapability;
        const override_factory = try pinned(args, "proxy-factory", "proxy-factory-code-hash");
        const override_singleton = try pinned(args, "safe-singleton", "safe-singleton-code-hash");
        if (!caps.deterministic and (override_factory == null or override_singleton == null)) return error.SafeDeploymentPinsRequired;
        if (singleton == .@"chain-aware" and override_singleton != null) return error.ConflictingArguments;
        var owners: std.ArrayList(p.Address) = .empty;
        var raw_owners = std.mem.splitScalar(u8, args.get("owners") orelse return error.SafeOwnersRequired, ',');
        while (raw_owners.next()) |raw| try owners.append(a, try p.address(c.trim(raw)));
        try p.unique(a, owners.items, 0);
        const required = try c.word(args.get("threshold") orelse "1");
        try p.threshold(required, owners.items.len);
        const raw_salt = args.get("salt");
        const chain_specific = args.flag("chain-specific");
        const deployment_events = args.flag("deployment-events");
        const method: Method = if (!caps.deterministic) .createProxy else if (chain_specific)
            if (deployment_events) .createChainSpecificProxyWithNonceL2 else .createChainSpecificProxyWithNonce
        else if (deployment_events) .createProxyWithNonceL2 else .createProxyWithNonce;
        if (chain_specific and !caps.chain_specific or deployment_events and !version.atLeast(.@"1.5.0")) return error.UnsupportedSafeCapability;
        if (!caps.deterministic and raw_salt != null) return error.ConflictingArguments;
        const salt_nonce = if (caps.deterministic) try c.word(raw_salt orelse return error.SafeSaltRequired) else 0;
        const handler = try parseHandler(args.get("fallback-handler") orelse "none");
        if (!caps.fallback_handler and (handler != .address or handler.address != 0)) return error.UnsupportedSafeCapability;
        try args.finish();
        return .{
            .version = version,
            .variant = variant,
            .singleton = singleton,
            .override_factory = override_factory,
            .override_singleton = override_singleton,
            .owners = owners.items,
            .threshold = required,
            .salt = salt_nonce,
            .method = method,
            .handler = handler,
        };
    }
};

fn parseHandler(raw: []const u8) !Handler {
    if (c.eq(u8, raw, "default")) return .default;
    return .{ .address = if (c.eq(u8, raw, "none")) 0 else try p.address(raw) };
}

fn pinned(args: *Args, address_key: []const u8, hash_key: []const u8) !?registry.Contract {
    const address = args.get(address_key);
    const runtime_hash = args.get(hash_key);
    if (address == null and runtime_hash == null) return null;
    return .{
        .address = try p.member(try p.address(address orelse return error.SafeDeploymentPinsRequired), 0),
        .code_hash = try p.digest(runtime_hash orelse return error.SafeDeploymentPinsRequired),
    };
}

fn setupFunction(version: p.Version) p.Function {
    const owners = [_][]const u8{ "address[]", "uint256", "address", "bytes" };
    const payment = [_][]const u8{ "address", "uint256", "address" };
    return .{ .name = "setup", .inputs = switch (version.capabilities().setup) {
        .owners_only => &owners,
        .payment => &(owners ++ payment),
        .fallback_and_payment => &(owners ++ .{"address"} ++ payment),
    } };
}

const Assets = struct {
    factory: registry.Contract,
    singleton: registry.Contract,
    l2_singleton: ?registry.Contract = null,
    setup: ?registry.Contract = null,
    handler: p.Address,
    handler_hash: ?u256 = null,

    fn final(assets: Assets, chain: u64) registry.Contract {
        return if (chain != 1) assets.l2_singleton orelse assets.singleton else assets.singleton;
    }

    fn select(book: registry.Registry, recipe: Recipe, chain: u64, variant: registry.Variant) !Assets {
        const deployment = recipe.factoryDeployment(variant);
        const factory = recipe.override_factory orelse try book.require(.factory, deployment.version, chain, deployment.variant);
        const singleton = recipe.override_singleton orelse try book.require(if (recipe.singleton == .l2) .singleton_l2 else .singleton, recipe.version, chain, variant);
        const handler = switch (recipe.handler) {
            .address => |address| registry.Contract{ .address = address, .code_hash = 0 },
            .default => try book.require(.fallback_handler, if (recipe.version == .@"1.2.0") .@"1.1.1" else recipe.version, chain, variant),
        };
        const chain_aware = recipe.singleton == .@"chain-aware";
        return .{
            .factory = factory,
            .singleton = singleton,
            .handler = handler.address,
            .handler_hash = if (recipe.handler == .default) handler.code_hash else null,
            .l2_singleton = if (chain_aware) try book.require(.singleton_l2, recipe.version, chain, variant) else null,
            .setup = if (chain_aware) try book.require(.l2_setup, recipe.version, chain, variant) else null,
        };
    }

    fn verify(assets: *Assets, remote: *p.Remote, version: p.Version) !void {
        try assets.factory.verify(remote);
        try assets.singleton.verify(remote);
        if (assets.l2_singleton) |contract| try contract.verify(remote);
        if (assets.setup) |contract| try contract.verify(remote);
        if (assets.handler != 0) {
            const actual = try remote.codeHash(assets.handler);
            if (assets.handler_hash) |expected| if (expected != actual) return error.SafeCodeHashMismatch;
            assets.handler_hash = actual;
        }
        if (try p.Version.parse(try c.string(try remote.first(assets.singleton.address, p.version_call, &.{}))) != version) return error.SafeSingletonMismatch;
    }

    fn initializer(assets: Assets, a: c.A, recipe: Recipe) ![]const u8 {
        const setup_data = if (assets.l2_singleton) |l2| try setup_l2.data(a, &.{try p.addr(a, l2.address)}) else "0x";
        const values = [_]c.Value{
            try abi.array(a, try p.addresses(a, recipe.owners)),                 try abi.uint(a, recipe.threshold),
            try p.addr(a, if (assets.setup) |contract| contract.address else 0), .{ .string = setup_data },
            try p.addr(a, assets.handler),                                       try p.addr(a, recipe.payment_token),
            try abi.uint(a, 0),                                                  try p.addr(a, recipe.payment_receiver),
        };
        return setupFunction(recipe.version).data(a, switch (recipe.version.capabilities().setup) {
            .owners_only => values[0..4],
            .payment => &(values[0..4].* ++ values[5..8].*),
            .fallback_and_payment => &values,
        });
    }
};

fn derivedSalt(recipe: Recipe, initializer: []const u8, chain: u64) u256 {
    const nonce = if (recipe.method == .createProxyWithCallback) blk: {
        var with_callback: [52]u8 = @splat(0);
        std.mem.writeInt(u256, with_callback[0..32], recipe.salt, .big);
        break :blk p.hash(&with_callback);
    } else recipe.salt;
    const words = [_]u256{ p.hash(initializer), nonce, chain };
    return intents.hashWords(words[0..if (recipe.method.chainSpecific()) 3 else 2]);
}

fn predict(factory: p.Address, singleton: p.Address, creation: []const u8, salt: u256, variant: registry.Variant) !p.Address {
    if (variant == .zksync) {
        // zksolc returns the ContractDeployer calldata header instead of EVM
        // initcode. The versioned bytecode hash follows selector and salt.
        if (creation.len != 132 or creation[36] != 1 or creation[37] != 0) return error.InvalidSafeProxyCreationCode;
        const bytecode_hash = std.mem.readInt(u256, creation[36..68], .big);
        return @truncate(intents.hashWords(&.{ p.hash("zksyncCreate2"), factory, salt, bytecode_hash, intents.hashWords(&.{singleton}) }));
    }
    if (creation.len == 0) return error.InvalidSafeProxyCreationCode;
    var keccak = std.crypto.hash.sha3.Keccak256.init(.{});
    keccak.update(creation);
    var constructor: [32]u8 = undefined;
    std.mem.writeInt(u256, &constructor, singleton, .big);
    keccak.update(&constructor);
    var input: [85]u8 = undefined;
    input[0] = 0xff;
    std.mem.writeInt(p.Address, input[1..21], factory, .big);
    std.mem.writeInt(u256, input[21..53], salt, .big);
    input[53..85].* = keccak.finalResult();
    return @truncate(p.hash(&input));
}

const Plan = struct {
    assets: Assets,
    address: p.Address,
    data: []const u8,
    exists: bool,
    transaction: c.Value,

    fn preflight(remote: *p.Remote, cast: *Cast, recipe: Recipe, selected: Assets, variant: registry.Variant, sender: ?p.Address) !Plan {
        const a = remote.rpc.a;
        var assets = selected;
        try assets.verify(remote, recipe.version);
        const initializer = try assets.initializer(a, recipe);
        const factory_method = recipe.method.function();
        const values = [_]c.Value{ try p.addr(a, assets.singleton.address), .{ .string = initializer }, try abi.uint(a, recipe.salt), try p.addr(a, 0) };
        const data = try factory_method.data(a, values[0..factory_method.inputs.len]);
        var envelope = try intents.relayEnvelope(cast, assets.factory.address, data, sender);

        var address: p.Address = 0;
        var exists = false;
        if (recipe.version.capabilities().deterministic) {
            address = try predicted(remote, assets.factory.address, assets.singleton.address, initializer, recipe, recipe.factoryDeployment(variant).variant);
            exists = (try remote.code(address)).len > 0;
        }
        if (exists) {
            try verifyAccount(remote, assets, recipe, address);
        } else {
            const simulated = try p.safeAddress((try intents.simulateRelay(cast, remote, factory_method, &envelope, .abi_result))[0]);
            _ = try p.member(simulated, 0);
            if (address != 0 and simulated != address) return error.SafePredictionMismatch;
            address = simulated;
        }
        try p.unique(a, recipe.owners, address);
        try remote.canonical();
        return .{ .assets = assets, .address = address, .data = data, .exists = exists, .transaction = envelope };
    }

    fn result(plan: Plan, a: c.A, chain: u64, status: []const u8, receipt: c.Value) !c.Value {
        return c.parse(a, try c.encode(a, .{
            .chainId = chain,
            .status = status,
            .address = try p.addressText(a, plan.address),
            .factory = try p.addressText(a, plan.assets.factory.address),
            .singleton = try p.addressText(a, plan.assets.final(chain).address),
            .transaction = if (plan.exists) c.Value.null else plan.transaction,
            .receipt = receipt,
        }));
    }
};

fn predicted(remote: *p.Remote, factory: p.Address, singleton: p.Address, initializer: []const u8, recipe: Recipe, variant: registry.Variant) !p.Address {
    const a = remote.rpc.a;
    const creation = try p.bytes(a, try c.string(try remote.first(factory, creation_code, &.{})));
    const init = try p.bytes(a, initializer);
    return predict(factory, singleton, creation, derivedSalt(recipe, init, remote.rpc.chain), variant);
}

fn verifyAccount(remote: *p.Remote, assets: Assets, recipe: Recipe, address: p.Address) !void {
    const account = try p.Account.read(remote, address);
    const expected = assets.final(remote.rpc.chain);
    if (account.singleton != expected.address or account.singleton_hash != expected.code_hash or account.version != recipe.version or
        !std.mem.eql(p.Address, account.owners, recipe.owners) or account.threshold != recipe.threshold or
        (try account.extension(remote, p.fallback_slot) orelse 0) != assets.handler or
        (try account.extension(remote, p.guard_slot) orelse 0) != 0 or
        (try account.extension(remote, p.module_guard_slot) orelse 0) != 0 or
        (try account.modules(remote)).len != 0) return error.SafeDeploymentConfigurationMismatch;
}

fn receiptAddress(a: c.A, receipt: c.Value, factory: p.Address, singleton: p.Address, expected: ?p.Address) !p.Address {
    // A separately pinned factory can deploy a singleton of another release.
    // Decode the factory event signature and indexed layout from the log.
    var match: ?p.Address = null;
    for ([_]bool{ false, true }) |has_singleton| {
        const topic = p.hash(if (has_singleton) "ProxyCreation(address,address)" else "ProxyCreation(address)");
        for (try p.logsFrom(a, receipt, factory, topic)) |event| {
            const topics = (try p.field(event, "topics")).array.items;
            const data = try p.bytes(a, try p.text(event, "data"));
            if (data.len < 32) return error.InvalidSafeDeploymentReceipt;
            const proxy_word = if (topics.len == 1 and data.len == (if (has_singleton) @as(usize, 64) else 32))
                std.mem.readInt(u256, data[0..32], .big)
            else if (has_singleton and topics.len == 2 and data.len == 32)
                try p.digest(try c.string(topics[1]))
            else
                return error.InvalidSafeDeploymentReceipt;
            const proxy = std.math.cast(p.Address, proxy_word) orelse return error.InvalidSafeDeploymentReceipt;
            if (expected) |address| if (proxy != address) continue;
            if (has_singleton and std.mem.readInt(u256, data[data.len - 32 ..][0..32], .big) != singleton) return error.InvalidSafeDeploymentReceipt;
            if (proxy <= p.sentinel or match != null) return error.InvalidSafeDeploymentReceipt;
            match = proxy;
        }
    }
    return match orelse error.InvalidSafeDeploymentReceipt;
}

const Replay = struct { recipe: Recipe, address: p.Address, data: []const u8, handler_hash: ?u256 };

fn replayRecipe(a: c.A, version: p.Version, method: Method, salt: u256, init: []const c.Value) !Recipe {
    const owners = try p.addressList(a, init[0]);
    try p.unique(a, owners, 0);
    const required = try p.uint(a, init[1]);
    try p.threshold(required, owners.len);
    if (try p.uint(a, init[6]) != 0) return error.UnsupportedSafeReplay;
    return .{
        .version = version,
        .owners = owners,
        .threshold = required,
        .salt = salt,
        .method = method,
        .handler = .{ .address = try p.safeAddress(init[4]) },
        .payment_token = try p.safeAddress(init[5]),
        .payment_receiver = try p.safeAddress(init[7]),
    };
}

fn readReplay(cast: *const Cast, book: registry.Registry, hash: []const u8) !Replay {
    const a = cast.a;
    const tx_hash = try p.digest(hash);
    var remote: p.Remote = undefined;
    try remote.open(cast);
    defer remote.deinit();
    const parameters = [_]c.Value{.{ .string = hash }};
    const tx = try remote.request("eth_getTransactionByHash", &parameters);
    const receipt = try remote.request("eth_getTransactionReceipt", &parameters);
    if (tx == .null or receipt == .null) return error.SafeDeploymentTransactionNotFound;
    const block_number = try rpc.integer(a, try p.field(receipt, "blockNumber"));
    const block_hash = try p.digest(try p.text(receipt, "blockHash"));
    if (try p.uint(a, try p.field(receipt, "status")) != 1 or tx_hash != try p.digest(try p.text(tx, "hash")) or
        tx_hash != try p.digest(try p.text(receipt, "transactionHash")) or block_hash != try p.digest(try p.text(tx, "blockHash")) or
        block_number > remote.rpc.block.number or try p.uint(a, try p.field(tx, "value")) != 0) return error.InvalidSafeDeploymentReceipt;
    try remote.pin(try rpc.quantity(a, block_number));
    if (block_hash != try p.digest(remote.rpc.block.hash)) return error.SafeBlockChanged;

    const factory = try p.address(try p.text(tx, "to"));
    const deployment = try book.identifyFactory(cast.chain, factory, try remote.codeHash(factory)) orelse return error.UnsupportedSafeReplay;
    const data = try p.text(tx, "input");
    const raw_data = try p.bytes(a, data);
    if (raw_data.len < 4) return error.InvalidSafeCalldata;
    const selector = std.mem.readInt(u32, raw_data[0..4], .big);
    var method: ?Method = null;
    for ([_]Method{ .createProxyWithNonce, .createProxyWithCallback, .createProxyWithNonceL2 }) |candidate| {
        if (selector == try candidate.function().selector(a)) method = candidate;
    }
    const selected = method orelse return error.UnsupportedSafeReplay;
    if ((selected == .createProxyWithNonceL2 and !deployment.version.atLeast(.@"1.5.0")) or
        (selected == .createProxyWithCallback and deployment.version.atLeast(.@"1.5.0"))) return error.UnsupportedSafeReplay;
    const values = try selected.function().decodeArgs(a, data);
    if (selected == .createProxyWithCallback and try p.safeAddress(values[3]) != 0) return error.UnsupportedSafeReplay;
    const singleton = try p.safeAddress(values[0]);
    const singleton_hash = try remote.codeHash(singleton);
    const version = try p.Version.parse(try c.string(try remote.first(singleton, p.version_call, &.{})));
    if (!version.atLeast(.@"1.3.0")) return error.UnsupportedSafeReplay;

    const initializer = try c.string(values[1]);
    const init = try setupFunction(version).decodeArgs(a, initializer);
    const setup = try p.safeAddress(init[2]);
    var recipe = try replayRecipe(a, version, selected, try p.uint(a, values[2]), init);
    recipe.replay_factory = deployment;
    for (registry.variants) |variant| {
        const l1 = try book.find(.singleton, version, cast.chain, variant);
        const l2 = try book.find(.singleton_l2, version, cast.chain, variant);
        if (l1 != null and l1.?.address == singleton and l1.?.code_hash == singleton_hash) {
            recipe.singleton = if (setup == 0) .l1 else .@"chain-aware";
        } else if (l2 != null and l2.?.address == singleton and l2.?.code_hash == singleton_hash and setup == 0) {
            recipe.singleton = .l2;
        } else continue;
        recipe.variant = variant;
        var assets = try Assets.select(book, recipe, cast.chain, variant);
        try assets.verify(&remote, version);
        if (!std.ascii.eqlIgnoreCase(initializer, try assets.initializer(a, recipe))) return error.UnsupportedSafeReplay;
        const expected = try predicted(&remote, factory, singleton, initializer, recipe, deployment.variant);
        const address = try receiptAddress(a, receipt, factory, singleton, expected);
        try remote.canonical();
        return .{ .recipe = recipe, .address = address, .data = data, .handler_hash = assets.handler_hash };
    }
    return error.UnsupportedSafeReplay;
}

const Endpoint = struct { chain: u64, url: []const u8 };

pub const Profile = struct {
    config: config.Profile,
    directory: []const u8,
    name: []const u8,

    fn endpoints(profile: Profile, cast: *const Cast, chains: ?[]const u8) ![]const Endpoint {
        var result: std.ArrayList(Endpoint) = .empty;
        var selected = std.mem.splitScalar(u8, chains orelse try cast.a.print("{d}", .{cast.chain}), ',');
        while (selected.next()) |raw| {
            const chain = try config.chainId(c.trim(raw));
            for (result.items) |previous| if (previous.chain == chain) return error.DuplicateSafeChain;
            const url = if (chain == cast.chain and cast.rpc.len != 0) cast.rpc else profile.config.forChain("rpc.", chain) orelse return error.SafeChainRpcRequired;
            try @import("rpc_pool.zig").validateSelection(cast.a, cast.io, profile.directory, profile.name, chain, url);
            try result.append(cast.a, .{ .chain = chain, .url = url });
        }
        return result.items;
    }
};

fn sharedVariant(book: registry.Registry, recipe: Recipe, targets: []const Endpoint) !registry.Variant {
    candidates: for (registry.variants) |variant| {
        if (recipe.variant) |selected| if (selected != variant) continue;
        for (targets) |target| {
            _ = Assets.select(book, recipe, target.chain, variant) catch |err| switch (err) {
                error.SafeDeploymentNotFound => continue :candidates,
                else => return err,
            };
        }
        return variant;
    }
    return error.SafeDeploymentNotFound;
}

fn report(a: c.A, recipe: Recipe, variant: registry.Variant, result: []const c.Value) !c.Value {
    var value = try c.parse(a, try c.encode(a, .{
        .safeVersion = @tagName(recipe.version),
        .deployment = @tagName(recipe.factoryDeployment(variant).variant),
        .safeVariant = @tagName(recipe.singleton),
        .method = @tagName(recipe.method),
        .owners = try p.addresses(a, recipe.owners),
        .threshold = try abi.uint(a, recipe.threshold),
        .saltNonce = if (recipe.version.capabilities().deterministic) try abi.uint(a, recipe.salt) else c.Value.null,
        .deployments = result,
    }));
    if (result.len == 1) try value.object.put(a, "transaction", try p.field(result[0], "transaction"));
    return value;
}

pub fn requireInputs(args: Args) !void {
    const peek = @import("json_inputs.zig").peek;
    const empty: []const u8 = "";
    if (peek(args, "deployment-tx") != null) {
        if ((peek(args, "chains") orelse empty).len == 0) return error.SafeReplayChainsRequired;
        return;
    }
    if ((peek(args, "owners") orelse empty).len == 0) return error.SafeOwnersRequired;
    const version = try p.Version.parse(peek(args, "safe-version") orelse default_version);
    const deterministic = version.capabilities().deterministic;
    if (deterministic and (peek(args, "salt") orelse empty).len == 0) return error.SafeSaltRequired;
    for ([_][2][]const u8{
        .{ "proxy-factory", "proxy-factory-code-hash" },
        .{ "safe-singleton", "safe-singleton-code-hash" },
    }) |pair| {
        const has_address = (peek(args, pair[0]) orelse empty).len != 0;
        const has_hash = (peek(args, pair[1]) orelse empty).len != 0;
        if (has_address != has_hash or (!deterministic and !has_address)) return error.SafeDeploymentPinsRequired;
    }
}

pub fn run(cast: *Cast, args: *Args, profile: Profile, dry: bool, estimate: bool, out: *intents.Report) !c.Value {
    const a = cast.a;
    const source = args.get("deployment-tx");
    const target_list = args.get("chains");
    if (source != null and target_list == null) return error.SafeReplayChainsRequired;
    try intents.requireDirectRelay(cast);
    const targets = try profile.endpoints(cast, target_list);
    if (estimate and targets.len != 1) return error.EstimateNotApplicable;
    if (!dry and cast.block != null) return error.TransactionRequiresLatestBlock;
    const book = try registry.Registry.load(a);
    const replay = if (source) |hash| blk: {
        try args.finish();
        try @import("rpc_pool.zig").validateSelection(a, cast.io, profile.directory, profile.name, cast.chain, cast.rpc);
        break :blk try readReplay(cast, book, hash);
    } else null;
    const recipe = if (replay) |original| original.recipe else try Recipe.parse(a, args);
    if (targets.len > 1 and (!recipe.version.atLeast(.@"1.3.0") or recipe.method.chainSpecific())) return error.UnsupportedSafeMultichainDeployment;
    const variant = try sharedVariant(book, recipe, targets);
    const sender = if (!dry or cast.from != null or cast.account != null or cast.keystore != null or cast.unlocked) try intents.signer(cast, dry) else null;
    const plans = try a.alloc(Plan, targets.len);
    for (targets, plans, 0..) |target, *plan, index| {
        errdefer cast.diagnostic = a.print("Safe deployment preflight failed on chain {d}.", .{target.chain}) catch null;
        var scoped = cast.*;
        scoped.chain = target.chain;
        scoped.rpc = target.url;
        var remote: p.Remote = undefined;
        try remote.open(&scoped);
        defer remote.deinit();
        plan.* = try Plan.preflight(&remote, &scoped, recipe, try Assets.select(book, recipe, target.chain, variant), variant, sender);
        if (replay) |original| {
            if (plan.address != original.address or plan.assets.handler_hash != original.handler_hash or
                !std.ascii.eqlIgnoreCase(plan.data, original.data)) return error.SafeMultichainAddressMismatch;
        }
        if (index > 0 and (plan.address != plans[0].address or plan.assets.handler_hash != plans[0].assets.handler_hash or
            !std.ascii.eqlIgnoreCase(plan.data, plans[0].data))) return error.SafeMultichainAddressMismatch;
    }

    const results = try a.alloc(c.Value, targets.len);
    for (targets, plans, results) |target, plan, *result| result.* = try plan.result(a, target.chain, if (plan.exists) "already-deployed" else "planned", .null);
    if (dry) {
        if (estimate and plans[0].exists) return error.SafeAlreadyDeployed;
        if (estimate and targets[0].chain != cast.chain) return error.EstimateNotApplicable;
        return report(a, recipe, variant, results);
    }
    for (targets, plans, results) |target, initial, *result| {
        var scoped = cast.*;
        scoped.chain = target.chain;
        scoped.rpc = target.url;
        errdefer cast.diagnostic = a.print("Safe deployment failed on chain {d}. {s}", .{ target.chain, scoped.diagnostic orelse "" }) catch scoped.diagnostic;
        var remote: p.Remote = undefined;
        try remote.open(&scoped);
        defer remote.deinit();
        var plan = try Plan.preflight(&remote, &scoped, recipe, initial.assets, variant, sender);
        if (recipe.version.capabilities().deterministic and plan.address != initial.address) return error.SafePredictionMismatch;
        if (plan.exists) {
            result.* = try plan.result(a, target.chain, "already-deployed", .null);
            continue;
        }
        if (scoped.journal) |journal| journal.result = try report(a, recipe, variant, results);
        const receipt = try intents.submit(&scoped, out, plan.transaction);
        const expected = if (recipe.version.capabilities().deterministic) plan.address else null;
        const deployed = try receiptAddress(a, receipt, plan.assets.factory.address, plan.assets.singleton.address, expected);
        try remote.pinReceipt(receipt);
        try verifyAccount(&remote, plan.assets, recipe, deployed);
        try remote.canonical();
        plan.address = deployed;
        result.* = try plan.result(a, target.chain, "deployed", receipt);
        if (scoped.journal) |journal| {
            journal.result = try report(a, recipe, variant, results);
            try journal.flush();
        }
    }
    return report(a, recipe, variant, results);
}

test "Safe EraVM predictions match the 1.3.0 and 1.4.1 factory calls on chain 324" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const book = try registry.Registry.load(a);
    const fixtures = [_]struct { version: p.Version, proxy_code_hash: u256, address: p.Address }{
        .{ .version = .@"1.3.0", .proxy_code_hash = 0x0100004124426fb9ebb25e27d670c068e52f9ba631bd383279a188be47e3f86d, .address = 0xaeb891047f8c046d5b8b1b76f8b999a678ee3708 },
        .{ .version = .@"1.4.1", .proxy_code_hash = 0x0100003b6cfa15bd7d1cae1c9c022074524d7785d34859ad0576d8fab4305d4f, .address = 0x3dfc61b2d7c592d8eb3802f908a9271a93b29cf1 },
    };
    for (fixtures) |fixture| {
        const recipe: Recipe = .{ .version = fixture.version, .owners = &.{0xa7}, .threshold = 1, .salt = 2718281828, .method = .createProxyWithNonce, .handler = .{ .address = 0 } };
        const assets = try Assets.select(book, recipe, 324, .zksync);
        const setup = try p.bytes(a, try assets.initializer(a, recipe));
        var creation: [132]u8 = @splat(0);
        std.mem.writeInt(u256, creation[36..68], fixture.proxy_code_hash, .big);
        try std.testing.expectEqual(fixture.address, try predict(assets.factory.address, assets.singleton.address, &creation, derivedSalt(recipe, setup, 324), .zksync));
    }
}

test "factory deployment evidence matches the proxy across event layouts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const factory = try p.addressText(a, 42);
    const modern = try c.hex(a, p.hash("ProxyCreation(address,address)"));
    const legacy = try c.hex(a, p.hash("ProxyCreation(address)"));
    const singleton = try c.hex(a, 43);
    const proxy = try c.hex(a, 44);
    const other_proxy = try c.hex(a, 45);
    const unindexed = try a.print("{s}{s}", .{ proxy, singleton[2..] });
    const receipt = try c.parse(a, try c.encode(a, .{ .logs = .{
        .{ .address = factory, .topics = .{legacy}, .data = other_proxy },
        .{ .address = factory, .topics = .{ modern, proxy }, .data = singleton },
        .{ .address = factory, .topics = .{ modern, other_proxy }, .data = singleton },
    } }));
    try std.testing.expectEqual(@as(p.Address, 44), try receiptAddress(a, receipt, 42, 43, 44));
    try std.testing.expectError(error.InvalidSafeDeploymentReceipt, receiptAddress(a, receipt, 42, 43, 45));
    try std.testing.expectError(error.InvalidSafeDeploymentReceipt, receiptAddress(a, receipt, 42, 46, 44));
    const single = try c.parse(a, try c.encode(a, .{ .logs = .{.{ .address = factory, .topics = .{modern}, .data = unindexed }} }));
    try std.testing.expectEqual(@as(p.Address, 44), try receiptAddress(a, single, 42, 43, null));
    const old = try c.parse(a, try c.encode(a, .{ .logs = .{.{ .address = factory, .topics = .{legacy}, .data = proxy }} }));
    try std.testing.expectEqual(@as(p.Address, 44), try receiptAddress(a, old, 42, 43, null));
}

test "replay preserves unused payment addresses in zero-payment initializer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setup = setupFunction(.@"1.3.0");
    const addresses = try p.addresses(a, &.{ 13, 17 });
    const expected = [_]c.Value{
        try abi.array(a, addresses), try abi.uint(a, 2), try p.addr(a, 0),   .{ .string = "0x" },
        try p.addr(a, 0),            try p.addr(a, 27),  try abi.uint(a, 0), try p.addr(a, 29),
    };
    const original = try setup.data(a, &expected);
    const init = try setup.decodeArgs(a, original);
    const recipe = try replayRecipe(a, .@"1.3.0", .createProxyWithNonce, 42, init);
    const assets: Assets = .{ .factory = .{ .address = 40, .code_hash = 1 }, .singleton = .{ .address = 41, .code_hash = 2 }, .handler = 0 };
    try std.testing.expectEqualStrings(original, try assets.initializer(a, recipe));
    var funded = expected;
    funded[6] = try abi.uint(a, 1);
    try std.testing.expectError(error.UnsupportedSafeReplay, replayRecipe(a, .@"1.3.0", .createProxyWithNonce, 42, &funded));
}

test "replay selects the identified factory independently of the singleton release and variant" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const book = try registry.Registry.load(arena.allocator());
    const factory = try book.require(.factory, .@"1.4.1", 1, .canonical);
    const deployment = (try book.identifyFactory(1, factory.address, factory.code_hash)).?;
    try std.testing.expectEqual(registry.FactoryDeployment{ .version = .@"1.4.1", .variant = .canonical }, deployment);
    try std.testing.expect((try book.identifyFactory(1, factory.address, factory.code_hash +% 1)) == null);
    const recipe: Recipe = .{
        .version = .@"1.3.0",
        .variant = .eip155,
        .replay_factory = deployment,
        .owners = &.{13},
        .threshold = 1,
        .salt = 42,
        .method = .createProxyWithNonce,
        .handler = .{ .address = 0 },
    };
    const destination = try Assets.select(book, recipe, 42161, .eip155);
    try std.testing.expectEqual(factory, destination.factory);
    try std.testing.expectEqual(try book.require(.singleton, .@"1.3.0", 42161, .eip155), destination.singleton);
}
