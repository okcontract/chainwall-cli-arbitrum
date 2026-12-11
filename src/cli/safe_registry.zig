const std = @import("std");
const c = @import("common.zig");
const p = @import("safe_protocol.zig");

pub const Variant = enum { canonical, eip155, zksync };
pub const variants = std.enums.values(Variant);

pub const Role = enum {
    factory,
    singleton,
    singleton_l2,
    fallback_handler,
    multi_send,
    multi_send_call_only,
    sign_message,
    migration,
    l2_setup,
    l2_migration,

    fn matches(role: Role, name: []const u8) bool {
        const names: []const []const u8 = switch (role) {
            .factory => &.{ "ProxyFactory", "GnosisSafeProxyFactory", "SafeProxyFactory" },
            .singleton => &.{ "GnosisSafe", "Safe" },
            .singleton_l2 => &.{ "GnosisSafeL2", "SafeL2" },
            .fallback_handler => &.{ "DefaultCallbackHandler", "CompatibilityFallbackHandler" },
            .multi_send => &.{"MultiSend"},
            .multi_send_call_only => &.{"MultiSendCallOnly"},
            .sign_message => &.{"SignMessageLib"},
            .migration => &.{"SafeMigration"},
            .l2_setup => &.{"SafeToL2Setup"},
            .l2_migration => &.{"SafeToL2Migration"},
        };
        for (names) |candidate| if (c.eq(u8, candidate, name)) return true;
        return false;
    }
};

pub const Contract = struct {
    address: p.Address,
    code_hash: u256,

    pub fn verify(contract: Contract, remote: *p.Remote) !void {
        if (try remote.codeHash(contract.address) != contract.code_hash) return error.SafeCodeHashMismatch;
    }
};

pub const Singleton = struct { variant: Variant, l2: bool };
pub const FactoryDeployment = struct { version: p.Version, variant: Variant };
pub const MultiSend = struct { version: p.Version, call_only: bool };

pub const Registry = struct {
    a: c.A,
    root: c.Value,
    contracts: []const c.Value,
    networks: []const c.Value,

    pub fn load(a: c.A) !Registry {
        const root = try c.parse(a, @embedFile("artifacts/safe-deployments.json"));
        return .{ .a = a, .root = root, .contracts = (try p.field(root, "contracts")).array.items, .networks = (try p.field(root, "networks")).array.items };
    }

    fn lookup(registry: Registry, role: Role, version: p.Version) !?c.Value {
        for (registry.contracts) |entry| {
            if (c.eq(u8, @tagName(version), try p.text(entry, "version")) and role.matches(try p.text(entry, "contractName"))) return entry;
        }
        return null;
    }

    fn onChain(registry: Registry, record: c.Value, chain: u64) ![]const c.Value {
        const network_set: usize = @intCast(try p.uint(registry.a, try p.field(record, "networkSet")));
        const chain_key = try registry.a.print("{d}", .{chain});
        const entry = c.field(registry.networks[network_set], chain_key) orelse return &.{};
        return entry.array.items;
    }

    fn contractAt(record: c.Value, variant: Variant) !?Contract {
        const entry = c.field(try p.field(record, "deployments"), @tagName(variant)) orelse return null;
        return .{ .address = try p.address(try p.text(entry, "address")), .code_hash = try p.digest(try p.text(entry, "codeHash")) };
    }

    pub fn find(registry: Registry, role: Role, version: p.Version, chain: u64, variant: Variant) !?Contract {
        const record = try registry.lookup(role, version) orelse return null;
        for (try registry.onChain(record, chain)) |entry| {
            if (c.eq(u8, try c.string(entry), @tagName(variant))) return contractAt(record, variant);
        }
        return null;
    }

    pub fn require(registry: Registry, role: Role, version: p.Version, chain: u64, variant: Variant) !Contract {
        return try registry.find(role, version, chain, variant) orelse error.SafeDeploymentNotFound;
    }

    pub fn known(registry: Registry, role: Role, version: p.Version, variant: Variant) !?Contract {
        return contractAt(try registry.lookup(role, version) orelse return null, variant);
    }

    pub fn identifyFactory(registry: Registry, chain: u64, address: p.Address, runtime_hash: u256) !?FactoryDeployment {
        for (registry.contracts) |record| {
            if (!Role.factory.matches(try p.text(record, "contractName"))) continue;
            for (try registry.onChain(record, chain)) |entry| {
                const variant = std.meta.stringToEnum(Variant, try c.string(entry)) orelse return error.InvalidSafeDeploymentVariant;
                const contract = try contractAt(record, variant) orelse return error.SafeDeploymentNotFound;
                if (contract.address == address and contract.code_hash == runtime_hash) return .{
                    .version = try p.Version.parse(try p.text(record, "version")),
                    .variant = variant,
                };
            }
        }
        return null;
    }

    pub fn identifyMultiSend(registry: Registry, chain: u64, address: p.Address, runtime_hash: u256) !?MultiSend {
        for ([_]Role{ .multi_send, .multi_send_call_only }) |role| {
            for (std.enums.values(p.Version)) |version| for (variants) |variant| {
                const contract = try registry.find(role, version, chain, variant) orelse continue;
                if (contract.address == address and contract.code_hash == runtime_hash)
                    return .{ .version = version, .call_only = role == .multi_send_call_only };
            };
        }
        return null;
    }

    /// Identify stock singleton bytecode even if it was deployed at a custom address.
    pub fn identifySingleton(registry: Registry, account: p.Account) !?Singleton {
        for (variants) |variant| {
            for ([_]Role{ .singleton, .singleton_l2 }) |role| {
                const contract = try registry.known(role, account.version, variant) orelse continue;
                if (contract.code_hash == account.singleton_hash) return .{ .variant = variant, .l2 = role == .singleton_l2 };
            }
        }
        return null;
    }

    pub fn list(registry: Registry, chain: u64, version: ?p.Version) !c.Value {
        const a = registry.a;
        var entries = std.json.Array.init(a);
        for (registry.contracts) |record| {
            const label = try p.text(record, "version");
            if (version) |selected| if (!c.eq(u8, @tagName(selected), label)) continue;
            for (try registry.onChain(record, chain)) |variant| {
                const kind = try c.string(variant);
                const contract = try p.field(try p.field(record, "deployments"), kind);
                try entries.append(try c.parse(a, try c.encode(a, .{
                    .contract = try p.text(record, "contractName"),
                    .version = label,
                    .deployment = kind,
                    .address = try p.text(contract, "address"),
                    .codeHash = try p.text(contract, "codeHash"),
                })));
            }
        }
        return c.parse(a, try c.encode(a, .{ .chainId = chain, .registryVersion = try p.text(registry.root, "release"), .deployments = c.Value{ .array = entries } }));
    }
};

test "Safe registry distinguishes chain membership, factories, and variants" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const book = try Registry.load(arena.allocator());
    const arb_canonical = try book.require(.factory, .@"1.3.0", 42161, .canonical);
    const arb_eip155 = try book.require(.factory, .@"1.3.0", 42161, .eip155);
    try std.testing.expect(arb_canonical.address != arb_eip155.address);
    try std.testing.expectEqual(arb_canonical.code_hash, arb_eip155.code_hash);
    try std.testing.expect((try book.find(.factory, .@"1.3.0", 42161, .zksync)) == null);
    try std.testing.expect((try book.find(.factory, .@"1.4.1", 324, .zksync)) != null);
    try std.testing.expect((try book.find(.factory, .@"1.5.0", 324, .zksync)) == null);
    try std.testing.expect((try book.find(.factory, .@"1.2.0", 1, .canonical)) == null);
    try std.testing.expect((try book.find(.singleton, .@"1.2.0", 1, .canonical)) != null);
    try std.testing.expect((try book.find(.factory, .@"1.0.0", 42161, .canonical)) == null);
    try std.testing.expectEqual(try p.address("0x14F2982D601c9458F93bd70B218933A6f8165e7b"), (try book.require(.factory, .@"1.5.0", 42161, .canonical)).address);
}
