# Regular Safe operations in Chainwall

## Goal

Deploy and administer a Safe without a Chainwall Registry or Chainwall SafeFactory. Preserve the existing `safes create`, `safes inspect`, and `safes import` workflows for managed Safes. Regular Safe mutations use the account's owner threshold and guards. A caller can prepare, collect signatures for, simulate, and relay any Safe call or delegatecall, including calls to extension-specific contracts.

Implement the feature in Zig 0.17.1. Use the existing native JSON-RPC and ABI codec, and the CLI's existing wallet and submission adapters for signing, broadcasting, and receipt recovery. Bundle the deployment registry with the CLI.

## Release matrix

The table lists the supported contract releases. Packaging revisions such as `1.4.1-3` report `1.4.1` on chain. [Safe contract tags](https://github.com/safe-fndn/safe-smart-account/tags)

| Safe version | Setup | Transaction domain | Module enumeration | Extensions | Registry deployment |
| --- | --- | --- | --- | --- | --- |
| 0.1.0 | Four arguments, `createProxy` | Address only, `dataGas` | `getModules()` | Owners, threshold, modules and messages | Explicit factory and singleton, single chain |
| 1.0.0 | Seven arguments, CREATE2 | Address only | `getModules()` | Same core operations | Canonical |
| 1.1.0 | Eight arguments, CREATE2 | Address only | `getModules()` | Fallback handler and module return data | Explicit factory and singleton |
| 1.1.1 | Eight arguments, CREATE2 | Address only | Page points to the first unreturned module | Same extensions as 1.1.0 | Canonical |
| 1.2.0 | Eight arguments, CREATE2 | Address only | Page points to the first unreturned module | Same extensions as 1.1.1 | Canonical singleton, compatible 1.1.1 factory |
| 1.3.0 | Eight arguments, CREATE2 | Chain ID and address | Page points to the first unreturned module | Transaction guard, SafeL2, on-chain message library | Canonical, EIP-155, EraVM |
| 1.4.0 | Eight arguments, CREATE2 | Chain ID and address | Page points to the last returned module | ERC-165 transaction guard, chain-specific CREATE2 | Explicit factory and singleton, Safe or SafeL2 |
| 1.4.1 | Eight arguments, CREATE2 | Chain ID and address | Page points to the last returned module | Same core capabilities as 1.4.0, official migration and chain-aware setup contracts | Canonical, EraVM |
| 1.5.0 | Eight arguments, CREATE2 | Chain ID and address | Page points to the last returned module | Module guard, EIP-1271 `bytes32` contract-owner validation, deployment event variants | Canonical EVM |

Sources for the pre-1.3 layouts and latest ABI include the tagged singleton and manager sources. Releases 0.1.0 and 1.0.0 emit `ExecutionFailed(bytes32)` only. 1.1.0 through 1.3.0 emit a success hash in event data. 1.4.0 onward index the hash. Pre-1.5.0 contract owner signature bytes follow the contract's legacy validator interface. [0.1.0](https://github.com/safe-fndn/safe-smart-account/tree/v0.1.0/contracts) · [1.0.0](https://github.com/safe-fndn/safe-smart-account/tree/v1.0.0/contracts) · [1.1.1](https://github.com/safe-fndn/safe-smart-account/tree/v1.1.1/contracts) · [1.3.0](https://github.com/safe-fndn/safe-smart-account/tree/v1.3.0/contracts) · [1.4.0](https://github.com/safe-fndn/safe-smart-account/tree/v1.4.0/contracts) · [1.5.0](https://github.com/safe-fndn/safe-smart-account/tree/v1.5.0/contracts)

Use the pinned [Safe deployments v1.37.67](https://github.com/safe-global/safe-deployments/releases/tag/v1.37.67) data for chain IDs, addresses, deployment variants, and runtime code hashes. Keep chain membership for each relevant contract. The existence of a singleton record alone does not imply a factory exists on that chain. Validate known code hashes at the selected block and let an explicit address and runtime hash pair supply deployments outside the registry.

## Command contract

| Command | Result |
| --- | --- |
| `safes versions` | Offline compatibility matrix. |
| `safes deployments [--safe-version VERSION]` | Offline registry entries for the selected chain, including variants and verified-at-runtime code hashes. |
| `safes deploy --owners OWNER,... --threshold N --salt NONCE` | Deploy by version, singleton variant and deployment type, or preview with `--dry-run`. `--chains CHAIN,...` requires the same address on all targets. `0.1.0` uses legacy CREATE with explicit contract pins and no salt. |
| `safes deploy --deployment-tx HASH --chains CHAIN,...` | Replay a successful direct factory deployment from the selected chain using its original initializer and salt, for supported setup recipes. |
| `safes show SAFE` | Inspect singleton, version, ordered owners and modules, threshold, nonce, fallback handler and guards at one block. Unsupported extensions appear as JSON null. |
| `safes deposit SAFE --value AMOUNT` | Send native currency to a regular Safe from the selected wallet. |
| `safes owners list\|add\|remove\|swap SAFE …`, `safes threshold get\|set SAFE …` | Inspect or prepare the corresponding owner-approved self-call. Compute linked-list predecessors from the inspected order. |
| `safes guards list\|set\|clear SAFE …` | Inspect or prepare changes to the transaction guard or, in 1.5.0, the module guard. |
| `safes modules list\|enabled\|enable\|disable\|replace SAFE …` | Inspect or prepare module membership changes. Replacement batches disable and enable in one Safe transaction via an official MultiSend contract. |
| `safes modules simulate\|execute SAFE TO …` | Form the Safe module entry-point call, simulate from an enabled module, or relay when the selected sender is the enabled module. Contract modules with their own entry points can use the returned calldata or their own ABI. |
| `safes fallback get\|set\|clear SAFE …` | Inspect or prepare changes to the fallback handler. |
| `safes tx prepare SAFE TO`, `safes tx batch SAFE FILE`, `safes tx cancel SAFE` | Prepare a call, delegatecall, legacy CREATE, an atomic batch, or a no-op at the selected Safe nonce. |
| `safes tx review INTENT.json` | Verify the intent against a pinned block and show the signed calls and refund. Accept a repeatable address-scoped local ABI. |
| `safes tx sign\|approve INTENT.json` | Save an owner signature or approve the hash on chain. |
| `safes tx simulate\|execute INTENT.json --signatures-file FILE` | Check the signed transaction from the selected relayer or submit it. Simulation accepts the relayer's public address via `--from`. |
| `safes messages hash\|sign\|prepare\|verify SAFE HEX` | Produce the Safe message hash and typed data, sign with an owner, prepare on-chain signing, or verify the Safe's signature/approval via its supported validation interface. |
| `safes migrate SAFE VERSION` | Prepare a supported migration using the legacy singleton setter or a pinned official migration library. Preserve the recognized Safe or SafeL2 variant and the handler by default. |

Administration and arbitrary calls share the same intent format. Use `--out FILE` to save an intent or signature for file exchange. The owners sign one intent and return their signature objects. The relayer combines them into a JSON array for simulation and execution. This works independently of the Safe Transaction Service. [Signing and simulation walkthrough](../MANUAL.md#share-and-simulate-a-safe-transaction)

`--safe-nonce` selects the signed Safe nonce. The global `--nonce` selects the relayer's transaction nonce. Address arguments accept addresses, Foundry account names, and labels resolved through the selected Chainwall profile.

Help and shell completion share each verb's options. Group help lists the verbs. Check required inputs before resolving references or opening RPC. For a keyless gas estimate, use `--from ADDRESS`.

The signed `--safe-tx-gas` and `--safe-base-gas` fields are measured in gas units. The signed `--safe-gas-price` is the refund paid per unit of gas, in wei for native refunds or the token's smallest unit for token refunds. [Safe 1.3.0 transaction parameters](https://github.com/safe-global/safe-smart-account/blob/v1.3.0/contracts/GnosisSafe.sol#L95-L99)

## State, signatures, and execution

- Check chain identity and pin reads to a single block. Read the live singleton from storage slot zero and check the delegated `VERSION()` and the proxy's singleton accessor where present. Report the code hashes. Reject inconsistent owner counts, cycles, invalid sentinels, and unsupported capabilities. Keep the exact linked-list ordering when preparing remove and swap operations.
- A prepared JSON intent binds the chain ID, account, version, singleton, Safe nonce, function target, value, calldata, operation, and signed gas/refund fields. Compute EIP-712 hashes in Zig and compare to the contract's `getTransactionHash`. Derive signable data from the input fields on load. Confirm the signer is a current owner before signing. Early releases omit the chain ID from the signed domain, even though the CLI file binds a chain ID.
- Derive signer reviews from the signed fields and the checked account. Show the current threshold, nonce, block, and full Safe transaction hash. Decode canonical Safe management calls and common token selectors. Show the shared ERC-20/ERC-721 meanings of approval and transfer-from selectors. Expand a top-level MultiSend delegatecall only after matching its chain, address, and runtime hash to the bundled registry and parsing the complete payload. Keep unknown calls and their original bytes visible. A signer or on-chain approver may require a previously reviewed hash with `--expect-hash`. [ERC-20](https://eips.ethereum.org/EIPS/eip-20) · [ERC-721](https://eips.ethereum.org/EIPS/eip-721) · [Safe MultiSend](https://github.com/safe-global/safe-smart-account/blob/v1.4.1/contracts/libraries/MultiSend.sol)
- MultiSend 1.5.0 resolves a zero destination to the Safe during a delegatecall. Earlier helpers use the literal zero address. Show the signed and effective destinations when they differ, and identify any packed value the helper ignores on a delegatecall. [MultiSend 1.5.0](https://github.com/safe-global/safe-smart-account/blob/v1.5.0/contracts/libraries/MultiSend.sol) · [MultiSendCallOnly 1.5.0](https://github.com/safe-global/safe-smart-account/blob/v1.5.0/contracts/libraries/MultiSendCallOnly.sol)
- Store signature entries with the declared owner and transaction hash. Support EIP-712, Ethereum signed-message signatures, preapproved owner hashes, and opaque contract-owner signatures. Sort on numeric owner address, reject duplicates and stale hashes, and encode dynamic contract payload offsets. Simulation delegates final signature and guard validation to the contract. A relayed preapproval requires a different sender from the approving owner so the on-chain validation checks the approved hash.
- Use live nonce checks and simulate the relay calldata and Safe caller before broadcast. For each direct submission, including deposits, approvals, and deployments, resolve the outer fees and estimate gas when no limit is supplied. Bound the margin and retries by the pinned block's gas limit, any applicable transaction gas cap, and the sender's funds after the transfer value. Ordinary transaction estimates use the same block and fork limits. Check the method result at the chosen limit and submit with the same fee parameters and limit. A deployment preview without a sender can simulate the factory without outer fees. [EIP-7825](https://eips.ethereum.org/EIPS/eip-7825)
- Retry simulations at a higher affordable limit when the provider runs out of gas or an execution method fails its Safe success check. Message verification treats a contract revert as an invalid signature and propagates provider gas exhaustion as an error. `safes messages verify` exposes the message signature-file schema.
- After mining, require exactly one success event for the intended hash from the selected Safe. Apply this rule to managed and regular Safes. Earlier 0.1.0 and 1.0.0 Safes use the outer receipt status and a failure event for the intended hash. Reserve a requested report before submission and record the receipt before final verification. For `--estimate`, complete estimation before writing the prepared report to `--out`.
- Regular Safe approvals, relays, and deployments use direct EOA submissions. The AuthAccount protocol route restricts targets for sponsored transactions and UserOperations. Reject that route before simulating a submission. AuthAccount owners can sign for Safe 1.5.0, whose contract-owner interface accepts a `bytes32` digest. Module simulation calls the Safe from the enabled module with no outer fees and checks the success boolean.

The fee code applies the 16,777,216 transaction gas cap from the relevant fork on Ethereum and its testnets, Base and Base Sepolia, BNB Smart Chain and its testnet, and Gnosis and Chiado. Polygon PoS and Amoy use 33,554,432 from Madhugiri. Arbitrum's separate execution cap is measured after deducting L1 posting gas. [Ethereum Osaka schedule](https://ethereum.github.io/execution-specs/diffs/prague/osaka/index.html) · [Base fork configuration](https://github.com/base/base/blob/main/crates/common/chains/src/chain.rs) · [BNB Smart Chain fork configuration](https://github.com/bnb-chain/bsc/blob/master/params/config.go) · [Gnosis Fusaka](https://github.com/gnosischain/specs/blob/master/network-upgrades/fusaka.md) · [Polygon Bor](https://github.com/0xPolygon/bor/releases/tag/v2.5.0) · [Arbitrum gas charging](https://github.com/OffchainLabs/nitro/blob/master/arbos/tx_processor.go)

At Karst activation, use the smaller of the pinned block gas limit and 16,777,216 for the following chains. These are the chains in the bundled Safe registry with a Karst timestamp in the pinned Optimism registry. Chains without a configured transaction cap use the pinned block gas limit. [OP Stack Karst](https://specs.optimism.io/protocol/karst/overview.html) · [Optimism registry at c3944bf](https://github.com/ethereum-optimism/superchain-registry/tree/c3944bfa1d25d38c60f8e0763d8a8af0ee815e37/superchain/configs)

| Karst activation (Unix seconds) | Chains |
| --- | --- |
| 1781712001 | Sepolia networks for Ink, Metal, Mode, OP, Soneium Minato, Unichain, and Zora |
| 1783317600 | GIWA Sepolia |
| 1783526401 | Mainnets for Ink, Metal, Mode, OP, Soneium, Unichain, and Zora |
| 1788868800 | World Chain Sepolia |
| 1789992000 | World Chain |

- `--dry-run` never broadcasts. Prepared intent files can target a future Safe nonce. Signing and relay check the selected account and live configuration, and execution requires the current Safe nonce. Asset transfers, arbitrary extension calls, and contract creation through an official helper can use the same preparation flow. Module and fallback contracts define their own application-specific methods.

## Deployment and replay

- Default to 1.5.0 with the regular singleton and no fallback handler. `--safe-variant l1|l2|chain-aware` selects the singleton or the official `SafeToL2Setup` recipe where available. Allow an explicit handler, `--fallback-handler default` where the registry supplies one, or `none`. Validate owner uniqueness, reserved addresses, threshold, factory and singleton bytecode, version, and requested chain IDs.
- Build the initializer deterministically with the input owner order and exact unsigned salt nonce. Use the factory's proxy creation code and its release's salt derivation. Compute the EVM CREATE2 address or the EraVM address using the factory's versioned bytecode hash and constructor input. Simulate fresh deployment and compare its result. Chain-specific factories deliberately include the chain ID in the salt. [Safe proxy factory](https://docs.safe.global/reference-smart-account/deployment/SafeProxyFactory) · [EraVM address derivation](https://docs.zksync.io/zksync-protocol/era-vm/differences/evm-instructions#address-derivation)
- Resolve every destination from the selected endpoint and the profile's `[rpc]` table. Preflight all endpoints before sending anything. Match live factory, initial singleton, optional setup and handler code, initializer, and predicted address. For an occupied deterministic address, require the expected live configuration before reporting it as already deployed. Decode the factory's event layout and match the predicted address when available. Use per-chain transaction recovery on partial completion, and skip verified existing matches on a rerun. One transaction per chain cannot provide cross-chain atomicity.
- Match Safe's documented cross-chain deployment support from 1.3.0 onward. Independent EraVM and EVM derivations, different factory variants, chain-specific salts and changes to any initializer input can produce different addresses. A replay accepts successful, canonical, direct factory calls using the supported plain or official chain-aware initializer, with no setup payment. Identify the factory by address and deployed runtime hash independently of the singleton release. Carry the recorded factory and its address derivation into destination planning. Replay preserves the original deployment calldata. Current owner or extension changes made after the original deployment stay on the source chain. [Safe multi-chain deployment](https://docs.safe.global/advanced/smart-account-multi-chain-deployment)

## Verification

Exercise all release rows and registry variant resolution, including absent factory records, legacy setup and signature fields, old and new module cursor conventions, both success-event layouts and the failure-only layout. Check local transaction hashes and predictions against contract calls, rejecting mismatched hashes and sender identities. Run CLI command tests through loopback RPC for read, preparation, relay errors, deployment, and mismatched multichain plans. Exercise representative deployment and owner or extension operations against local EVM contracts when available. Review scope and recovery against this spec after implementation.

## Review results

- Zig 0.17.1 passed all 181 tests and the installation smoke test. The new coverage checks release capabilities, registry membership, module pagination, EIP-712 layouts, signature packing, receipt evidence, and gas selection.
- Local Anvil tests deployed all nine releases and signed and executed an owner change on each. They also covered two-of-two execution, both legacy CREATE releases, deposits, guards, module replacement and execution, message signatures and approval, a contract-owner signature, and migration from 1.4.1 to 1.5.0.
- A chain-aware deployment and replay produced one address on two local chains with the expected singleton selection on each. A wrong-chain endpoint was rejected before the sender nonce changed. Read-only ZKsync Era calls confirmed the predictions for the official 1.3.0 and 1.4.1 EraVM factories.
- Local testing caught two failure paths that the mock transport alone did not cover. The native HTTP client is initialized in place to preserve active connection references. Direct Safe relays retest the gas limit against the inner success result because Safe 1.2.0 can consume the nonce and emit an execution failure after an outer estimate succeeds.
- Signature and message review verified that an on-chain approval can be fed directly into the signature array and that core message verification works with a bare Safe. EIP-1271 `bytes32` verification uses the installed handler when explicitly selected.

### Follow-up review

- Zig 0.17.1 passed all 190 tests and the installation smoke test. All 23 command tests passed with loopback RPC enabled. Sponsored sender selection and bundled receipt scoping were covered by fixtures.
- Local Anvil tests verified that a 1.4.1 factory can deploy a 1.3.0 singleton, that replay preserves both unused payment addresses when the payment amount is zero, and that an unwritable report path stops a deposit before submission.
- A native refund failed preflight on an unfunded Safe. After funding the Safe, the relay mined with the gas limit, fee caps, and explicit outer nonce recorded in the prepared transaction.

### Submission and replay review

- Zig 0.17.1 passed all 191 tests and the installation smoke test. The 25 command tests include AuthAccount route rejection for both sponsor modes, an AuthAccount owner signing preview, module success and failure, and both Safe templates.
- The relay fixture checks that gas estimation precedes execution simulation and that gas retries stay within the pinned relayer balance. This avoids the node's unbounded call allowance. [Geth call defaults](https://github.com/ethereum/go-ethereum/blob/v1.15.11/internal/ethapi/transaction_args.go#L350-L355) · [Geth balance check](https://github.com/ethereum/go-ethereum/blob/v1.15.11/core/state_transition.go#L242-L269)
- On two local Anvil chains, replay through the original 1.4.1 factory deployed a 1.3.0 singleton to the same proxy address with identical calldata. A low-balance relayer submitted with the checked gas limit, and an enabled contract module simulated with zero balance. The signed native refund failed preflight until the Safe was funded.

### Shared preflight and receipt review

- Zig 0.17.1 passed all 192 tests, including 26 loopback command tests, and the installation smoke test passed. The RPC fixtures cover an affordable deposit after subtracting its value, a deployment preview with and without a sender, retries after gas exhaustion and Safe inner failure, and message verification with an out-of-gas response. Offline checks cover the message schema and editor binding.
- Local Anvil checks mined a deployment, deposit, and approval with the gas limit and fees recorded during preflight. The deployment matched the senderless preview. A separate relayer executed the approved Safe transaction.
- The shared receipt verifier accepts a receipt containing valid success events for two different hashes and requires one match for the intended transaction. The tests cover both layouts, a missing match, and duplicate matches.

### Transaction gas cap and estimate output review

- Zig 0.17.1 passed all 194 tests, including 27 loopback command tests, and the installation smoke test passed. Safe previews and ordinary estimates both selected 16,777,216 gas from a 15,000,000 estimate and a 60,000,000 block limit on Ethereum after Osaka. A Safe simulation retry also stopped at that cap.
- A deployment estimate without a sender returned `SignerRequired` before its requested report was created. Retrying with a sender and the same path saved the prepared deployment report after estimation succeeded.
- Local Anvil with Osaka gas-limit enforcement estimated 15,065,211 gas for the fixture. It rejected a submission specifying 18,000,000 and mined the transaction with the CLI's 16,777,216 limit.

### Karst gas cap and verb help review

- The 17 Karst timestamps match the pinned Optimism registry for the bundled Safe chains. The fixtures verify a 15,000,000-gas estimate with a 60,000,000 block limit on Ethereum and Unichain. Safe previews, simulation retries, and ordinary estimates stay within 16,777,216 gas. Unit tests cover the activation boundary for each Karst schedule.
- Offline CLI checks cover group and verb help, signature options, deposit completion, and the migration variant choices. With a clean profile, missing inputs return exact usage. A senderless estimate suggests `--from ADDRESS` and a corrected deployment estimate can reuse the report path.
- Zig 0.17.1 passed all 196 tests, including 29 CLI command tests, and the installation smoke test. Formatting and diff checks passed.

### File exchange walkthrough

The two-owner walkthrough passed on local Anvil with Safe 1.5.0. Each owner
signed a separate copy of the intent. Simulation and estimation left the Safe
nonce, relayer nonce, and recipient balance unchanged. Execution advanced
the Safe nonce and transferred 0.01 ETH.
