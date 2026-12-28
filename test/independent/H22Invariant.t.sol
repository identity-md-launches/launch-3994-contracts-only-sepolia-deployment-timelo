// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH22} from "../../src/TimeLockMerkleDropH22.sol";
import {H22Harness, HeapTree} from "./H22Harness.sol";
import {NoEtherPayee, RefundingPayee} from "./H22Sweep.t.sol";

/// @dev Calls the vault in random order as several people and keeps a plain-mapping model of what must have
/// happened. Each call is checked against the exact error the brief names. The first disagreement is kept in
/// `violation`, because a revert inside a handler would be swallowed.
contract H22Handler is H22Harness {
    struct Claim {
        address who;
        bytes32 leaf;
        uint256 at;
    }

    uint256 public clock;
    string public violation;

    uint256 public moneyIn;
    uint256 public moneyOut;
    uint256 public refunded;
    uint256 public claims;
    uint256 public sweeps;

    uint256[] internal _indexes; // every index a call may name, few enough to collide
    mapping(uint256 index => Claim) internal _claimAt;
    mapping(bytes32 leaf => bool) public spent;
    address payable[] internal _payees;

    constructor(TimeLockMerkleDropH22 vault_, bytes32[] memory nodes_) {
        vault = vault_;
        nodes = nodes_;
        clock = UNLOCK - 2 hours;
        uint256 top = type(uint256).max;
        uint256[14] memory picks = [uint256(0), 1, 2, 7, 254, 255, 256, 257, 511, 512, 1 << 128, 1 << 255, top - 1, top];
        for (uint256 i; i < picks.length; ++i) {
            _indexes.push(picks[i]);
        }
        _payees.push(payable(makeAddr("payee one")));
        _payees.push(payable(makeAddr("payee two")));
        _payees.push(payable(address(new RefundingPayee())));
        _payees.push(payable(address(new NoEtherPayee())));
        _payees.push(payable(address(vault_)));
        _payees.push(payable(address(0)));
    }

    modifier onTheClock() {
        vm.warp(clock);
        _;
    }

    function wait_(uint256 seconds_) external {
        clock += bound(seconds_, 1, 3 hours);
    }

    /// @dev Lands on the seconds that matter, never backwards.
    function waitForEdge(uint256 which) external {
        uint256[4] memory edges = [UNLOCK - 1, UNLOCK, EXPIRY - 1, EXPIRY];
        uint256 edge = edges[bound(which, 0, 3)];
        // one call must not skip the whole window
        if (edge > clock && (edge < EXPIRY - 1 || clock >= EXPIRY - 6 hours)) clock = edge;
    }

    function claim(uint256 indexSeed, uint256 leafSeed, uint256 callerSeed) external onTheClock {
        uint256 who = bound(leafSeed, 0, LEAVES - 1);
        _claim(indexSeed, _leafFor(who), _proof(who), callerSeed, true);
    }

    function claimForged(uint256 indexSeed, uint256 leafSeed, uint256 callerSeed, uint256 how) external onTheClock {
        uint256 who = bound(leafSeed, 0, LEAVES - 1);
        bytes32 leaf = _leafFor(who);
        bytes32[] memory proof = _proof(who);
        how = bound(how, 0, 5);
        if (how == 0) leaf = _leafFor(LEAVES + who); // not on the list
        if (how == 1) proof[proof.length - 1] = ~proof[proof.length - 1];
        if (how == 2) proof = new bytes32[](0);
        if (how == 3) (leaf, proof) = (nodes[0], new bytes32[](0)); // the public root on its own
        if (how == 4) proof = _proof((who + 1) % LEAVES);
        if (how == 5) leaf = bytes32(0);
        _claim(indexSeed, leaf, proof, callerSeed, false);
    }

    function _claim(uint256 indexSeed, bytes32 leaf, bytes32[] memory proof, uint256 callerSeed, bool genuine) private {
        uint256 index = _indexes[bound(indexSeed, 0, _indexes.length - 1)];
        address caller = _holder(bound(callerSeed, 0, 5));

        bytes4 expected;
        if (clock < UNLOCK) expected = TimeLockMerkleDropH22.NotYetUnlocked.selector;
        else if (clock >= EXPIRY) expected = TimeLockMerkleDropH22.DropExpired.selector;
        else if (_claimAt[index].at != 0 || spent[leaf]) expected = TimeLockMerkleDropH22.AlreadyClaimed.selector;
        else if (!genuine) expected = TimeLockMerkleDropH22.InvalidProof.selector;

        vm.prank(caller);
        (bool ok, bytes memory out) = address(vault).call(abi.encodeCall(vault.claim, (index, leaf, proof)));
        _expect("claim", ok, out, expected);
        if (ok) {
            _claimAt[index] = Claim(caller, leaf, clock);
            spent[leaf] = true;
            ++claims;
        }
    }

    function deposit(uint256 amount, uint256 callerSeed) external onTheClock {
        amount = bound(amount, 0, 10 ether);
        address caller = _holder(bound(callerSeed, 0, 5));
        vm.deal(caller, amount);
        vm.prank(caller);
        (bool ok, bytes memory out) = address(vault).call{value: amount}("");
        _expect("deposit", ok, out, 0);
        if (ok) moneyIn += amount;
    }

    /// @dev ETH that reaches the vault without calling it.
    function forceEther(uint256 amount) external onTheClock {
        amount = bound(amount, 1, 1 ether);
        vm.deal(address(vault), address(vault).balance + amount);
        moneyIn += amount;
    }

    function sweep(bool byOwner, uint256 callerSeed, uint256 payeeSeed) external onTheClock {
        address caller = byOwner ? LAUNCH_OWNER : _holder(bound(callerSeed, 0, 5));
        uint256 pick = bound(payeeSeed, 0, _payees.length - 1);
        uint256 balance = address(vault).balance;

        bytes4 expected;
        if (!byOwner) expected = TimeLockMerkleDropH22.NotOwner.selector;
        else if (clock < EXPIRY) expected = TimeLockMerkleDropH22.NotYetExpired.selector;
        else if (pick == 5) expected = TimeLockMerkleDropH22.ZeroRecipient.selector;
        else if (pick == 4) expected = TimeLockMerkleDropH22.SelfRecipient.selector;
        else if (pick == 3) expected = TimeLockMerkleDropH22.SweepFailed.selector;

        vm.prank(caller);
        (bool ok, bytes memory out) = address(vault).call(abi.encodeCall(vault.sweepAfterExpiry, (_payees[pick])));
        _expect("sweep", ok, out, expected);
        if (ok) {
            uint256 back = pick == 2 ? balance / 4 : 0;
            moneyOut += balance - back;
            refunded += back;
            ++sweeps;
        }
    }

    function _expect(string memory what, bool ok, bytes memory out, bytes4 expected) private {
        bool right = expected == 0 ? ok : !ok && out.length == 4 && bytes4(out) == expected;
        if (!right && bytes(violation).length == 0) {
            violation = string.concat(what, " at ", vm.toString(clock), " answered ", vm.toString(out));
        }
    }

    function indexes() external view returns (uint256[] memory) {
        return _indexes;
    }

    function claimAt(uint256 index) external view returns (Claim memory) {
        return _claimAt[index];
    }

    function paidOut() external view returns (uint256 total) {
        for (uint256 i; i < 4; ++i) {
            total += _payees[i].balance;
        }
    }
}

/// @notice Properties that hold after any order of claims, forgeries, deposits, forced ETH, sweeps and waits.
contract H22InvariantTest is H22Harness {
    H22Handler internal handler;

    function setUp() public {
        vm.warp(UNLOCK - 2 hours);
        _setUpVaults();
        handler = new H22Handler(vault, nodes);
        targetContract(address(handler));
        bytes4[] memory selectors = new bytes4[](7);
        selectors[0] = H22Handler.wait_.selector;
        selectors[1] = H22Handler.waitForEdge.selector;
        selectors[2] = H22Handler.claim.selector;
        selectors[3] = H22Handler.claimForged.selector;
        selectors[4] = H22Handler.deposit.selector;
        selectors[5] = H22Handler.forceEther.selector;
        selectors[6] = H22Handler.sweep.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
    }

    /// @notice Every call succeeded or failed with the error the model names.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 80
    function invariant_everyCallAnswersAsTheBriefSays() public view {
        assertEq(handler.violation(), "");
    }

    /// @notice What the vault holds is what came in less what the owner swept, and nothing leaves early.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 80
    function invariant_etherIsConserved() public view {
        assertEq(address(vault).balance, handler.moneyIn() - handler.moneyOut());
        assertEq(handler.paidOut(), handler.moneyOut());
        if (handler.clock() < EXPIRY) assertEq(handler.moneyOut(), 0);
    }

    /// @notice The bitmap, the records and the model agree on every index, claimed or not.
    /// forge-config: default.invariant.runs = 128
    /// forge-config: default.invariant.depth = 80
    function invariant_recordsAreFinalAndComplete() public view {
        uint256[] memory indexes = handler.indexes();
        uint256 marked;
        for (uint256 i; i < indexes.length; ++i) {
            H22Handler.Claim memory made = handler.claimAt(indexes[i]);
            assertEq(vault.isClaimed(indexes[i]), made.at != 0);
            _assertRecord(vault, indexes[i], made.who, made.leaf, made.at);
            if (made.at != 0) {
                ++marked;
                assertTrue(made.at >= UNLOCK && made.at < EXPIRY);
            }
        }
        uint256 spent;
        for (uint256 i; i < LEAVES; ++i) {
            assertEq(vault.isLeafClaimed(_leafFor(i)), handler.spent(_leafFor(i)));
            if (handler.spent(_leafFor(i))) ++spent;
        }
        assertEq(marked, handler.claims());
        assertEq(spent, handler.claims(), "one genuine leaf behind every record");
        assertEq(vault.totalSupply(), 0);
        assertFalse(vault.isClaimed(3), "an index no call named");
    }

    /// @notice The handler reaches every outcome it models, so the invariants are not vacuous.
    function test_handlerReachesEveryOutcome() public {
        handler.deposit(2 ether, 1);
        handler.forceEther(1 ether);
        handler.claim(0, 0, 0); // locked
        handler.waitForEdge(0);
        handler.claim(0, 0, 0); // still locked, by a second
        handler.waitForEdge(1);
        for (uint256 how; how < 6; ++how) {
            handler.claimForged(0, 0, 0, how);
        }
        assertEq(handler.claims(), 0);
        handler.claim(0, 0, 0);
        handler.claim(0, 1, 1); // index taken
        handler.claim(1, 0, 1); // leaf spent
        assertEq(handler.claims(), 1);
        while (handler.clock() < EXPIRY - 6 hours) {
            handler.wait_(3 hours);
        }
        handler.waitForEdge(2);
        assertEq(handler.clock(), EXPIRY - 1);
        handler.claim(13, 12, 5);
        assertEq(handler.claims(), 2);
        handler.sweep(true, 0, 0);
        assertEq(handler.sweeps(), 0);
        handler.waitForEdge(3);
        handler.claim(2, 2, 2); // expired
        assertEq(handler.claims(), 2);
        handler.sweep(false, 0, 0);
        for (uint256 pick = 3; pick < 6; ++pick) {
            handler.sweep(true, 0, pick);
        }
        assertEq(handler.sweeps(), 0);
        handler.sweep(true, 0, 2);
        handler.sweep(true, 0, 0);
        assertEq(handler.sweeps(), 2);
        assertEq(handler.refunded(), 0.75 ether);
        assertEq(address(vault).balance, 0);
        invariant_everyCallAnswersAsTheBriefSays();
        invariant_etherIsConserved();
        invariant_recordsAreFinalAndComplete();
    }
}
