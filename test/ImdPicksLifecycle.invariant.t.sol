// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {Fixture} from "./utils/Fixture.sol";
import {MockIMD, MockIntake} from "./utils/Mocks.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice A second, per-order invariant harness over the escrow and the reserve together. Unlike the first
/// harness it varies each order's deadline over its whole allowed range, delivers late, delivers unverifiable
/// artifacts, fails with and without the failure hook, reports outcomes after timeout refunds, donates IMD to
/// both contracts, and tries every wrong-state settle/refund/top-up (each must revert and move nothing).
contract LifecycleHandler is Base {
    ImdPicksEscrow internal esc;
    ImdPicksRefundReserve public rr;
    MockIMD internal imd;
    MockIntake internal intake;
    address internal writer;
    address internal verifier;
    address internal constant DONOR = address(0xD0D0);
    address[4] internal actors = [address(0xA11CE), address(0xB0B), address(0xC4A2), address(0xD4E)];

    bytes32[] public orders;
    mapping(bytes32 => uint256) public returnedOf; // escrow refund + top-up paid for the order
    mapping(bytes32 => uint8) public finalStatusOf; // status seen right after settle/refund (0 = open)
    mapping(address => uint256) public start;
    mapping(address => uint256) public paidBy;
    mapping(address => uint256) public returnedTo;
    uint256 public donatedEscrow;
    uint256 public donatedReserve;
    uint256 public reserveFunded;
    uint256 public finalized;
    uint256 public wrongStateTries;
    uint256 public graceTopUps;

    constructor(ImdPicksEscrow e, ImdPicksRefundReserve r, address w, address v) {
        esc = e;
        rr = r;
        imd = MockIMD(address(e.IMD()));
        intake = MockIntake(address(e.INTAKE()));
        writer = w;
        verifier = v;
        for (uint256 i; i < actors.length; i++) {
            imd.mint(actors[i], 500e18);
            start[actors[i]] = imd.balanceOf(actors[i]);
        }
        imd.mint(DONOR, 1_000e18);
    }

    function _price(uint256 n) internal pure returns (uint256) {
        return n >= 10 ? 2e18 : n >= 5 ? 15e17 : 1e18;
    }

    function count() external view returns (uint256) {
        return orders.length;
    }

    function actor(uint256 i) external view returns (address) {
        return actors[i];
    }

    function actorCount() external view returns (uint256) {
        return actors.length;
    }

    function _pick(uint256 i) internal view returns (bool, bytes32 id, ImdPicksEscrow.Order memory o) {
        if (orders.length == 0) return (false, id, o);
        id = orders[i % orders.length];
        o = esc.getOrder(id);
        return (true, id, o);
    }

    function _completed(bytes32 requestId) internal view returns (bool done) {
        (,,, done) = intake.requests(requestId);
    }

    // ------------------------------------------------------------ customer

    function pay(uint256 u, uint256 cidSeed, uint8 events, uint256 window) external {
        address who = actors[u % actors.length];
        uint8 n = uint8(bound(events, 1, 14));
        bytes32 cid = bytes32(cidSeed % 64); // small space: repeats exercise the duplicate check
        uint256 lo = esc.minDeliveryWindowFor(n);
        uint40 deliverBy = uint40(block.timestamp + bound(window, lo, 3 days));
        bytes32 orderId = esc.orderIdOf(who, cid);
        vm.startPrank(who);
        imd.approve(address(esc), _price(n));
        if (esc.getOrder(orderId).status != ImdPicksEscrow.Status.None) {
            uint256 bal = imd.balanceOf(who);
            try esc.pay(cid, n, deliverBy, _price(n), bytes("{}")) {
                revert("duplicate order paid");
            } catch {}
            assertEq(imd.balanceOf(who), bal, "duplicate attempt charged");
            imd.approve(address(esc), 0);
            vm.stopPrank();
            wrongStateTries++;
            return;
        }
        esc.pay(cid, n, deliverBy, _price(n), bytes("{}"));
        vm.stopPrank();
        paidBy[who] += _price(n);
        orders.push(orderId);
    }

    // ------------------------------------------------------------ Swarm writer

    /// kind 0: a normal report; 1: no URI; 2: zero result hash. Late or on time depending on the clock.
    function deliver(uint256 i, uint8 kind) external {
        (bool ok,, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || _completed(o.requestId)) return;
        kind = kind % 3;
        bytes32 h = kind == 2 ? bytes32(0) : keccak256(abi.encode(o.requestId));
        string memory uri = kind == 1 ? "" : "ipfs://r";
        vm.prank(writer);
        intake.complete(o.requestId, 0, h, uri, abi.encode(o.requestId, h, uri));
    }

    /// status 1 refused, 2 failed, 3..255 other failures; `hook` false sends no args (the Intake skips the callback).
    function fail(uint256 i, uint8 status, bool hook) external {
        (bool ok,, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || _completed(o.requestId)) return;
        uint8 s = uint8(bound(status, 1, 255));
        bytes memory args =
            hook ? abi.encode(o.requestId, uint256(s), bytes32("r"), uint16(0), uint16(0), bytes("")) : bytes("");
        vm.prank(writer);
        intake.complete(o.requestId, s, bytes32(0), "", args);
    }

    // ------------------------------------------------------------ verifier

    function verify(uint256 i, bool honest) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        bool can = o.status == ImdPicksEscrow.Status.Delivered && o.verifiedAt == 0
            && block.timestamp <= uint256(o.reportedAt) + esc.VERIFY_WINDOW();
        bytes32 h = honest ? o.resultHash : keccak256("wrong");
        vm.prank(verifier);
        try esc.verifyDelivery(id, h, keccak256("artifacts")) {
            assertTrue(can && honest, "attestation accepted where it must not be");
        } catch {
            assertTrue(!(can && honest), "valid attestation refused");
        }
    }

    function reject(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        bool can = o.status == ImdPicksEscrow.Status.Delivered && o.verifiedAt == 0;
        vm.prank(verifier);
        try esc.rejectDelivery(id, "x") {
            assertTrue(can, "rejection accepted in a wrong state");
        } catch {
            assertTrue(!can, "valid rejection refused");
        }
    }

    // ------------------------------------------------------------ keepers (anyone)

    function settle(uint256 i, uint256 c) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        bool can = o.status == ImdPicksEscrow.Status.Delivered && o.verifiedAt != 0;
        address caller = actors[c % actors.length];
        uint256 callerBal = imd.balanceOf(caller);
        uint256 escBal = imd.balanceOf(address(esc));
        vm.prank(caller);
        try esc.settle(id) {
            assertTrue(can, "settle in a wrong state");
            assertEq(
                escBal - imd.balanceOf(address(esc)), uint256(o.price) - 5e17, "settle releases exactly the escrow"
            );
            finalStatusOf[id] = uint8(ImdPicksEscrow.Status.Settled);
            finalized++;
        } catch {
            assertTrue(!can, "valid settle refused");
            assertEq(imd.balanceOf(address(esc)), escBal, "failed settle moved IMD");
            wrongStateTries++;
        }
        assertEq(imd.balanceOf(caller), callerBal, "settle caller's balance changed");
    }

    function refund(uint256 i, uint256 c) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        (bool can,) = esc.refundable(id);
        address caller = actors[c % actors.length];
        uint256 payerBal = imd.balanceOf(o.payer);
        vm.prank(caller);
        try esc.refund(id) {
            assertTrue(can, "refund in a wrong state");
            uint256 amt = uint256(o.price) - 5e17;
            assertEq(imd.balanceOf(o.payer) - payerBal, amt, "refund pays exactly the escrowed remainder to the payer");
            returnedOf[id] += amt;
            returnedTo[o.payer] += amt;
            finalStatusOf[id] = uint8(ImdPicksEscrow.Status.Refunded);
            finalized++;
        } catch {
            assertTrue(!can, "valid refund refused");
            assertEq(imd.balanceOf(o.payer), payerBal, "failed refund moved IMD");
            wrongStateTries++;
        }
    }

    function topUp(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok) return;
        (ImdPicksRefundReserve.Ineligible why,) = rr.eligibility(id);
        bool can = why == ImdPicksRefundReserve.Ineligible.None && rr.available() >= 5e17;
        uint256 payerBal = imd.balanceOf(o.payer);
        try rr.topUp(id) {
            assertTrue(can, "top-up in a wrong state");
            assertTrue(o.status == ImdPicksEscrow.Status.Refunded, "top-up before the escrow refund");
            assertTrue(
                o.failStatus != 1 && o.resultHash == bytes32(0) && o.lateResultHash == bytes32(0),
                "top-up for a refusal or a report"
            );
            if (o.failStatus == 0) {
                // A no-report timeout refund: independent model of the grace (finding 13f34e47's fix).
                uint256 outer = uint256(o.submittedAt) + 3 days;
                uint256 from = outer > o.finalizedAt ? outer : o.finalizedAt;
                assertTrue(block.timestamp >= from + 1 days, "no-report top-up before max(outer bound, refund) + grace");
                assertTrue(!_completed(o.requestId), "no-report top-up for a request the Intake completed");
                graceTopUps++;
            }
            assertEq(imd.balanceOf(o.payer) - payerBal, 5e17, "top-up is exactly the Swarm share");
            returnedOf[id] += 5e17;
            returnedTo[o.payer] += 5e17;
        } catch {
            assertTrue(!can, "valid top-up refused");
            wrongStateTries++;
        }
    }

    // ------------------------------------------------------------ money in from outside

    function fundReserve(uint256 amt) external {
        amt = bound(amt, 1, 5e18);
        vm.startPrank(DONOR);
        imd.approve(address(rr), amt);
        rr.fund(amt);
        vm.stopPrank();
        reserveFunded += amt;
    }

    function donate(uint256 amt, bool toReserve) external {
        amt = bound(amt, 1, 1e18);
        vm.prank(DONOR);
        imd.transfer(toReserve ? address(rr) : address(esc), amt);
        if (toReserve) donatedReserve += amt;
        else donatedEscrow += amt;
    }

    function wait(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 1, 3 hours));
    }

    function longWait(uint256 s) external {
        vm.warp(block.timestamp + bound(s, 3 hours, 2 days));
    }

    /// Jumps to around the end of a no-report refund's top-up grace (max(submittedAt + 3 days, refund) + 1 day),
    /// up to 2 seconds before or after it, then tries the top-up, so the grace boundary is actually exercised.
    function waitToGraceAndTopUp(uint256 i, uint256 off) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || o.status != ImdPicksEscrow.Status.Refunded || o.failStatus != 0) return;
        uint256 outer = uint256(o.submittedAt) + 3 days;
        uint256 t = (outer > o.finalizedAt ? outer : o.finalizedAt) + 1 days;
        t = t + bound(off, 0, 4) - 2;
        if (t > block.timestamp) vm.warp(t);
        this.topUp(i);
    }

    /// The common happy path in one step, so settlement is reached often: a report, then the verifier's attestation.
    function deliverAndVerify(uint256 i) external {
        (bool ok, bytes32 id, ImdPicksEscrow.Order memory o) = _pick(i);
        if (!ok || _completed(o.requestId)) return;
        bytes32 h = keccak256(abi.encode(o.requestId));
        vm.prank(writer);
        intake.complete(o.requestId, 0, h, "ipfs://r", abi.encode(o.requestId, h, "ipfs://r"));
        o = esc.getOrder(id);
        if (o.status != ImdPicksEscrow.Status.Delivered) return; // late, or refunded before the report
        vm.prank(verifier);
        esc.verifyDelivery(id, h, keccak256("artifacts"));
    }
}

contract ImdPicksLifecycleInvariantTest is Fixture {
    LifecycleHandler internal h;
    ImdPicksRefundReserve internal rr;

    function setUp() public override {
        super.setUp();
        rr = new ImdPicksRefundReserve(address(esc));
        h = new LifecycleHandler(esc, rr, WRITER, VERIFIER);
    }

    function targetContracts() public view returns (address[] memory t) {
        t = new address[](1);
        t[0] = address(h);
    }

    /// The escrow holds exactly what open orders are owed plus outside donations; owed == the sum over open orders.
    /// forge-config: default.invariant.runs = 256
    function invariant_escrowHoldsExactlyOpenOrders() public view {
        uint256 open;
        for (uint256 i; i < h.count(); i++) {
            ImdPicksEscrow.Order memory o = esc.getOrder(h.orders(i));
            open += o.escrow;
        }
        assertEq(esc.totalEscrowed(), open, "totalEscrowed == sum of open escrows");
        assertEq(imd.balanceOf(address(esc)), open + h.donatedEscrow(), "balance == owed + donations");
    }

    /// Every order's state and escrow agree: open orders hold exactly price - 0.5; final orders hold 0, never
    /// reopen, and keep the outcome they were finalized with.
    /// forge-config: default.invariant.runs = 256
    function invariant_perOrderStateMachine() public view {
        uint256 finals;
        for (uint256 i; i < h.count(); i++) {
            bytes32 id = h.orders(i);
            ImdPicksEscrow.Order memory o = esc.getOrder(id);
            uint8 fin = h.finalStatusOf(id);
            assertTrue(o.status != ImdPicksEscrow.Status.None, "a paid order exists");
            assertTrue(o.price == _p(o.events), "price is the tier price of its events");
            if (fin != 0) {
                finals++;
                assertEq(uint256(o.status), fin, "a final order never changes outcome");
                assertEq(o.escrow, 0, "a final order holds nothing");
                assertTrue(o.finalizedAt != 0, "finalizedAt set");
            } else {
                assertTrue(
                    o.status != ImdPicksEscrow.Status.Settled && o.status != ImdPicksEscrow.Status.Refunded,
                    "only settle/refund finalize"
                );
                assertEq(o.escrow, uint256(o.price) - 5e17, "an open order holds exactly its remainder");
            }
            if (o.verifiedAt != 0) {
                assertTrue(
                    o.status == ImdPicksEscrow.Status.Delivered || o.status == ImdPicksEscrow.Status.Settled,
                    "a verified order only settles"
                );
            }
            if (o.status == ImdPicksEscrow.Status.Settled) {
                assertEq(h.returnedOf(id), 0, "a settled order returns nothing to the payer");
                assertTrue(o.reportedAt <= o.deliverBy, "only an on-time report settles");
            }
            assertTrue(h.returnedOf(id) <= o.price, "no order returns more than its price");
        }
        assertEq(finals, esc.ordersSettled() + esc.ordersRefunded(), "settled + refunded == finalized orders");
        assertEq(finals, h.finalized(), "every finalization seen once");
    }

    /// The fixed IMD supply never changes and every wei is somewhere known.
    /// forge-config: default.invariant.runs = 256
    function invariant_supplyConserved() public view {
        uint256 sum = imd.balanceOf(address(esc)) + imd.balanceOf(address(rr)) + imd.balanceOf(TREASURY)
            + imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2) + imd.balanceOf(address(0xD0D0))
            + imd.balanceOf(ALICE) + imd.balanceOf(BOB);
        for (uint256 i; i < h.actorCount(); i++) {
            address a = h.actor(i);
            if (a != ALICE && a != BOB) sum += imd.balanceOf(a);
        }
        assertEq(sum, imd.totalSupply(), "IMD supply conserved");
    }

    /// Each customer's balance is exactly start - paid + returned, and nobody is returned more than they paid.
    /// forge-config: default.invariant.runs = 256
    function invariant_customersReconcile() public view {
        for (uint256 i; i < h.actorCount(); i++) {
            address a = h.actor(i);
            assertTrue(h.returnedTo(a) <= h.paidBy(a), "returned <= paid");
            assertEq(imd.balanceOf(a), h.start(a) - h.paidBy(a) + h.returnedTo(a), "customer balance reconciles");
        }
    }

    /// The reserve spends only what it received, only as 0.5 top-ups.
    /// forge-config: default.invariant.runs = 256
    function invariant_reserveConserves() public view {
        assertEq(rr.totalFunded(), h.reserveFunded(), "funded");
        assertEq(rr.available() + rr.totalToppedUp(), rr.totalFunded() + h.donatedReserve(), "reserve conserves");
        assertEq(rr.totalToppedUp(), rr.ordersToppedUp() * 5e17, "0.5 per top-up");
        assertTrue(rr.ordersToppedUp() <= esc.ordersRefunded(), "a top-up per refunded order at most");
    }

    /// The settled split matches the brief for every tier, cumulatively.
    /// forge-config: default.invariant.runs = 256
    function invariant_splitMatchesBrief() public view {
        uint256 burn;
        uint256 w;
        for (uint256 i; i < h.count(); i++) {
            ImdPicksEscrow.Order memory o = esc.getOrder(h.orders(i));
            if (o.status != ImdPicksEscrow.Status.Settled) continue;
            uint256 p = o.price;
            // The brief's table, written out: 1 IMD -> 0.25/0.125, 1.5 -> 0.5/0.25, 2 -> 0.75/0.375.
            burn += p == 1e18 ? 25e16 : p == 15e17 ? 5e17 : 75e16;
            w += p == 1e18 ? 125e15 : p == 15e17 ? 25e16 : 375e15;
        }
        assertEq(imd.balanceOf(BURN), burn, "burn per brief");
        assertEq(imd.balanceOf(W1), w, "wallet 1 per brief");
        assertEq(imd.balanceOf(W2), w, "wallet 2 per brief");
        assertEq(imd.balanceOf(TREASURY), h.count() * 5e17, "Swarm 0.5 per order");
        assertEq(imd.allowance(address(esc), address(intake)), 0, "no standing allowance");
    }
}
