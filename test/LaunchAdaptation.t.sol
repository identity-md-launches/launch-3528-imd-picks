// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {Fixture} from "./utils/Fixture.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice Tests of every change the launch adaptation made (ADAPTATION.md): the reserve's constructor, the audit
/// fixes (findings f44a20ff, 01d76ce7, 98720c13) and the bound on the one finding left to the requester (6809aab2).
contract LaunchAdaptationTest is Fixture {
    ImdPicksRefundReserve internal rr;
    address internal constant SPONSOR = address(0x5905);
    uint256 internal constant RESERVE = 10e18;

    function setUp() public override {
        super.setUp();
        rr = new ImdPicksRefundReserve(address(esc));
        imd.mint(SPONSOR, RESERVE);
        vm.startPrank(SPONSOR);
        imd.approve(address(rr), RESERVE);
        rr.fund(RESERVE);
        vm.stopPrank();
    }

    function _why(bytes32 orderId) internal view returns (uint256) {
        (ImdPicksRefundReserve.Ineligible why,) = rr.eligibility(orderId);
        return uint256(why);
    }

    function _notEligible(ImdPicksRefundReserve.Ineligible why) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ImdPicksRefundReserve.NotEligible.selector, why);
    }

    // ------------------------------------------------------------ launch: the reserve's constructor

    /// The factory runs constructors where no other contract is in reach: the reserve only stores the address.
    function test_launch_reserveConstructor_makesNoCall_checksOnFirstUse() public {
        ImdPicksRefundReserve r = new ImdPicksRefundReserve(address(0xBEEF)); // no code there: used to revert
        assertEq(address(r.ESCROW()), address(0xBEEF), "stored");
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r.checkEscrow();
        vm.startPrank(SPONSOR);
        imd.mint(SPONSOR, 1e18);
        imd.approve(address(r), 1e18);
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r.fund(1e18);
        vm.stopPrank();
        assertEq(imd.balanceOf(address(r)), 0, "a reserve without its escrow accepts nothing");
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r.topUp(bytes32(uint256(1)));
    }

    function test_launch_reserveConstructor_zeroEscrow_reverts() public {
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        new ImdPicksRefundReserve(address(0));
    }

    /// A contract with code that is not the escrow is refused on first use, and so is a direct donation's payout.
    function test_launch_reserve_wrongContract_refusedOnFundAndTopUp() public {
        ImdPicksRefundReserve r = new ImdPicksRefundReserve(address(imd)); // has code, but is not the escrow
        imd.mint(address(r), 1e18); // a direct transfer cannot be stopped; it can never be paid out
        vm.expectRevert();
        r.checkEscrow();
        vm.expectRevert();
        r.topUp(bytes32(uint256(1)));
        vm.startPrank(SPONSOR);
        imd.mint(SPONSOR, 1e18);
        imd.approve(address(r), 1e18);
        vm.expectRevert();
        r.fund(1e18);
        vm.stopPrank();
        assertEq(imd.balanceOf(SPONSOR), 1e18, "nothing pulled");
    }

    function test_launch_reserve_realEscrow_passesCheck() public view {
        rr.checkEscrow();
        assertEq(address(rr.ESCROW()), address(esc), "escrow");
        assertEq(rr.totalFunded(), RESERVE, "funded through the checked path");
    }

    // ------------------------------------------------------------ finding f44a20ff: outcome after a timeout refund

    /// The audit's scenario: refund (anyone) first, the Swarm's failure second. Recorded; topped up like the control.
    function test_f44a_failureAfterTimeoutRefund_recorded_andToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "order-1");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        vm.prank(BOB);
        esc.refund(orderId);
        uint256 escrowed = esc.totalEscrowed();
        uint256 refunded = esc.totalRefunded();
        _fail(requestId, 2);
        assertTrue(intake.lastDelivered(), "the failure callback ran inside the Intake's stipend");
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(uint256(o.status), 5, "still Refunded");
        assertEq(uint256(o.failStatus), 2, "failure recorded");
        assertEq(uint256(o.reportedAt), block.timestamp, "reportedAt recorded");
        assertEq(o.lateResultHash, bytes32(0), "no report was delivered");
        assertEq(esc.totalEscrowed(), escrowed, "no funds moved");
        assertEq(esc.totalRefunded(), refunded, "no second refund");
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "escrowed remainder refunded once");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);

        assertEq(_why(orderId), 0, "eligible at once, as when the failure lands before the refund");
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "customer made whole: 0.5 escrow + 0.5 reserve");
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.AlreadyToppedUp));
        rr.topUp(orderId);
    }

    /// Control: the same failure one transaction earlier ends in the same place.
    function test_f44a_control_failureBeforeRefund_sameOutcome() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "order-1");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        _fail(requestId, 2);
        vm.prank(BOB);
        esc.refund(orderId);
        assertEq(uint256(esc.getOrder(orderId).failStatus), 2, "failure recorded");
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "customer made whole");
    }

    /// A refusal (status 1) reported after the refund is recorded as a refusal: never topped up, as before it.
    function test_f44a_refusalAfterTimeoutRefund_recorded_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "refused-late");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        esc.refund(orderId);
        _fail(requestId, 1);
        assertEq(uint256(esc.getOrder(orderId).failStatus), 1, "refusal recorded");
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.Refused));
        rr.topUp(orderId);
        assertEq(rr.available(), RESERVE, "reserve untouched");
    }

    /// A status-0 completion without a hash, or without a URI, after the refund is a failure (3), not a late report.
    function test_f44a_emptyResultAfterTimeoutRefund_isFailure_toppedUp() public {
        (bytes32 a, bytes32 ra) = _pay(ALICE, "no-hash");
        (bytes32 b, bytes32 rb) = _pay(BOB, "no-uri");
        vm.warp(uint256(esc.getOrder(a).deliverBy) + 1);
        esc.refund(a);
        esc.refund(b);
        uint256 late = esc.lateReports();
        vm.startPrank(WRITER);
        intake.complete(ra, 0, bytes32(0), "ipfs://x", abi.encode(ra, bytes32(0), "ipfs://x"));
        intake.complete(rb, 0, keccak256("r"), "", abi.encode(rb, keccak256("r"), ""));
        vm.stopPrank();
        assertEq(uint256(esc.getOrder(a).failStatus), 3, "no hash: unverifiable artifact");
        assertEq(uint256(esc.getOrder(b).failStatus), 3, "no URI: unverifiable artifact");
        assertEq(esc.getOrder(b).lateResultHash, bytes32(0), "not a late report");
        assertEq(esc.lateReports(), late, "not counted as a late report");
        rr.topUp(a);
        rr.topUp(b);
        assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
        assertEq(imd.balanceOf(BOB), 100e18, "made whole");
    }

    /// Unchanged: a real report after the refund is still a late report, and only one outcome is ever recorded.
    function test_f44a_reportAfterTimeoutRefund_stillLate_secondOutcomeIgnored() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "slow");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        esc.refund(orderId);
        _deliver(requestId);
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(o.lateResultHash, keccak256("report"), "late report recorded");
        assertEq(uint256(o.failStatus), 0, "not a failure");
        // A forged second callback from the Intake's address cannot rewrite the recorded outcome.
        vm.prank(address(intake));
        esc.onFailure(requestId, 2, "x", 0, 0, "");
        assertEq(uint256(esc.getOrder(orderId).failStatus), 0, "recorded outcome is final");
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.LateReport));
        rr.topUp(orderId);
    }

    /// A failure callback never touches an order that failed, settled or was refunded for another cause.
    function test_f44a_failureCallback_onlyRecordsTimeoutRefunds() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "rejected");
        _deliverUnverified(requestId);
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "hash-mismatch");
        esc.refund(orderId);
        vm.prank(address(intake));
        esc.onFailure(requestId, 1, "x", 0, 0, "");
        assertEq(uint256(esc.getOrder(orderId).failStatus), 3, "unchanged");
        vm.prank(BOB);
        vm.expectRevert(ImdPicksEscrow.NotIntake.selector);
        esc.onFailure(requestId, 2, "x", 0, 0, "");
    }

    /// Left as it was (ADAPTATION.md): the Intake completes a failure WITHOUT a callback. The escrow cannot see it,
    /// and the reserve cannot tell it from a starved result callback, so it still refuses.
    function test_f44a_failureWithoutCallback_stillRefused() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "silent");
        vm.prank(WRITER);
        intake.complete(requestId, 2, bytes32(0), "", "");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        esc.refund(orderId);
        vm.warp(uint256(esc.getOrder(orderId).submittedAt) + 4 days); // past the outer bound + TOPUP_GRACE (finding 13f34e47)
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.IntakeCompleted));
        rr.topUp(orderId);
    }

    // ------------------------------------------------------------ finding 01d76ce7: the delivery-window floor

    function _floor(uint256 n) internal pure returns (uint256) {
        return n >= 8 ? 40 minutes : n >= 4 ? 25 minutes : 15 minutes;
    }

    function test_01d7_floorConstants() public {
        assertEq(esc.MIN_DELIVERY_WINDOW(), 10 minutes, "absolute bound kept for the SDK's deployment check");
        assertEq(esc.MIN_DELIVERY_WINDOW_SMALL(), 15 minutes, "1-3 events");
        assertEq(esc.MIN_DELIVERY_WINDOW_MEDIUM(), 25 minutes, "4-7 events");
        assertEq(esc.MIN_DELIVERY_WINDOW_LARGE(), 40 minutes, "8-14 events");
        for (uint256 n = 1; n <= 14; n++) {
            assertEq(esc.minDeliveryWindowFor(n), _floor(n), "floor by size band");
            assertTrue(
                esc.minDeliveryWindowFor(n) > esc.MIN_DELIVERY_WINDOW(), "every floor is above the old 10 minutes"
            );
        }
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, uint256(0)));
        esc.minDeliveryWindowFor(0);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, uint256(15)));
        esc.minDeliveryWindowFor(15);
    }

    /// The audit's scenario: 14 events with a 10-minute deadline. It now reverts and charges nothing.
    function test_01d7_tenMinuteDeadline_fourteenEvents_reverts_noCharge() public {
        uint40 by = uint40(block.timestamp + 600);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 2e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(by)));
        esc.pay("x", 14, by, 2e18, BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "nothing charged");
        assertEq(esc.totalPaid(), 0, "no order");
    }

    /// Every event count: one second under the floor reverts, the floor itself is accepted (inclusive).
    function test_01d7_everyEventCount_floorIsExact() public {
        for (uint256 n = 1; n <= 14; n++) {
            uint40 short_ = uint40(block.timestamp + _floor(n) - 1);
            vm.startPrank(ALICE);
            imd.approve(address(esc), _p(n));
            vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(short_)));
            esc.pay(bytes32(n), uint8(n), short_, _p(n), BODY);
            (bytes32 orderId,) = esc.pay(bytes32(n), uint8(n), short_ + 1, _p(n), BODY);
            vm.stopPrank();
            assertEq(uint256(esc.getOrder(orderId).deliverBy), block.timestamp + _floor(n), "deadline stored");
        }
    }

    /// The deadlines the site computes (lead target minus its 2-minute margin: 18 / 28 / 43 minutes) are accepted.
    function test_01d7_siteDeadlines_accepted() public {
        uint8[6] memory sizes = [1, 3, 4, 7, 8, 14];
        uint8[6] memory minutes_ = [18, 18, 28, 28, 43, 43];
        for (uint256 i; i < sizes.length; i++) {
            vm.startPrank(BOB);
            imd.approve(address(esc), _p(sizes[i]));
            esc.pay(bytes32(i + 1), sizes[i], uint40(block.timestamp + uint256(minutes_[i]) * 60), _p(sizes[i]), BODY);
            vm.stopPrank();
        }
        assertEq(esc.ordersByTier(1) + esc.ordersByTier(2) + esc.ordersByTier(3), 6, "all six paid");
    }

    function testFuzz_01d7_window(uint8 n, uint32 dt) public {
        n = uint8(bound(n, 1, 14));
        uint256 window = bound(dt, 0, 4 days);
        uint40 by = uint40(block.timestamp + window);
        bool ok = window >= _floor(n) && window <= 3 days;
        vm.startPrank(ALICE);
        imd.approve(address(esc), _p(n));
        if (!ok) vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(by)));
        esc.pay("w", n, by, _p(n), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), ok ? 100e18 - _p(n) : 100e18, "charged only inside the window");
    }

    // ------------------------------------------------------------ finding 98720c13: delivered reports and the reserve

    function test_9872_enumValuesStable() public pure {
        assertEq(uint256(ImdPicksRefundReserve.Ineligible.IntakeCompleted), 6, "existing values unchanged");
        assertEq(uint256(ImdPicksRefundReserve.Ineligible.ReportDelivered), 7, "appended");
    }

    /// The audit's scenario: delivered on time, rejected by the verifier, refunded. No top-up; the payer paid 0.5 IMD.
    function test_9872_rejectedDelivery_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "y");
        _deliverUnverified(requestId);
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "report-schema-invalid");
        esc.refund(orderId);
        assertEq(uint256(esc.getOrder(orderId).failStatus), 3, "escrow record unchanged");
        assertEq(_why(orderId), 7, "report delivered");
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.ReportDelivered));
        rr.topUp(orderId);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.ReportDelivered));
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "net cost 0.5 IMD: the Swarm share");
        assertEq(rr.available(), RESERVE, "reserve untouched");
    }

    /// The variant without the verifier acting: an on-time delivery left unattested for the whole verify window.
    function test_9872_unattestedDelivery_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "u");
        _deliverUnverified(requestId);
        vm.warp(block.timestamp + 6 hours + 1);
        esc.refund(orderId);
        assertEq(uint256(esc.getOrder(orderId).failStatus), 3, "escrow record unchanged");
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.ReportDelivered));
        rr.topUp(orderId);
        assertEq(rr.available(), RESERVE, "reserve untouched");
    }

    /// Twenty repetitions used to empty a 10 IMD reserve into the Swarm treasury; now none of them is paid.
    function test_9872_repeatedRejections_cannotDrainReserve() public {
        for (uint256 i; i < 20; i++) {
            (bytes32 orderId, bytes32 requestId) = _pay(ALICE, bytes32(i + 1));
            _deliverUnverified(requestId);
            vm.prank(VERIFIER);
            esc.rejectDelivery(orderId, "report-schema-invalid");
            esc.refund(orderId);
            (bool paid,) = address(rr).call(abi.encodeCall(ImdPicksRefundReserve.topUp, (orderId)));
            assertTrue(!paid, "no top-up for a delivered report");
        }
        assertEq(rr.available(), RESERVE, "reserve intact");
        assertEq(imd.balanceOf(ALICE), 100e18 - 20 * 5e17, "each attempt cost the payer the Swarm share");
    }

    /// Still eligible: outcomes with no report at all (Swarm failure, empty result from the Intake).
    function test_9872_noReportOutcomes_stillToppedUp() public {
        (bytes32 a, bytes32 ra) = _pay(ALICE, "failed");
        _fail(ra, 2);
        esc.refund(a);
        (bytes32 b, bytes32 rb) = _pay(BOB, "empty");
        vm.prank(WRITER);
        intake.complete(rb, 0, bytes32(0), "", abi.encode(rb, bytes32(0), ""));
        esc.refund(b);
        assertEq(uint256(esc.getOrder(b).failStatus), 3, "empty result");
        rr.topUp(a);
        rr.topUp(b);
        assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
        assertEq(imd.balanceOf(BOB), 100e18, "made whole");
    }

    // ------------------------------------------------------------ finding 6809aab2: declared event count (not changed)

    function _fourteenEventBody() internal pure returns (bytes memory body) {
        body = bytes('{"objective":"IMD PICKS analysis","events":[');
        for (uint256 i = 1; i <= 14; i++) {
            body = bytes.concat(
                body, i == 1 ? bytes("") : bytes(","), bytes('{"l":"'), bytes(vm.toString(i)), bytes('"}')
            );
        }
        body = bytes.concat(body, bytes("]}"));
    }

    /// The contract still prices by the declared count (it cannot read JSON; see ADAPTATION.md). What the adaptation
    /// guarantees: an understated order that the verifier rejects costs the payer the full 0.5 IMD Swarm share, the
    /// Intake's own public price for that job, and the reserve never returns it.
    function test_6809_understatedCount_rejected_costsSwarmShare_reserveRefuses() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        (bytes32 orderId, bytes32 requestId) =
            esc.pay("y", 1, uint40(block.timestamp + 1 hours), 1e18, _fourteenEventBody());
        vm.stopPrank();
        assertEq(uint256(esc.getOrder(orderId).price), 1e18, "priced by the declared count (unchanged)");
        _deliverUnverified(requestId);
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "report-schema-invalid"); // what the indexer sends for a count mismatch
        esc.refund(orderId);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.ReportDelivered));
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18 - 5e17, "the payer is out exactly the Swarm share");
        assertEq(imd.balanceOf(TREASURY), 5e17, "which the Swarm treasury received");
        assertEq(rr.available(), RESERVE, "and the reserve did not refund");
    }

    // ------------------------------------------------------------ revision finding 13f34e47: the top-up grace

    function _payShort(bytes32 cid) internal returns (bytes32 orderId, bytes32 requestId, uint256 t0) {
        t0 = block.timestamp;
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        (orderId, requestId) = esc.pay(cid, 1, uint40(t0 + 15 minutes), 1e18, BODY);
        vm.stopPrank();
    }

    /// The reviewer's sequence: a 15-minute deadline, timeout refund, then a report a day later. The reserve no
    /// longer pays before the escrow's outer bound (3 days) + TOPUP_GRACE, so the late report is recorded first.
    function test_13f3_shortDeadline_lateReportAfterOneDay_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId, uint256 t0) = _payShort("short");
        vm.warp(t0 + 901);
        esc.refund(orderId);
        vm.warp(t0 + 901 + 1 days);
        assertEq(_why(orderId), uint256(ImdPicksRefundReserve.Ineligible.GracePending), "was None before the fix");
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(t0 + 901 + 1 days + 60);
        _deliverUnverified(requestId);
        assertEq(esc.getOrder(orderId).lateResultHash, keccak256("report"), "late report recorded");
        vm.warp(t0 + 30 days);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.LateReport));
        rr.topUp(orderId);
        assertEq(rr.available(), RESERVE, "reserve untouched");
        assertTrue(!rr.toppedUp(orderId), "not topped up");
    }

    /// Same for a refusal landing after the timeout refund: it is recorded before any top-up can run.
    function test_13f3_shortDeadline_lateRefusal_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId, uint256 t0) = _payShort("refuse");
        vm.warp(t0 + 901);
        esc.refund(orderId);
        vm.warp(t0 + 2 days);
        _fail(requestId, 1);
        vm.warp(t0 + 30 days);
        (ImdPicksRefundReserve.Ineligible why,) = rr.eligibility(orderId);
        assertTrue(why != ImdPicksRefundReserve.Ineligible.None, "a refused order is never topped up");
        vm.expectRevert();
        rr.topUp(orderId);
        assertEq(rr.available(), RESERVE, "reserve untouched");
    }

    /// A silent no-report order is still made whole, exactly at submittedAt + MAX_DELIVERY_WINDOW + TOPUP_GRACE.
    function test_13f3_silentOrder_toppedUpAtOuterBoundPlusGrace() public {
        (bytes32 orderId,, uint256 t0) = _payShort("silent2");
        vm.warp(t0 + 901);
        esc.refund(orderId);
        vm.warp(t0 + 4 days - 1);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(t0 + 4 days);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "payer made whole");
    }

    /// A refund called long after the outer bound still waits TOPUP_GRACE from the refund itself.
    function test_13f3_lateRefundCall_graceCountsFromRefund() public {
        (bytes32 orderId,, uint256 t0) = _payShort("lateRefund");
        vm.warp(t0 + 10 days);
        esc.refund(orderId);
        vm.warp(t0 + 11 days - 1);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(t0 + 11 days);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "payer made whole");
    }

    function testFuzz_13f3_noTopUpBeforeOuterBound(uint256 deadline, uint256 refundAt, uint256 at) public {
        uint256 t0 = block.timestamp;
        deadline = bound(deadline, 15 minutes, 3 days);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        (bytes32 orderId,) = esc.pay("fz", 1, uint40(t0 + deadline), 1e18, BODY);
        vm.stopPrank();
        refundAt = bound(refundAt, deadline + 1, 8 days);
        vm.warp(t0 + refundAt);
        esc.refund(orderId);
        uint256 earliest = (refundAt > 3 days ? refundAt : 3 days) + 1 days;
        at = bound(at, refundAt, 12 days);
        vm.warp(t0 + at);
        assertEq(
            _why(orderId),
            at < earliest
                ? uint256(ImdPicksRefundReserve.Ineligible.GracePending)
                : uint256(ImdPicksRefundReserve.Ineligible.None),
            "grace from max(refund, outer bound)"
        );
    }

    // ------------------------------------------------------------ revision finding 55cc31e8: checkEscrow scope

    /// The reviewer's look-alike (right token, version, share and prices; everything to one payer) is refused.
    function test_55cc_lookAlike_wrongSplit_refused() public {
        FakeEscrow fake = new FakeEscrow(0, VERIFIER);
        ImdPicksRefundReserve r2 = new ImdPicksRefundReserve(address(fake));
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r2.checkEscrow();
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r2.topUp(keccak256("any"));
    }

    function test_55cc_lookAlike_eachFieldChecked() public {
        assertEq(rr.VERIFIER(), VERIFIER, "brief verifier");
        rr.checkEscrow(); // the real escrow passes
        new ImdPicksRefundReserve(address(new FakeEscrow(1, VERIFIER))).checkEscrow(); // a faithful copy passes
        for (uint256 m = 2; m <= 8; m++) {
            ImdPicksRefundReserve r2 = new ImdPicksRefundReserve(address(new FakeEscrow(m, VERIFIER)));
            vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
            r2.checkEscrow();
        }
        ImdPicksRefundReserve r3 = new ImdPicksRefundReserve(address(new FakeEscrow(1, address(0x7E21F1E2))));
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r3.checkEscrow();
        // A real escrow with another verifier is refused too.
        ImdPicksRefundReserve r4 = new ImdPicksRefundReserve(address(new ImdPicksEscrow(address(0x7E21F1E2))));
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        r4.checkEscrow();
    }
}

/// @dev Look-alike escrow for finding 55cc31e8. mode 0: the reviewer's fake (split all to Swarm share + wallet 2);
/// 1: faithful; 2..8: one of WALLET_1, WALLET_2, BURN, INTAKE, SWARM_TREASURY, MAX_DELIVERY_WINDOW, split differs.
contract FakeEscrow {
    uint256 internal immutable mode;
    address public immutable VERIFIER;

    constructor(uint256 m, address v) {
        mode = m;
        VERIFIER = v;
    }

    function IMD() external pure returns (address) {
        return 0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7;
    }

    function ENGINE_VERSION() external pure returns (uint256) {
        return 10;
    }

    function SWARM_SHARE() external pure returns (uint256) {
        return 5e17;
    }

    function priceFor(uint256 n) external pure returns (uint256) {
        return n >= 10 ? 2e18 : n >= 5 ? 15e17 : 1e18;
    }

    function WALLET_1() external view returns (address) {
        return mode == 2 ? address(0xBEEF) : 0x83027AD9d0D5374335086c539dADD1db983441B0;
    }

    function WALLET_2() external view returns (address) {
        return mode == 3 ? address(0xBEEF) : 0xA02c46e76283677Ca4cB7cf152474477C0f40A88;
    }

    function BURN() external view returns (address) {
        return mode == 4 ? address(0xBEEF) : 0x000000000000000000000000000000000000dEaD;
    }

    function INTAKE() external view returns (address) {
        return mode == 5 ? address(this) : 0xa43e6F75ee006411F79Ac1C84120606C2330DE82;
    }

    function SWARM_TREASURY() external view returns (address) {
        return mode == 6 ? address(0xBEEF) : 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc;
    }

    function MAX_DELIVERY_WINDOW() external view returns (uint256) {
        return mode == 7 ? 15 minutes : 3 days;
    }

    function splitOf(uint256 price) external view returns (uint256, uint256, uint256, uint256) {
        if (mode == 0) return (5e17, 0, 0, price - 5e17);
        uint256 rest = price - 5e17;
        if (mode == 8) return (5e17, rest / 2, rest / 2, 0);
        return (5e17, rest / 2, rest / 4, rest - rest / 2 - rest / 4);
    }
}

/// @notice The launch factory's deployment, rehearsed: both contracts created with CREATE2 in ONE call, on a chain
/// where the IMD token and the Intake do not exist, with the constructor arguments the launch uses.
contract LaunchFactoryRehearsal {
    function deployAll(bytes[] memory codes, bytes32[] memory salts) external returns (address[] memory deployed) {
        deployed = new address[](codes.length);
        for (uint256 i; i < codes.length; ++i) {
            bytes memory code = codes[i];
            bytes32 salt = salts[i];
            address created;
            assembly ("memory-safe") {
                created := create2(0, add(code, 32), mload(code), salt)
            }
            require(created != address(0) && created.code.length > 0, "constructor failed");
            deployed[i] = created;
        }
    }

    function predict(bytes memory code, bytes32 salt) external view returns (address) {
        return
            address(uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), address(this), salt, keccak256(code))))));
    }
}

contract LaunchRehearsalTest is Base {
    /// The brief's immutable verifier (a static constructor argument of the launch, never $owner).
    address internal constant BRIEF_VERIFIER = 0x3322E6DD06Ade8377F1f1BCb766f6133d7b64D69;

    function _codes(LaunchFactoryRehearsal f)
        internal
        view
        returns (bytes memory escrowCode, bytes memory reserveCode, address escrowAt)
    {
        escrowCode = bytes.concat(type(ImdPicksEscrow).creationCode, abi.encode(BRIEF_VERIFIER));
        escrowAt = f.predict(escrowCode, "escrow");
        reserveCode = bytes.concat(type(ImdPicksRefundReserve).creationCode, abi.encode(escrowAt));
    }

    function _deploy(bool reserveFirst)
        internal
        returns (ImdPicksEscrow e, ImdPicksRefundReserve r, LaunchFactoryRehearsal f)
    {
        f = new LaunchFactoryRehearsal();
        (bytes memory escrowCode, bytes memory reserveCode,) = _codes(f);
        bytes[] memory codes = new bytes[](2);
        bytes32[] memory salts = new bytes32[](2);
        (codes[0], codes[1]) = reserveFirst ? (reserveCode, escrowCode) : (escrowCode, reserveCode);
        (salts[0], salts[1]) =
            reserveFirst ? (bytes32("reserve"), bytes32("escrow")) : (bytes32("escrow"), bytes32("reserve"));
        address[] memory d = f.deployAll(codes, salts);
        e = ImdPicksEscrow(reserveFirst ? d[1] : d[0]);
        r = ImdPicksRefundReserve(reserveFirst ? d[0] : d[1]);
    }

    function test_launch_bothContracts_deployInOneCall_onAnEmptyChain() public {
        assertEq(address(0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7).code.length, 0, "no IMD token on this chain");
        assertEq(address(0xa43e6F75ee006411F79Ac1C84120606C2330DE82).code.length, 0, "no Intake on this chain");
        (ImdPicksEscrow e, ImdPicksRefundReserve r, LaunchFactoryRehearsal f) = _deploy(false);
        assertEq(e.VERIFIER(), BRIEF_VERIFIER, "immutable verifier from the brief");
        assertTrue(e.VERIFIER() != address(f) && e.VERIFIER() != address(this), "never the factory or the deployer");
        assertEq(address(r.ESCROW()), address(e), "reserve bound to the escrow of the same launch");
        r.checkEscrow(); // the escrow's own constants need neither the token nor the Intake
        assertEq(e.WALLET_1(), 0x83027AD9d0D5374335086c539dADD1db983441B0, "developer wallet 1");
        assertEq(e.WALLET_2(), 0xA02c46e76283677Ca4cB7cf152474477C0f40A88, "developer wallet 2");
        assertEq(address(e.IMD()), 0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7, "IMD token");
        assertEq(e.totalPaid() + e.totalEscrowed() + r.totalFunded(), 0, "fresh: nothing paid, nothing funded");
    }

    /// Neither constructor depends on the other contract existing: the reserve also deploys before its escrow.
    function test_launch_constructorsAreOrderIndependent() public {
        (ImdPicksEscrow e, ImdPicksRefundReserve r,) = _deploy(true);
        assertEq(address(r.ESCROW()), address(e), "bound to the predicted escrow address");
        r.checkEscrow();
    }

    /// No owner, admin, pause, mint or upgrade entry point exists on either contract.
    function test_launch_noOwnerOrAdminSurface() public {
        (ImdPicksEscrow e, ImdPicksRefundReserve r,) = _deploy(false);
        string[10] memory sigs = [
            "owner()",
            "admin()",
            "pause()",
            "paused()",
            "transferOwnership(address)",
            "upgradeTo(address)",
            "implementation()",
            "mint(address,uint256)",
            "setVerifier(address)",
            "withdraw(uint256)"
        ];
        for (uint256 i; i < sigs.length; i++) {
            bytes memory data = abi.encodeWithSelector(bytes4(keccak256(bytes(sigs[i]))), address(this), uint256(1));
            (bool a,) = address(e).call(data);
            (bool b,) = address(r).call(data);
            assertTrue(!a && !b, sigs[i]);
        }
    }

    /// The launch floor's own scan: runtime within EIP-170 and no reachable DELEGATECALL, CALLCODE or SELFDESTRUCT.
    function test_launch_runtimeSize_andNoForbiddenOpcodes() public {
        (ImdPicksEscrow e, ImdPicksRefundReserve r,) = _deploy(false);
        _scan(address(e).code);
        _scan(address(r).code);
    }

    function _scan(bytes memory code) internal pure {
        assertTrue(code.length > 0 && code.length <= 24_576, "runtime size");
        bool reachable = true;
        for (uint256 j; j < code.length; ++j) {
            uint8 op = uint8(code[j]);
            if (op == 0x5b) reachable = true;
            if (op >= 0x60 && op <= 0x7f) {
                j += op - 0x5f;
                continue;
            }
            if (reachable) assertTrue(op != 0xf4 && op != 0xf2 && op != 0xff, "forbidden opcode");
            if (op == 0x00 || op == 0x56 || op == 0xf3 || op == 0xfd || op == 0xfe || op == 0xff) reachable = false;
        }
    }
}
