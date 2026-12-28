# TimeLockMerkleDropH22 (TLMD22)

Hour 22 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
"Hour 22 — Rolling Horizon: 24 Hourly Windows Across a 47-Hour Arc".

One standalone contract, `src/TimeLockMerkleDropH22.sol`: a non-token, time-locked Merkle claim vault.
During a fixed 24-hour window, a caller who presents a leaf and a non-empty Merkle proof that verify against
the baked-in root has a claim recorded for the index they name. Each index and each leaf can be claimed
once. Nothing is minted, nothing is paid out by a claim, and there are no fees. The contract cannot be
paused, upgraded or reconfigured.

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
- `isLeafClaimed(bytes32 leaf)` returns whether the leaf has been spent by a claim, under any index.
- `claimRecord(uint256 index)` returns `(address claimant, bytes32 leaf, uint64 claimedAt)`, all zero while unclaimed.
- `verifyLeaf(bytes32 leaf, bytes32[] proof)` returns OpenZeppelin `MerkleProof.verify(proof, MERKLE_ROOT, leaf)`.
  It ignores the clock and claim state, and it is the plain OpenZeppelin check: it is also true for
  `MERKLE_ROOT` with an empty proof, which `claim` refuses. True means "in the tree", not "claimable".

`claim(uint256 index, bytes32 leaf, bytes32[] proof)` checks, in this order:

1. `block.timestamp < UNLOCK_AT` reverts `NotYetUnlocked()`.
2. `block.timestamp >= EXPIRES_AT` reverts `DropExpired()`.
3. index already claimed reverts `AlreadyClaimed()`.
4. leaf already spent by a claim under any index reverts `AlreadyClaimed()`.
5. empty proof, or `MerkleProof.verify(proof, MERKLE_ROOT, leaf)` false, reverts `InvalidProof()`.

It then sets the index's bit in a packed bitmap (256 indexes per storage word), marks the leaf spent, stores
the caller, the leaf and `uint64(block.timestamp)`, and emits
`DropClaimed(uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt)`.
A claim is written once and never changes. `claim` is not payable and makes no external call.

`sweepAfterExpiry(address payable to)` sends the vault's whole ETH balance to `to` and emits
`SweptAfterExpiry(to, amount)`. It is `nonReentrant` (OpenZeppelin `ReentrancyGuard`) and reverts
`NotOwner()` for any caller but `OWNER`, `NotYetExpired()` while `block.timestamp < EXPIRES_AT`,
`ZeroRecipient()` for the zero address, `SelfRecipient()` for the vault's own address (that transfer would
report a sweep and move nothing) and `SweepFailed()` if the recipient refuses the ETH (nothing moves, the
owner can retry with another recipient). It can be called again for ETH that arrives later.

`receive()` accepts plain ETH transfers and emits `EthReceived(from, amount)`. The drop does not need ETH;
this exists only so that the "optional native ETH balance" the brief mentions can arrive.

## Assumptions

- **The tree is an OpenZeppelin-style tree**: keccak256, sorted pairs, as produced by
  `@openzeppelin/merkle-tree`. The root is taken from the brief as given. The leaves behind it are not in
  this repository and the contract does not know how they are encoded.
- **The tree has at least two leaves.** `claim` refuses an empty proof, because the only thing an empty
  proof verifies is the root itself, which is public. A tree of a single leaf has that leaf as its root and
  no other proof, so it could not be claimed from this contract at all. (Such a tree would gate nothing:
  its one leaf is the published root.) **If the tree behind `MERKLE_ROOT` has one leaf, do not launch this
  build.**
- **Timestamps** are block timestamps. A claim's transaction must land in a block whose timestamp is inside
  the window; submit with some margin before `EXPIRES_AT`.
- **`OWNER` can act on Sepolia.** If that wallet cannot sign there, ETH sent to the vault stays in it for good.

### What a claim record does and does not prove

The brief fixes the claim interface as `claim(index, leaf, proof)` with the leaf passed in as an opaque
`bytes32`, and gives the root but not the leaves or how they are encoded. Within that, the contract
enforces:

- **A claim needs a value from inside the tree.** The root with an empty proof is refused, so nobody can
  record a claim from the public constant alone.
- **One claim per index, one claim per leaf.** A `(leaf, proof)` pair, once used, records nothing more under
  any index, for its holder or for anyone who copied it from a transaction. The number of records is bounded
  by the size of the tree, not by gas.

What it does not enforce, because it cannot derive a leaf without knowing the requester's encoding:

- **A leaf is not tied to the caller or to an index.** Until it is spent, a leaf claims for whoever presents
  it first, under whichever free index they name. A pending claim can be copied from the public mempool and
  land first; the copier is then the recorded claimant, and the leaf is spent, so its holder has no claim
  left to make. A claim also publishes its sibling hashes: for two leaves that share a parent, one holder's
  claim reveals the other's leaf, with a working proof, to everyone.
- **An interior node of the tree passes for a leaf.** With the upper part of a published proof, the parent
  of two leaves (or any node above it, below the root) verifies like a leaf and can occupy one index, once.

Nothing of value moves on a claim, so no funds are exposed by this. But a `DropClaimed` event or a
`claimRecord` on its own is not proof of eligibility, and an index can be occupied by someone it was not
meant for. Whatever consumes these records must check that the recorded `leaf` is one of the tree's real
leaves and that the index and claimant are the ones that leaf was issued for; a participant whose leaf was
spent by someone else shows up as exactly such a mismatch and has to be settled off chain.

Closing both points on chain means deriving the leaf inside `claim` from `index` and `msg.sender` (for
example OpenZeppelin `StandardMerkleTree` over `(uint256 index, address account)`) and refusing any other
leaf. That is a small change, but only correct if it is the encoding the tree behind `MERKLE_ROOT` was
actually built with: a wrong guess makes the drop unclaimable for good, so it was not guessed here.
`test_whatTheContractStillCannotBind` pins the remaining behaviour down so nobody mistakes it for something
stronger. Participants can lower their exposure by claiming through a private transaction relay.

## Roles and operational responsibilities

| Who | Can do | Cannot do |
| --- | --- | --- |
| `OWNER` | `sweepAfterExpiry` from `EXPIRES_AT` on | pause, upgrade, change the root or window, touch claims, move ETH before expiry, hand over ownership |
| Anyone | `claim` during the window with an unspent leaf and a non-empty proof that verify, for a free index; send ETH; read views | anything else |
| Deployer / factory | nothing | everything |

The requester (owner):

- Give each participant their index, leaf and proof before `UNLOCK_AT`, privately: a leaf is a bearer
  value until it is spent, so a public list of leaves and proofs lets anyone claim with them. The contract
  holds only the root.
- Confirm the tree has at least two leaves (see Assumptions).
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
and tested with solc 0.8.24. `foundry.toml` pins 0.8.26 because the launch's own deployment checks
are fixed at `pragma solidity 0.8.26` and have to compile in this project; the source uses nothing newer
than 0.8.24. Runtime size is about 2.8 KB.

`forge build` prints `block-timestamp` lint warnings for the five comparisons against the window. They are
the contract's purpose, and are left visible rather than switched off.

### What the tests cover

The leaves behind the production root are not in this repository, and since the root alone no longer
claims anything, no test can make a claim succeed on the contract exactly as shipped. Every test in which
a claim has to succeed therefore runs the shipped runtime bytecode with only the root swapped for a tree
built in the test (`DropFixture._cloneWithRoot`); everything else in that bytecode is what deploys.

- `test/TimeLockMerkleDropH22.t.sol` — constants, views, constructor at any timestamp and the whole sweep
  path on the contract as shipped; on the root-swapped clone: `NotYetUnlocked` at `UNLOCK_AT - 1`; valid
  claims at `UNLOCK_AT` and `EXPIRES_AT - 1` with event and record; `DropExpired` at `EXPIRES_AT`;
  duplicate index; spent leaf replayed under other indexes; order of checks; bitmap packing and the
  spent-leaf flags read straight from storage. Against the production root: invalid proofs, and the root
  with an empty proof refused for any caller, index and second of the window. Sweep gating by caller and
  time at `EXPIRES_AT - 1` / `EXPIRES_AT`; zero, self and refusing recipients; a reentrant owner; fuzz tests
  of every clock rule, concentrated on the boundaries.
- `test/TimeLockMerkleDropH22.Merkle.t.sol` — multi-level proofs on trees of 2 to 40 leaves (fuzzed): every
  leaf claims once and only once; wrong, tampered, truncated, over-long and empty proofs are rejected; a
  one-leaf tree has no claim; and the two things the contract still cannot bind (see above).
- `test/TimeLockMerkleDropH22.invariant.t.sol` — random sequences of valid, replayed, forged and
  root-as-leaf claims, deposits, sweeps and time steps: ETH leaves only through an owner sweep after expiry
  and is fully accounted for; claim records are write-once and dated inside the window; no leaf is ever
  recorded twice and there are never more records than leaves.
- `test/Deploy.t.sol` — zero-argument deployment through the script function and through `CREATE2` of the
  creation code as built.

## Dependencies

Vendored as ordinary files under `lib/` (see `lib/README.md`): forge-std v1.11.0 (tests and script only)
and the four OpenZeppelin Contracts v5.5.0 files the contract compiles (`ReentrancyGuard`, `StorageSlot`,
`MerkleProof`, `Hashes`), unmodified. Only internal library functions are used, so the bytecode has
nothing to link.

## Open items

- Passing tests are not an audit. No Slither or other static-analysis run was done as part of this work.
- The Merkle root was not checked against a leaf set; none was provided. No test exercises a production leaf.
- **Requester's decision: the leaf encoding.** The contract accepts any unspent value that verifies under
  the root. If the requester states how the leaves were built, `claim` can require the leaf it derives from
  `index` and `msg.sender`, which removes front-running, sibling-leaf exposure and interior nodes together
  (see "What a claim record does and does not prove"). Until then those are accepted limits of this build.
- **Requester's confirmation: the tree has at least two leaves.**
- **Requester's confirmation: `OWNER`.** The constructor takes no arguments, so the launch cannot fill the
  owner in; `0x293a101C65A367263141E0F354f1c6fCD190CEf3` is the owner given in this launch's terms, written
  into the source. Check it against the launch record before deployment: it cannot be changed afterwards.
