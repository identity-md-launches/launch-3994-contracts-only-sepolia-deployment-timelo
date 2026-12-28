# Vendored dependencies

Ordinary files, no git submodules. Copied unmodified from the upstream release tarballs.

| Path | Upstream | Tag | What is vendored |
| --- | --- | --- | --- |
| `lib/forge-std` | https://github.com/foundry-rs/forge-std | `v1.11.0` | `src/`, licences, `package.json` (test and script only) |
| `lib/openzeppelin-contracts` | https://github.com/OpenZeppelin/openzeppelin-contracts | `v5.5.0` | only the four files the contract compiles: `utils/ReentrancyGuard.sol`, `utils/StorageSlot.sol`, `utils/cryptography/MerkleProof.sol`, `utils/cryptography/Hashes.sol`, plus `LICENSE` and `package.json` |

To check a file against upstream, diff it with the same path at the tag above.
