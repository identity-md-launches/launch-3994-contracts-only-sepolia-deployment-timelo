# TimeLockMerkleDropH22 (TLMD22)

Hour 22 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 22 — Rolling Horizon: 24 Hourly Windows Across a 47-Hour Arc".

One standalone contract, `src/TimeLockMerkleDropH22.sol`: a non-token, time-locked Merkle claim vault.
During a fixed 24-hour window, a caller who presents a leaf and a Merkle proof that verify against the
baked-in root has a claim recorded for the index they name. Nothing is minted, nothing is paid out by a
claim, and there are no fees. The contract cannot be paused, upgraded or reconfigured.

## Deployment parameters

Everything is a compile-time constant. The constructor takes **no arguments**, reads no clock and calls
nothing, so it cannot revert on `block.timestamp` and deploys the same at any time, from any deployer.

| Constant | Value | Meaning |
| --- | --- | --- |
| `DROP_HOUR` | `22` | Which of the 24 hourly drops this is (`uint8`) |
| `UNLOCK_AT` | `1798729200` | 2026-12-31T15:00:00Z, first second a claim succeeds |
| `EXPIRES_AT` | `1798815600` | 2027-01-01T15:00:00Z, first second a claim fails and a sweep succeeds |
| `MERKLE_ROOT` | `0x8070c0dfd46d59574bc398927a87ba039048cf3c9df79f4aba694330a20e5fc7` | Root of the claim tree |
| `OWNER` | `0x293a101C65A367263141E0F354f1c6fCD190CEf3` | The launch owner; may sweep ETH after expiry, nothing else |

`EXPIRES_AT - UNLOCK_AT` is exactly 86400 seconds.

| Launch fact | Value |
| --- | --- |
| Chain | Sepolia (chain id 11155111) |
| Contract name | `TimeLockMerkleDropH22` |
| Constructor arguments | none |
| ETH sent at deployment | 0 (the constructor is not payable) |
| Calls needed after deployment | none |
| Token, pool, proxy, initializer | none |

The owner is a constant rather than a constructor argument because the brief fixes the constructor at
zero arguments. It is the owner this launch names, never the deployer, the factory or `tx.origin`.
It cannot be transferred or renounced.

## Interface

Views

- `symbol()` returns `"TLMD22"`; `totalSupply()` returns `0`. These identify the vault. It is not an ERC-20.
- `owner()` returns `OWNER`.
- `isWindowOpen()` returns `block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT`.
- `isClaimed(uint256 index)` returns whether the index has a claim.
- `claimRecord(uint256 index)` returns `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero while unclaimed.
- `verifyLeaf(bytes32 leaf, bytes32[] proof)` returns OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`.
  It ignores the clock and claim state.

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` checks, in this order:

1. `block.timestamp < UNLOCK_AT` reverts `NotYetUnlocked()`.
2. `block.timestamp >= EXPIRES_AT` reverts `DropExpired()`.
3. index already claimed reverts `AlreadyClaimed()`.
4. `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` false reverts `InvalidProof()`.

It then sets the index's bit in a packed bitmap (256 indexes per storage word), stores the caller, the leaf
and `uint64(block.timestamp)`, and emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
A claim is written once and never changes. `claim` is not payable and makes no external call.

`sweepAfterExpiry(address payable to)` sends the vault's whole ETH balance to `to` and emits
`SweptAfterExpiry(to, amount)`. It is `nonReentrant` (OpenZeppelin `ReentrancyGuard`) and reverts
`NotOwner()` for any caller but `OWNER`, `NotYetExpired()` while `block.timestamp < EXPIRES_AT`,
`ZeroRecipient()` for the zero address and `SweepFailed()` if the recipient refuses the ETH (nothing moves,
the owner can retry with another recipient). It can be called again for ETH that arrives later.

`receive()` accepts plain ETH transfers and emits `EthReceived(from, amount)`. The drop does not need ETH;
this exists only so that the "optional native ETH balance" the brief mentions can arrive.

## Assumptions

- **The tree is an OpenZeppelin-style tree**: keccak256, sorted pairs, as produced by
  `@openzeppelin/merkle-tree`. The root is taken from the brief as given. The leaves behind it are not in
  this repository and the contract does not know how they are encoded.
- **Timestamps** are block timestamps. A claim's transaction must land in a block whose timestamp is inside
  the window; submit with some margin before `EXPIRES_AT`.
- **`OWNER` can act on Sepolia.** If that wallet cannot sign there, ETH sent to the vault stays in it for good.

### What a claim record does and does not prove

The brief fixes the claim interface as `claim(index, leaf, proof)` with the leaf passed in as an opaque
`bytes32`. The contract therefore proves one thing: the recorded leaf verifies against `MERKLE_ROOT`. It
does not, and with this interface cannot, tie a leaf to an index or to the caller. In practice:

- A valid `(leaf, proof)` pair, once it appears in any transaction, can be submitted again by anyone under
  any other unclaimed index. Whoever claims an index first holds it; a pending claim can be front-run.
- As with every `MerkleProof.verify` tree, the root itself verifies with an empty proof, and so does any
  intermediate node with the upper part of a published proof. So during the window any address can record
  a claim for any index with `leaf = MERKLE_ROOT`, without knowing a real leaf. If the tree has a single
  leaf, that is simply the legitimate claim.

Nothing of value moves on a claim, so no funds are exposed by this. But a `DropClaimed` event or a
`claimRecord` on its own is not proof of eligibility, and an index can be occupied by someone it was not
meant for. Whatever consumes these records must check that the recorded `leaf` is one of the tree's real
leaves and that the index and claimant are the ones that leaf was issued for. Closing this on chain means
deriving the leaf inside `claim` from `index` and `msg.sender`, which needs the requester's leaf encoding
and changes the specified behaviour; it was not done here. `test_leafIsNotBoundToIndexOrCaller` pins the
behaviour down so nobody mistakes it for something stronger.

## Roles and operational responsibilities

| Who | Can do | Cannot do |
| --- | --- | --- |
| `OWNER` | `sweepAfterExpiry` from `EXPIRES_AT` on | pause, upgrade, change the root or window, touch claims, move ETH before expiry, hand over ownership |
| Anyone | `claim` during the window with a verifying leaf and proof; send ETH; read views | anything else |
| Deployer / factory | nothing | everything |

The requester (owner):

- Publish each participant's index, leaf and proof off chain before `UNLOCK_AT`. The contract holds only the root.
- Validate claim records off chain as described above before acting on them.
- After `EXPIRES_AT`, call `sweepAfterExpiry(to)` from `OWNER` if the vault holds ETH, with a recipient that accepts ETH.
- Do not send ETH you need back before `EXPIRES_AT`; there is no earlier withdrawal. Never send tokens or
  NFTs: the contract has no way to return them.

## After launch

Nothing to configure. There are no setters and no post-deployment calls. The launch (deployment, explorer
verification) is carried out by the network's deployer, not by this repository; no `launch.json` is
included here on purpose.

`script/Deploy.s.sol` is a reference for local rehearsal and review only. It reads no environment and its
`deploy()` is just `new TimeLockMerkleDropH22()`.

## Build and test

```sh
forge build
forge test
forge fmt --check
```

Foundry settings (`foundry.toml`): `solc = "0.8.26"`, `evm_version = "cancun"`, optimizer on (200 runs),
`bytecode_hash = "none"`. No `ffi`, no filesystem access, no environment variables in tests.

**Compiler.** The contract is written for Solidity 0.8.24 (`pragma solidity ^0.8.24`) and was also built
and tested here with solc 0.8.24. `foundry.toml` pins 0.8.26 because the launch's own deployment checks
are fixed at `pragma solidity 0.8.26` and have to compile in this project; the source uses nothing newer
than 0.8.24. Runtime size is about 2.5 KB.

`forge build` prints `block-timestamp` lint warnings for the five comparisons against the window. They are
the contract's purpose, and are left visible rather than switched off.

### What the tests cover

- `test/TimeLockMerkleDropH22.t.sol` — the contract as it ships: constants; constructor at any timestamp;
  `NotYetUnlocked` at `UNLOCK_AT - 1`; valid claims at `UNLOCK_AT` and `EXPIRES_AT - 1` with event and
  record; `DropExpired` at `EXPIRES_AT`; duplicate claims; order of checks; bitmap packing read straight
  from storage; invalid proofs; ETH in; sweep gating by caller and time at `EXPIRES_AT - 1` / `EXPIRES_AT`;
  zero and refusing recipients; a reentrant owner; fuzz tests of every clock rule, concentrated on the
  boundaries.
- `test/TimeLockMerkleDropH22.Merkle.t.sol` — real multi-level proofs. Because the production leaves are not
  available, these run the shipped runtime bytecode with only the root swapped for a tree built in the
  test (1 to 40 leaves, fuzzed), and reject wrong, tampered, truncated and over-long proofs.
- `test/TimeLockMerkleDropH22.invariant.t.sol` — random sequences of claims, deposits, sweeps and time
  steps: ETH leaves only through an owner sweep after expiry and is fully accounted for; claim records are
  write-once and dated inside the window.
- `test/Deploy.t.sol` — zero-argument deployment through the script function and through `CREATE2` of the
  creation code as built.

Tests of the shipped contract use the one proof derivable from the root alone (`leaf = MERKLE_ROOT`, empty
proof). No test exercises a production leaf, because none was supplied.

## Dependencies

Vendored as ordinary files under `lib/` (see `lib/README.md`): forge-std v1.11.0 (tests and script only)
and the four OpenZeppelin Contracts v5.5.0 files the contract compiles (`ReentrancyGuard`, `StorageSlot`,
`MerkleProof`, `Hashes`), unmodified. Only internal library functions are used, so the bytecode has
nothing to link.

## Open items

- Passing tests are not an audit. No independent review and no Slither or other static-analysis run was
  done as part of this work.
- The Merkle root was not checked against a leaf set; none was provided.
- The leaf-binding limitation above is inherent in the specified interface and is the requester's to accept or change.
