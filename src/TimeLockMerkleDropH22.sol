// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropH22 (TLMD22)
/// @notice Hour 22 of 24 of the Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf:
/// "Hour 22 - Rolling Horizon: 24 Hourly Windows Across a 47-Hour Arc".
///
/// A non-token, time-locked Merkle claim vault. A claim records, for one index, who presented a leaf and
/// a non-empty proof that verify against `MERKLE_ROOT` while the window `[UNLOCK_AT, EXPIRES_AT)` was open.
/// Each index and each leaf can be claimed once. Nothing is minted and nothing is paid out by a claim;
/// there is no protocol token and there are no fees.
///
/// The contract is not pausable and not upgradeable. Every parameter is a compile-time constant, the
/// constructor takes no arguments and never reads `block.timestamp`, so it cannot revert on the clock.
/// The only privileged action is `sweepAfterExpiry`, which lets the fixed owner move any native ETH that
/// was voluntarily sent here, and only once the window has closed.
contract TimeLockMerkleDropH22 is ReentrancyGuard {
    /// @notice Which hourly drop of the 24 this contract is.
    uint8 public constant DROP_HOUR = 22;

    /// @notice First second at which `claim` succeeds: 2026-12-31T15:00:00Z.
    uint256 public constant UNLOCK_AT = 1_798_729_200;

    /// @notice First second at which `claim` no longer succeeds and `sweepAfterExpiry` does:
    /// 2027-01-01T15:00:00Z, exactly 86400 seconds after `UNLOCK_AT`.
    uint256 public constant EXPIRES_AT = 1_798_815_600;

    /// @notice Root of the Merkle tree of claimable leaves (OpenZeppelin sorted-pair keccak256 tree).
    bytes32 public constant MERKLE_ROOT = 0x8070c0dfd46d59574bc398927a87ba039048cf3c9df79f4aba694330a20e5fc7;

    /// @notice The launch owner. Fixed for the life of the contract: it cannot be transferred or renounced.
    /// Its only power is `sweepAfterExpiry`.
    address public constant OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    /// @dev One claim, stored in two slots: `claimant` and `claimedAt` share the first.
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @dev Packed claim bitmap: bit `index % 256` of word `index / 256`.
    mapping(uint256 wordIndex => uint256 word) private _claimedBitMap;

    /// @dev Claim details by index. Written once, when the index's bit is set.
    mapping(uint256 index => ClaimRecord record) private _claimRecords;

    /// @dev Leaves that already have a claim. A leaf is spent by its first claim, whatever the index.
    mapping(bytes32 leaf => bool claimed) private _leafClaimed;

    /// @notice A claim was recorded for `index`.
    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    /// @notice Native ETH was sent to the vault. It stays here until the owner sweeps it after expiry.
    event EthReceived(address indexed from, uint256 amount);

    /// @notice The owner moved the vault's whole native ETH balance to `to` after expiry.
    event SweptAfterExpiry(address indexed to, uint256 amount);

    /// @notice `claim` was called before `UNLOCK_AT`.
    error NotYetUnlocked();
    /// @notice `claim` was called at or after `EXPIRES_AT`.
    error DropExpired();
    /// @notice `claim` was called for an index that already has a claim, or with a leaf that already has one.
    error AlreadyClaimed();
    /// @notice The proof is empty, or the leaf and proof do not verify against `MERKLE_ROOT`.
    error InvalidProof();
    /// @notice `sweepAfterExpiry` was called by an address other than `OWNER`.
    error NotOwner();
    /// @notice `sweepAfterExpiry` was called before `EXPIRES_AT`.
    error NotYetExpired();
    /// @notice `sweepAfterExpiry` was given the zero address as recipient.
    error ZeroRecipient();
    /// @notice `sweepAfterExpiry` was given the vault itself as recipient, which would move nothing.
    error SelfRecipient();
    /// @notice The recipient of `sweepAfterExpiry` refused the ETH.
    error SweepFailed();

    /// @notice Accepts optional native ETH. Nothing in the drop needs it and no claim pays it out.
    receive() external payable {
        emit EthReceived(msg.sender, msg.value);
    }

    /// @notice Records a claim for `index` by the caller.
    /// @dev Checks run in this order: clock, duplicate (index, then leaf), proof.
    ///
    /// An empty proof is refused: with one, `MerkleProof.verify` accepts exactly `leaf == MERKLE_ROOT`, a
    /// public constant, which would let anyone claim without knowing the tree. The tree must therefore
    /// have at least two leaves. A leaf is spent by its first claim, so a published `(leaf, proof)` pair
    /// cannot be recorded again under another index.
    ///
    /// The leaf is whatever the caller presents: the contract does not know how the tree's leaves are
    /// encoded and so cannot derive one from `index` and the caller (see the README for what remains
    /// open because of that).
    /// @param index The claim slot to mark. Each index can be claimed once.
    /// @param leaf The Merkle leaf being proven. Each leaf can be claimed once.
    /// @param proof Sibling hashes from the leaf up to the root. Must not be empty.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();

        uint256 wordIndex = index >> 8;
        uint256 mask = uint256(1) << (index & 0xff);
        uint256 word = _claimedBitMap[wordIndex];
        if (word & mask != 0) revert AlreadyClaimed();
        if (_leafClaimed[leaf]) revert AlreadyClaimed();

        if (proof.length == 0 || !MerkleProof.verify(proof, MERKLE_ROOT, leaf)) revert InvalidProof();

        // block.timestamp < EXPIRES_AT here, so the cast cannot truncate.
        // forge-lint: disable-next-line(unsafe-typecast)
        uint64 claimedAt = uint64(block.timestamp);
        _claimedBitMap[wordIndex] = word | mask;
        _leafClaimed[leaf] = true;
        _claimRecords[index] = ClaimRecord({claimant: msg.sender, claimedAt: claimedAt, leaf: leaf});

        // claim makes no external call: MerkleProof.verify is an internal library function.
        // forge-lint: disable-next-line(reentrancy-events)
        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, claimedAt);
    }

    /// @notice Sends the vault's whole native ETH balance to `to`. Owner only, and only once
    /// `block.timestamp >= EXPIRES_AT`.
    /// @param to Recipient of the balance. Must not be the zero address or the vault itself, and must
    /// accept ETH.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotYetExpired();
        if (to == address(0)) revert ZeroRecipient();
        if (to == address(this)) revert SelfRecipient();

        uint256 amount = address(this).balance;
        emit SweptAfterExpiry(to, amount);

        (bool sent,) = to.call{value: amount}("");
        if (!sent) revert SweepFailed();
    }

    /// @notice The vault's short identifier. This is not an ERC-20: there is no token.
    function symbol() external pure returns (string memory) {
        return "TLMD22";
    }

    /// @notice Always zero: the vault mints nothing.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    /// @notice The only privileged address; same value as `OWNER`.
    function owner() external pure returns (address) {
        return OWNER;
    }

    /// @notice Whether `claim` can succeed right now: `UNLOCK_AT <= block.timestamp < EXPIRES_AT`.
    function isWindowOpen() external view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    /// @notice Whether `index` has been claimed.
    function isClaimed(uint256 index) public view returns (bool) {
        return _claimedBitMap[index >> 8] & (uint256(1) << (index & 0xff)) != 0;
    }

    /// @notice Whether `leaf` has been spent by a claim, under any index.
    function isLeafClaimed(bytes32 leaf) external view returns (bool) {
        return _leafClaimed[leaf];
    }

    /// @notice Who claimed `index`, with which leaf and when. All zero while the index is unclaimed.
    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage record = _claimRecords[index];
        return (record.claimant, record.leaf, record.claimedAt);
    }

    /// @notice Whether `leaf` and `proof` verify against `MERKLE_ROOT`. Ignores the clock and claim state.
    /// @dev The plain OpenZeppelin check, so it is also true for `MERKLE_ROOT` with an empty proof, which
    /// `claim` refuses. True here means "in the tree", not "claimable".
    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) external pure returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }
}
