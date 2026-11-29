// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {Fixture} from "./utils/Fixture.sol";
import {MockIMD, MockIntake} from "./utils/Mocks.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice Drives random customers, Intake outcomes, settles, refunds, time jumps and attacks.
contract Handler is Base {
    ImdPicksEscrow internal esc;
    MockIMD internal imd;
    MockIntake internal intake;
    address internal writer;
    address[3] internal users = [address(0xA11CE), address(0xB0B), address(0xC4A2)];
    bytes32[] public orders;
    uint256 public calls;
    uint256 public settled;
    ImdPicksRefundReserve public rr;
    uint256 public reserveFunded;
    /// Per payer: IMD paid in, and IMD returned (escrow refunds + reserve top-ups).
    mapping(address => uint256) public paidBy;
    mapping(address => uint256) public returnedTo;
    mapping(address => uint256) public startBal;

    constructor(ImdPicksEscrow e, address w) {
        esc = e;
        imd = MockIMD(address(e.IMD()));
        intake = MockIntake(address(e.INTAKE()));
        writer = w;
        for (uint256 i; i < 3; i++) {
            imd.mint(users[i], 1_000e18);
            startBal[users[i]] = imd.balanceOf(users[i]);
        }
        rr = new ImdPicksRefundReserve(address(e));
        imd.mint(address(this), 1_000e18);
    }

    uint256 public paidTotal; // V9: sum of tier prices of all orders
    uint256 public burnExpected; // V10: sum of (price - 0.5)/2 over settled orders
    uint256 public w1Expected; // V10: sum of (price - 0.5)/4 over settled orders

    function _price(uint256 n) internal pure returns (uint256) {
        return n >= 10 ? 2e18 : n >= 5 ? 15e17 : 1e18;
    }

    function users_(uint256 i) external view returns (address) {
        return users[i];
    }

    function fundReserve(uint256 amt) external {
        amt = bound(amt, 1, 3e18);
        imd.approve(address(rr), amt);
        rr.fund(amt);
        reserveFunded += amt;
        calls++;
    }

    function topUp(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        (ImdPicksRefundReserve.Ineligible why,) = rr.eligibility(id);
        if (why != ImdPicksRefundReserve.Ineligible.None || rr.available() < rr.topUpOf(id)) {
            try rr.topUp(id) {
                assertTrue(false, "ineligible top-up paid");
            } catch {}
            return;
        }
        rr.topUp(id);
        // Launch audit fixes: a top-up never follows a delivered report (on time or late) or a refusal.
        assertTrue(
            o.resultHash == bytes32(0) && o.lateResultHash == bytes32(0) && o.failStatus != 1,
            "top-up for a report or a refusal"
        );
        returnedTo[o.payer] += 5e17; // V10: the Swarm share, any tier
        calls++;
    }

    function count() external view returns (uint256) {
        return orders.length;
    }

    function pay(uint256 u, bytes32 cid, uint8 events) external {
        address who = users[u % 3];
        events = uint8(bound(events, 1, 14));
        if (esc.getOrder(esc.orderIdOf(who, cid)).status != ImdPicksEscrow.Status.None) return;
        vm.startPrank(who);
        imd.approve(address(esc), _price(events));
        (bytes32 orderId,) =
            esc.pay(cid, events, uint40(block.timestamp + 1 hours), _price(events), bytes("{\"events\":[]}"));
        vm.stopPrank();
        paidBy[who] += _price(events);
        paidTotal += _price(events);
        orders.push(orderId);
        calls++;
    }

    function _pick(uint256 i) internal view returns (bool, bytes32, ImdPicksEscrow.Order memory o) {
        if (orders.length == 0) return (false, bytes32(0), o);
        bytes32 id = orders[i % orders.length];
        return (true, id, esc.getOrder(id));
    }

    function deliver(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        (,,, bool done) = ok ? intake.requests(o.requestId) : (address(0), address(0), bytes4(0), true);
        if (!ok || done) return;
        vm.prank(writer);
        intake.complete(
            o.requestId,
            0,
            keccak256(abi.encode(id)),
            "ipfs://r",
            abi.encode(o.requestId, keccak256(abi.encode(id)), "ipfs://r")
        );
        calls++;
    }

    function fail(uint256 i, bool refused) external {
        (bool ok,, ImdPicksEscrow.Order memory o) = _pick(i);
        (,,, bool done) = ok ? intake.requests(o.requestId) : (address(0), address(0), bytes4(0), true);
        if (!ok || done) return;
        uint8 s = refused ? 1 : 2;
        vm.prank(writer);
        intake.complete(
            o.requestId,
            s,
            bytes32(0),
            "",
            abi.encode(o.requestId, uint256(s), bytes32(0), uint16(0), uint16(0), bytes(""))
        );
        calls++;
    }

    /// The verifier rejects an unattested delivery (finding 98720c13: refundable, never topped up).
    function reject(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || o.status != ImdPicksEscrow.Status.Delivered || o.verifiedAt != 0) return;
        vm.prank(esc.VERIFIER());
        esc.rejectDelivery(id, "rejected");
        calls++;
    }

    function settle(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || o.status != ImdPicksEscrow.Status.Delivered) return;
        if (o.verifiedAt == 0) {
            if (block.timestamp > uint256(o.reportedAt) + esc.VERIFY_WINDOW()) return; // refundable instead
            vm.prank(esc.VERIFIER());
            esc.verifyDelivery(id, o.resultHash, keccak256("artifacts"));
        }
        esc.settle(id);
        settled++;
        burnExpected += (uint256(o.price) - 5e17) / 2; // V10: half the remainder
        w1Expected += (uint256(o.price) - 5e17) / 4;
        calls++;
    }

    function refund(uint256 i) external {
        (bool ok, bytes32 id,) = _pick(i);
        if (!ok) return;
        (bool can,) = esc.refundable(id);
        if (!can) return;
        esc.refund(id);
        returnedTo[esc.getOrder(id).payer] += uint256(esc.getOrder(id).price) - 5e17; // V10: price - Swarm share
        calls++;
    }

    function wait(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1, 4 days));
    }

    /// Attacks: each must revert. If one succeeds the handler call reverts loudly via assertTrue.
    function attack(uint256 i, address who) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        vm.assume(who != address(intake));
        vm.prank(who);
        try esc.onResult(o.requestId, bytes32(uint256(1)), "x") {
            assertTrue(false, "non-Intake result accepted");
        } catch {}
        // No order can be charged a second time: there is no re-run entry point at all.
        vm.prank(who);
        (bool reran,) = address(esc).call(abi.encodeWithSignature("retry(bytes32,bytes)", id, bytes("x")));
        assertTrue(!reran, "no retry()");
    }
}

contract ImdPicksEscrowInvariantTest is Fixture {
    Handler internal h;

    function setUp() public override {
        super.setUp();
        h = new Handler(esc, WRITER);
    }

    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(h);
    }

    /// The contract holds exactly what it owes: no IMD is ever stranded or over-spent.
    function invariant_balanceEqualsEscrow() public view {
        assertEq(imd.balanceOf(address(esc)), esc.totalEscrowed(), "balance == escrowed");
    }

    /// Every paid IMD is accounted for exactly once.
    function invariant_conservation() public view {
        assertEq(
            esc.totalPaid(),
            esc.totalSwarmFunded() + esc.totalBurned() + esc.totalWallet1() + esc.totalWallet2() + esc.totalRefunded()
                + esc.totalEscrowed(),
            "paid == swarm + burn + w1 + w2 + refunds + escrow"
        );
        assertEq(esc.totalPaid(), h.paidTotal(), "exactly the tier price per order, never more");
    }

    /// The developer split is exactly 50/50 and the burn is exactly the two rewards together.
    function invariant_split() public view {
        assertEq(esc.totalWallet1(), esc.totalWallet2(), "50/50");
        assertEq(esc.totalBurned(), 2 * esc.totalWallet1(), "burn == w1 + w2");
        assertEq(esc.totalBurned(), h.burnExpected(), "every settled analysis burns exactly half of (price - 0.5 IMD)");
        assertEq(
            esc.totalWallet1(), h.w1Expected(), "every settled analysis pays wallet 1 a quarter of (price - 0.5 IMD)"
        );
        assertEq(esc.totalSwarmFunded(), h.count() * 5e17, "V10: exactly 0.5 IMD to the Swarm per order, every tier");
        assertEq(imd.balanceOf(W1), esc.totalWallet1(), "w1 balance");
        assertEq(imd.balanceOf(W2), esc.totalWallet2(), "w2 balance");
        assertEq(imd.balanceOf(BURN), esc.totalBurned(), "burn balance");
        assertEq(imd.balanceOf(TREASURY), esc.totalSwarmFunded(), "swarm treasury");
    }

    /// The escrow never keeps an allowance open at the Intake.
    /// The full-refund reserve only ever pays refunded payers, exactly 0.5 each, from its own funds.
    function invariant_reserve() public view {
        ImdPicksRefundReserve rr = h.rr();
        assertEq(rr.totalFunded(), h.reserveFunded(), "funded");
        assertEq(rr.available() + rr.totalToppedUp(), rr.totalFunded(), "reserve conserves value");
        assertEq(rr.totalToppedUp(), rr.ordersToppedUp() * 5e17, "V10: exactly 0.5 per top-up");
        assertTrue(rr.totalToppedUp() <= esc.totalRefunded(), "a top-up only follows an escrow refund");
        for (uint256 i; i < 3; i++) {
            address u = h.users_(i);
            assertTrue(h.returnedTo(u) <= h.paidBy(u), "no customer ever gets back more than paid");
            assertEq(imd.balanceOf(u), h.startBal(u) - h.paidBy(u) + h.returnedTo(u), "customer balance reconciles");
        }
    }

    function invariant_noStandingApproval() public view {
        assertEq(imd.allowance(address(esc), address(intake)), 0, "intake allowance");
    }
}
