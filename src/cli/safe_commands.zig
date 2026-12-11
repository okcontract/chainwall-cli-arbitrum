const std = @import("std");

const Row = [2][]const u8;
const Required = struct { key: []const u8, argument: []const u8, missing: anyerror };

pub const Verb = struct {
    path: []const u8,
    description: []const u8,
    operands: []const []const u8 = &.{},
    options: []const Row,
    required: ?Required = null,
    estimate: bool = false,
    notes: []const u8 = "",
    usage_lines: []const []const u8 = &.{},

    pub fn usage(verb: Verb, a: std.mem.Allocator) ![]const []const u8 {
        if (verb.usage_lines.len != 0) return verb.usage_lines;
        const operands = try std.mem.join(a, " ", verb.operands);
        const required = if (verb.required) |flag| try a.print(" --{s} {s}", .{ flag.key, flag.argument }) else "";
        const line = try a.print("chainwall {s}{s}{s}{s} [options]", .{
            verb.path,
            if (operands.len == 0) "" else " ",
            operands,
            required,
        });
        return a.dupe([]const u8, &.{line});
    }
};

pub const Match = struct {
    verb: *const Verb,
    operands: []const []const u8,
};

pub fn find(positional: []const []const u8) ?Match {
    if (positional.len < 2 or !std.mem.eql(u8, positional[0], "safes")) return null;
    for (&verbs) |*verb| {
        var path = std.mem.splitScalar(u8, verb.path, ' ');
        var i: usize = 0;
        while (path.next()) |word| : (i += 1) {
            if (i == positional.len or !std.mem.eql(u8, word, positional[i])) break;
        } else return .{ .verb = verb, .operands = positional[i..] };
    }
    return null;
}

const output_options = [_]Row{
    .{ "--out FILE", "Save a new result or intent file" },
    .{ "--json", "Machine-readable output" },
    .{ "--color auto|always|never", "Color help and output" },
    .{ "--help, -h", "Show help for this command" },
    .{ "--profile NAME", "Select a saved profile" },
    .{ "--config-dir PATH", "Override the profile and cache location" },
};
const chain_options = [_]Row{.{ "--chain NAME|ID", "Select the chain" }} ++ output_options;
const read_options = [_]Row{
    .{ "--block NUMBER|TAG", "Pin Safe reads to a block" },
    .{ "--rpc-url URL", "Override the selected chain's RPC endpoint" },
    .{ "--instance ADDRESS", "Select the Registry for label resolution" },
} ++ chain_options;
const intent_options = [_]Row{
    .{ "--safe-nonce N", "Safe account nonce (defaults to the current nonce)" },
    .{ "--safe-tx-gas GAS", "Signed Safe execution gas, in gas units" },
    .{ "--safe-base-gas GAS", "Signed refund overhead, in gas units" },
    .{ "--safe-gas-price AMOUNT", "Signed refund price per gas, in wei for native refunds or the token's smallest unit" },
    .{ "--safe-gas-token ADDRESS", "Signed refund token (zero address for native currency)" },
    .{ "--safe-refund-receiver ADDRESS", "Signed refund recipient" },
} ++ read_options;
const helper_options = [_]Row{
    .{ "--helper ADDRESS", "Pin an explicitly deployed helper contract" },
    .{ "--helper-code-hash HASH", "Expected runtime code hash for --helper" },
};
const call_options = [_]Row{
    .{ "--data HEX", "Calldata as hex" },
    .{ "--data-file FILE", "Read calldata from a hex file" },
    .{ "--value AMOUNT", "Native value for the Safe call" },
    .{ "--operation call|delegatecall|create", "Safe operation. CREATE requires 0.1.0 or 1.0.0." },
};
const sender_options = [_]Row{
    .{ "--from ADDRESS|ACCOUNT", "Select the caller for a preview or estimate" },
    .{ "--account NAME", "Select a Foundry keystore account" },
    .{ "--keystore PATH", "Select a keystore by path" },
    .{ "--password-file FILE", "Unlock the wallet noninteractively" },
};
const auth_options = [_]Row{
    .{ "--auth-profile FILE", "Use an AuthAccount owner on Safe 1.5.0" },
    .{ "--approval-url URL", "Select a standalone passkey approval page" },
    .{ "--app-url URL", "Select a passkey approval app" },
    .{ "--no-browser", "Print the approval URL" },
    .{ "--approval-timeout SECONDS", "Set the passkey approval timeout" },
};
const dry_run_option: Row = .{ "--dry-run", "Preview without signing or broadcasting" };
const gas_limit_option: Row = .{ "--gas-limit GAS", "Set the outer transaction gas limit" };
const fee_options = [_]Row{
    gas_limit_option,
    .{ "--gas-price AMOUNT", "Set the legacy outer fee per gas in wei or gwei" },
    .{ "--legacy", "Select legacy transaction fees" },
    .{ "--max-fee AMOUNT", "Set the maximum outer fee per gas in wei or gwei" },
    .{ "--priority-fee AMOUNT", "Set the outer priority fee per gas in wei or gwei" },
    .{ "--estimate", "Estimate outer gas and fees without a wallet key using --from ADDRESS" },
    .{ "--nonce N", "Set the outer sender's transaction nonce" },
};
const submission_options = [_]Row{
    dry_run_option,
    .{ "--unlocked", "Use an RPC-managed signer with --from" },
    .{ "--wait-timeout SECONDS", "Set the receipt wait timeout" },
    .{ "--tx-confirmations N", "Set the required confirmations" },
} ++ sender_options ++ fee_options ++ read_options;
const signing_options = [_]Row{
    dry_run_option,
    .{ "--unlocked", "Use an RPC-managed signer with --from" },
} ++ sender_options ++ auth_options ++ read_options;
const file_options = [_]Row{
    .{ "--schema", "Print the JSON input schema" },
    .{ "--interactive", "Edit and validate the JSON input before the command runs" },
    .{ "--editor COMMAND", "Override the preferred editor" },
};
const select_input_option: Row = .{ "--edit-input OPTION", "Select the JSON input to inspect or edit" };
const signatures_option: Row = .{ "--signatures-file FILE", "JSON array of Safe owner signatures" };
const abi_option: Row = .{ "--abi ADDRESS=FILE", "Decode calls to this address with a local ABI (repeatable)" };
const reviewed_hash_option: Row = .{ "--expect-hash HASH", "Require the Safe transaction hash you independently reviewed" };
const required_signatures: Required = .{ .key = "signatures-file", .argument = "SIGNATURES.json", .missing = error.SafeSignaturesFileRequired };
const threshold_option: Row = .{ "--threshold N", "Set the required owner signatures after this change" };
const guard_option: Row = .{ "--guard-type transaction|module", "Transaction guards require 1.3+. Module guards require 1.5+." };
const return_data_option: Row = .{ "--return-data", "Use the module return-data entry point (1.1.0+)" };

pub const verbs = [_]Verb{
    .{ .path = "safes versions", .description = "Show the supported Safe release matrix", .options = &output_options },
    .{ .path = "safes deployments", .description = "List official Safe contracts on the selected chain", .options = &([_]Row{.{ "--safe-version VERSION", "Filter official deployments by release" }} ++ chain_options) },
    .{
        .path = "safes deploy",
        .description = "Deploy or replay regular Safes on one or more chains",
        .usage_lines = &.{
            "chainwall safes deploy --owners OWNER,... --salt NONCE [options]",
            "chainwall safes deploy --deployment-tx HASH --chains CHAIN,... [options]",
            "chainwall safes deploy --safe-version 0.1.0 --owners OWNER,... --proxy-factory ADDRESS --proxy-factory-code-hash HASH --safe-singleton ADDRESS --safe-singleton-code-hash HASH [options]",
        },
        .options = &([_]Row{
            .{ "--owners OWNER,...", "Initial owners in on-chain order" },
            .{ "--threshold N", "Initial signature threshold (default 1)" },
            .{ "--salt NONCE", "Unsigned deployment salt nonce for deterministic factories" },
            .{ "--safe-version VERSION", "Select a Safe release (default 1.5.0)" },
            .{ "--safe-variant l1|l2|chain-aware", "Select a singleton or official SafeToL2Setup" },
            .{ "--safe-deployment canonical|eip155|zksync", "Select the factory deployment variant" },
            .{ "--fallback-handler none|default|ADDRESS", "Select the initializer's fallback handler" },
            .{ "--chain-specific", "Use a chain-bound salt (1.4+)" },
            .{ "--deployment-events", "Emit additional factory events (1.5+)" },
            .{ "--proxy-factory ADDRESS", "Pin a custom factory" },
            .{ "--proxy-factory-code-hash HASH", "Expected runtime code hash for --proxy-factory" },
            .{ "--safe-singleton ADDRESS", "Pin a custom singleton" },
            .{ "--safe-singleton-code-hash HASH", "Expected runtime code hash for --safe-singleton" },
            .{ "--deployment-tx HASH", "Replay the initializer and salt from a source deployment" },
            .{ "--chains CHAIN,...", "Select destination chains using the profile's per-chain RPC endpoints" },
        } ++ submission_options),
        .estimate = true,
        .notes = "Matching deployments require Safe 1.3.0+ and an identical predicted address on every target. --estimate requires a single target chain.",
    },
    .{ .path = "safes show", .description = "Read Safe state without a Chainwall Registry", .operands = &.{"SAFE"}, .options = &read_options },
    .{
        .path = "safes deposit",
        .description = "Send native currency to a regular Safe",
        .operands = &.{"SAFE"},
        .options = &([_]Row{.{ "--value AMOUNT", "Positive native amount in wei or with a unit such as 0.1ether" }} ++ submission_options),
        .required = .{ .key = "value", .argument = "AMOUNT", .missing = error.FundingValueRequired },
        .estimate = true,
    },
    .{ .path = "safes owners list", .description = "List Safe owners in on-chain order", .operands = &.{"SAFE"}, .options = &read_options },
    .{ .path = "safes owners add", .description = "Prepare adding a Safe owner", .operands = &.{ "SAFE", "OWNER" }, .options = &([_]Row{threshold_option} ++ intent_options) },
    .{ .path = "safes owners remove", .description = "Prepare removing a Safe owner", .operands = &.{ "SAFE", "OWNER" }, .options = &([_]Row{threshold_option} ++ intent_options) },
    .{ .path = "safes owners swap", .description = "Prepare replacing a Safe owner", .operands = &.{ "SAFE", "OLD_OWNER", "NEW_OWNER" }, .options = &intent_options },
    .{ .path = "safes threshold get", .description = "Read the Safe signature threshold", .operands = &.{"SAFE"}, .options = &read_options },
    .{ .path = "safes threshold set", .description = "Prepare changing the Safe signature threshold", .operands = &.{ "SAFE", "N" }, .options = &intent_options },
    .{ .path = "safes guards list", .description = "Read Safe transaction and module guards", .operands = &.{"SAFE"}, .options = &read_options },
    .{ .path = "safes guards set", .description = "Prepare installing or replacing a Safe guard", .operands = &.{ "SAFE", "GUARD" }, .options = &([_]Row{guard_option} ++ intent_options) },
    .{ .path = "safes guards clear", .description = "Prepare removing a Safe guard", .operands = &.{"SAFE"}, .options = &([_]Row{guard_option} ++ intent_options) },
    .{ .path = "safes modules list", .description = "List enabled Safe modules", .operands = &.{"SAFE"}, .options = &read_options },
    .{ .path = "safes modules enabled", .description = "Check whether a Safe module is enabled", .operands = &.{ "SAFE", "MODULE" }, .options = &read_options },
    .{ .path = "safes modules enable", .description = "Prepare enabling a Safe module", .operands = &.{ "SAFE", "MODULE" }, .options = &intent_options },
    .{ .path = "safes modules disable", .description = "Prepare disabling a Safe module", .operands = &.{ "SAFE", "MODULE" }, .options = &intent_options },
    .{ .path = "safes modules replace", .description = "Prepare atomically replacing a Safe module", .operands = &.{ "SAFE", "OLD_MODULE", "NEW_MODULE" }, .options = &(helper_options ++ intent_options) },
    .{
        .path = "safes modules simulate",
        .description = "Simulate a call from an enabled Safe module",
        .operands = &.{ "SAFE", "TO" },
        .options = &([_]Row{ return_data_option, gas_limit_option } ++ call_options ++ sender_options ++ read_options),
        .notes = "Use --from MODULE to simulate from an enabled module without charging it gas.",
    },
    .{
        .path = "safes modules execute",
        .description = "Submit a call as an enabled Safe module",
        .operands = &.{ "SAFE", "TO" },
        .options = &([_]Row{return_data_option} ++ call_options ++ submission_options),
        .estimate = true,
        .notes = "The sender must be an enabled module.",
    },
    .{ .path = "safes fallback get", .description = "Read the Safe fallback handler", .operands = &.{"SAFE"}, .options = &read_options },
    .{ .path = "safes fallback set", .description = "Prepare setting the Safe fallback handler", .operands = &.{ "SAFE", "HANDLER|default" }, .options = &(helper_options ++ intent_options) },
    .{ .path = "safes fallback clear", .description = "Prepare removing the Safe fallback handler", .operands = &.{"SAFE"}, .options = &intent_options },
    .{ .path = "safes tx prepare", .description = "Prepare a Safe transaction intent", .operands = &.{ "SAFE", "TO" }, .options = &(call_options ++ intent_options) },
    .{ .path = "safes tx batch", .description = "Prepare an atomic batch of Safe calls", .operands = &.{ "SAFE", "CALLS.json" }, .options = &(file_options ++ helper_options ++ intent_options) },
    .{ .path = "safes tx cancel", .description = "Prepare a no-op at a Safe nonce", .operands = &.{"SAFE"}, .options = &intent_options },
    .{ .path = "safes tx review", .description = "Read what a Safe intent asks its owners to sign and verify its hash against the Safe", .operands = &.{"INTENT.json"}, .options = &([_]Row{abi_option} ++ file_options ++ read_options) },
    .{ .path = "safes tx sign", .description = "Sign a Safe intent as an owner", .operands = &.{"INTENT.json"}, .options = &([_]Row{ abi_option, reviewed_hash_option } ++ file_options ++ signing_options) },
    .{ .path = "safes tx approve", .description = "Approve a Safe transaction hash on chain", .operands = &.{"INTENT.json"}, .options = &([_]Row{ abi_option, reviewed_hash_option } ++ file_options ++ submission_options), .estimate = true },
    .{
        .path = "safes tx simulate",
        .description = "Simulate a signed Safe transaction",
        .operands = &.{"INTENT.json"},
        .options = &([_]Row{ signatures_option, select_input_option } ++ file_options ++ sender_options ++ fee_options ++ read_options),
        .required = required_signatures,
        .estimate = true,
    },
    .{
        .path = "safes tx execute",
        .description = "Submit a signed Safe transaction",
        .operands = &.{"INTENT.json"},
        .options = &([_]Row{ signatures_option, select_input_option } ++ file_options ++ submission_options),
        .required = required_signatures,
        .estimate = true,
    },
    .{ .path = "safes messages hash", .description = "Produce a Safe message digest and typed data", .operands = &.{ "SAFE", "HEX" }, .options = &read_options },
    .{ .path = "safes messages sign", .description = "Sign Safe message typed data as an owner", .operands = &.{ "SAFE", "HEX" }, .options = &signing_options },
    .{ .path = "safes messages prepare", .description = "Prepare signing a Safe message on chain", .operands = &.{ "SAFE", "HEX" }, .options = &(helper_options ++ intent_options) },
    .{
        .path = "safes messages verify",
        .description = "Verify a Safe message signature or approval",
        .operands = &.{ "SAFE", "HEX" },
        .options = &([_]Row{
            .{ "--message-hash", "Verify a bytes32 input via the EIP-1271 fallback interface" },
            .{ "--signature HEX", "Verify a packed Safe signature" },
            signatures_option,
        } ++ file_options ++ read_options),
        .notes = "Supply a packed signature or an owner signature file. Omit both to check on-chain message approval.",
    },
    .{
        .path = "safes migrate",
        .description = "Prepare migrating to another Safe singleton",
        .operands = &.{ "SAFE", "VERSION" },
        .options = &([_]Row{
            .{ "--safe-variant l1|l2", "Select the target singleton variant" },
            .{ "--safe-deployment canonical|eip155|zksync", "Select the target singleton deployment" },
            .{ "--with-fallback-handler", "Install the target release's handler via its migration library" },
        } ++ intent_options),
    },
};
