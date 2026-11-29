// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Fixture} from "./utils/Fixture.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice Failure paths and exact boundaries the earlier suites leave implicit: every second where one outcome
/// hands over to another, every call made twice or in the wrong state, every caller who is not the one the code
/// assumed, and the refund reserve's eligibility edges.
contract ImdPicksAdversarialTest is Fixture {
    ImdPicksRefundReserve internal rr;
    address internal constant MALLORY = address(0xBAD);
    address internal constant FUNDER = address(0xF00D);

    function setUp() public override {
        super.setUp();
        rr = new ImdPicksRefundReserve(address(esc));
        imd.mint(FUNDER, 100e18);
        imd.mint(MALLORY, 100e18);
    }

    function _fund(uint256 amt) internal {
        vm.startPrank(FUNDER);
        imd.approve(address(rr), amt);
        rr.fund(amt);
        vm.stopPrank();
    }

    function _expectWrongStatus(ImdPicksEscrow.Status s) internal {
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, s));
    }

    // ------------------------------------------------------------------ verify window boundary

    /// At exactly reportedAt + VERIFY_WINDOW the verifier may still attest and refund is closed; one second later
    /// attestation is closed and refund is open. The two never overlap.
    function test_verifyWindow_exactBoundary_attestAllowed_refundClosed() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "vw");
        _deliverUnverified(requestId);
        uint256 reportedAt = esc.getOrder(orderId).reportedAt;
        vm.warp(reportedAt + esc.VERIFY_WINDOW());
        (bool ok,) = esc.refundable(orderId);
        assertTrue(!ok, "not refundable at the boundary");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        vm.warp(block.timestamp + 365 days);
        (ok,) = esc.refundable(orderId);
        assertTrue(!ok, "a verified delivery is never refundable, however late settle runs");
        esc.settle(orderId);
        assertEq(_status(orderId), 4, "Settled");
    }

    function test_verifyWindow_onePastBoundary_attestClosed_refundOpen() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "vw1");
        _deliverUnverified(requestId);
        uint256 reportedAt = esc.getOrder(orderId).reportedAt;
        vm.warp(reportedAt + esc.VERIFY_WINDOW() + 1);
        vm.prank(VERIFIER);
        vm.expectRevert(ImdPicksEscrow.VerifyWindowClosed.selector);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        vm.expectRevert(ImdPicksEscrow.NotVerified.selector);
        esc.settle(orderId);
        (bool ok, bool timedOut) = esc.refundable(orderId);
        assertTrue(ok && timedOut, "refundable, timed out");
        uint256 before = imd.balanceOf(ALICE);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE) - before, 5e17, "escrowed remainder back");
        assertEq(esc.getOrder(orderId).failStatus, 3, "unverifiable artifact");
        // The verifier can still reject after the window? No: the order is Refunded.
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Refunded);
        esc.rejectDelivery(orderId, "late");
    }

    /// The verifier may reject after the attest window has closed (only status is checked), which simply makes the
    /// already-refundable order refundable as a failure. Funds still only go to the payer.
    function test_reject_afterVerifyWindow_stillOnlyRefundsPayer() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "rw", 10);
        _deliverUnverified(requestId);
        vm.warp(block.timestamp + esc.VERIFY_WINDOW() + 1);
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "late");
        uint256 before = imd.balanceOf(ALICE);
        vm.prank(MALLORY);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE) - before, 15e17, "tier 3 remainder to the payer");
        assertEq(imd.balanceOf(MALLORY), 100e18, "caller gains nothing");
    }

    // ------------------------------------------------------------------ verifier authority

    function test_verify_reject_byAnyoneButVerifier_revert() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "auth");
        _deliverUnverified(requestId);
        address[5] memory who = [ALICE, MALLORY, WRITER, address(intake), address(esc)];
        for (uint256 i; i < who.length; i++) {
            vm.prank(who[i]);
            vm.expectRevert(ImdPicksEscrow.NotVerifier.selector);
            esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
            vm.prank(who[i]);
            vm.expectRevert(ImdPicksEscrow.NotVerifier.selector);
            esc.rejectDelivery(orderId, "x");
        }
        assertEq(_status(orderId), 2, "still Delivered");
        assertEq(esc.getOrder(orderId).verifiedAt, 0, "not verified");
    }

    function test_verify_badInputs_revert() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "bad");
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Submitted);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Submitted);
        esc.rejectDelivery(orderId, "x");
        _deliverUnverified(requestId);
        vm.prank(VERIFIER);
        vm.expectRevert(ImdPicksEscrow.BadArtifacts.selector);
        esc.verifyDelivery(orderId, keccak256("other report"), keccak256("a"));
        vm.prank(VERIFIER);
        vm.expectRevert(ImdPicksEscrow.BadArtifacts.selector);
        esc.verifyDelivery(orderId, keccak256("report"), bytes32(0));
        vm.prank(VERIFIER);
        vm.expectRevert(ImdPicksEscrow.BadArtifacts.selector);
        esc.verifyDelivery(orderId, bytes32(0), keccak256("a"));
        vm.prank(VERIFIER);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.UnknownOrder.selector, bytes32("nope")));
        esc.verifyDelivery(bytes32("nope"), keccak256("report"), keccak256("a"));
        vm.prank(VERIFIER);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.UnknownOrder.selector, bytes32("nope")));
        esc.rejectDelivery(bytes32("nope"), "x");
    }

    function test_verify_twice_and_rejectAfterVerify_revert() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "twice");
        _deliver(requestId);
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Delivered);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("b"));
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Delivered);
        esc.rejectDelivery(orderId, "changed my mind");
        assertEq(esc.getOrder(orderId).artifactsHash, keccak256("artifacts"), "first attestation kept");
    }

    function test_reject_twice_and_verifyAfterReject_revert() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "rj2");
        _deliverUnverified(requestId);
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "a");
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Failed);
        esc.rejectDelivery(orderId, "b");
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Failed);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        _expectWrongStatus(ImdPicksEscrow.Status.Failed);
        esc.settle(orderId);
    }

    /// The verifier holds no funds and gains nothing from settle or refund: it is an ordinary caller there.
    function test_verifier_cannotRedirectFunds() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "vf", 5);
        _deliver(requestId);
        vm.prank(VERIFIER);
        esc.settle(orderId);
        assertEq(imd.balanceOf(VERIFIER), 0, "verifier receives nothing");
        assertEq(imd.balanceOf(BURN), 5e17, "burn");
        assertEq(imd.balanceOf(W1), 25e16, "w1");
        assertEq(imd.balanceOf(W2), 25e16, "w2");
    }

    // ------------------------------------------------------------------ double calls / wrong state

    function test_settleTwice_refundAfterSettle_revert() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "st2", 14);
        _deliver(requestId);
        esc.settle(orderId);
        _expectWrongStatus(ImdPicksEscrow.Status.Settled);
        esc.settle(orderId);
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.warp(block.timestamp + 10 days);
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        assertEq(imd.balanceOf(address(esc)), 0, "nothing left");
        assertEq(esc.ordersSettled(), 1, "one settlement");
    }

    function test_refundTwice_settleAfterRefund_revert() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "rf2", 9);
        _fail(requestId, 2);
        esc.refund(orderId);
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        _expectWrongStatus(ImdPicksEscrow.Status.Refunded);
        esc.settle(orderId);
        assertEq(esc.totalRefunded(), 1e18, "one refund of 1.0");
        assertEq(esc.ordersRefunded(), 1, "one refund");
    }

    function test_unknownOrder_refund_settle_revert() public {
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.UnknownOrder.selector, bytes32(0)));
        esc.refund(bytes32(0));
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.UnknownOrder.selector, bytes32(0)));
        esc.settle(bytes32(0));
        (bool ok, bool t) = esc.refundable(bytes32(0));
        assertTrue(!ok && !t, "unknown order not refundable");
    }

    function test_lateOrder_neverSettles_refundsOnce() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "late", 5);
        vm.warp(esc.getOrder(orderId).deliverBy + 1);
        _deliverUnverified(requestId); // arrives late: status Late
        assertEq(_status(orderId), 6, "Late");
        vm.prank(VERIFIER);
        _expectWrongStatus(ImdPicksEscrow.Status.Late);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        _expectWrongStatus(ImdPicksEscrow.Status.Late);
        esc.settle(orderId);
        (bool ok, bool timedOut) = esc.refundable(orderId);
        assertTrue(ok && !timedOut, "Late refunds, not as timeout");
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18 - 5e17, "only the Swarm share spent");
        assertEq(esc.lateReports(), 1, "late report counted");
    }

    /// A Submitted order exactly at deliverBy: neither refundable nor late; a report in that second settles.
    function test_deliverBy_exactSecond_reportSettles_refundClosed() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "edge");
        vm.warp(esc.getOrder(orderId).deliverBy);
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        _deliver(requestId);
        assertEq(_status(orderId), 2, "Delivered, not Late");
        esc.settle(orderId);
        assertEq(_status(orderId), 4, "Settled");
    }

    // ------------------------------------------------------------------ pay input edges

    function test_pay_bodyLimits() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 10e18);
        vm.expectRevert(ImdPicksEscrow.EmptyBody.selector);
        esc.pay("e", 1, uint40(block.timestamp + 1 hours), 1e18, "");
        bytes memory big = new bytes(16_385);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BodyTooLong.selector, uint256(16_385)));
        esc.pay("e", 1, uint40(block.timestamp + 1 hours), 1e18, big);
        bytes memory max = new bytes(16_384);
        max[0] = "{";
        (bytes32 orderId,) = esc.pay("e", 1, uint40(block.timestamp + 1 hours), 1e18, max);
        vm.stopPrank();
        assertEq(esc.getOrder(orderId).bodyHash, keccak256(max), "16,384-byte body accepted");
        assertEq(imd.balanceOf(ALICE), 99e18, "one charge");
    }

    function test_pay_deadlineEdges_everyBand() public {
        uint8[3] memory ns = [uint8(3), 4, 8];
        for (uint256 i; i < ns.length; i++) {
            uint256 floor = esc.minDeliveryWindowFor(ns[i]);
            vm.startPrank(ALICE);
            imd.approve(address(esc), _p(ns[i]));
            vm.expectRevert(
                abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(block.timestamp + floor - 1))
            );
            esc.pay(bytes32(i), ns[i], uint40(block.timestamp + floor - 1), _p(ns[i]), BODY);
            vm.expectRevert(
                abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(block.timestamp + 3 days + 1))
            );
            esc.pay(bytes32(i), ns[i], uint40(block.timestamp + 3 days + 1), _p(ns[i]), BODY);
            esc.pay(bytes32(i), ns[i], uint40(block.timestamp + floor), _p(ns[i]), BODY);
            imd.approve(address(esc), _p(ns[i]));
            esc.pay(bytes32(i + 100), ns[i], uint40(block.timestamp + 3 days), _p(ns[i]), BODY);
            vm.stopPrank();
        }
        assertEq(esc.totalPaid(), 2 * (1e18 + 1e18 + 15e17), "six orders at their tier prices");
    }

    /// A payer who approved more than the price, or with an infinite allowance, is charged exactly once; the
    /// leftover allowance cannot be pulled again by anyone (no entry point spends it).
    function test_infiniteAllowance_onlyOneCharge_perOrder() public {
        vm.prank(ALICE);
        imd.approve(address(esc), type(uint256).max);
        vm.prank(ALICE);
        (bytes32 orderId, bytes32 requestId) = esc.pay("inf", 1, uint40(block.timestamp + 1 hours), 1e18, BODY);
        assertEq(imd.balanceOf(ALICE), 99e18, "one charge");
        // Mallory cannot open an order paid by Alice: pay always pulls from msg.sender.
        vm.prank(MALLORY);
        imd.approve(address(esc), 1e18);
        vm.prank(MALLORY);
        esc.pay("inf", 1, uint40(block.timestamp + 1 hours), 1e18, BODY);
        assertEq(imd.balanceOf(ALICE), 99e18, "Alice untouched by Mallory's order");
        _deliver(requestId);
        esc.settle(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18, "settle pulls nothing more");
        vm.prank(ALICE);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.OrderExists.selector, orderId));
        esc.pay("inf", 1, uint40(block.timestamp + 1 hours), 1e18, BODY);
    }

    // ------------------------------------------------------------------ callbacks

    /// Direct callback calls by the payer, the writer or the verifier are refused; only the Intake counts.
    function test_callbacks_fromNonIntake_revert_forEveryRole() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "cb");
        address[4] memory who = [ALICE, WRITER, VERIFIER, MALLORY];
        for (uint256 i; i < who.length; i++) {
            vm.prank(who[i]);
            vm.expectRevert(ImdPicksEscrow.NotIntake.selector);
            esc.onResult(requestId, keccak256("x"), "ipfs://x");
            vm.prank(who[i]);
            vm.expectRevert(ImdPicksEscrow.NotIntake.selector);
            esc.onFailure(requestId, 2, "x", 0, 0, "");
        }
        assertEq(_status(orderId), 1, "still Submitted");
    }

    /// The Intake calling onResult for a request it has NOT completed (e.g. a forged args payload naming an open
    /// request) is recorded as ignored and moves nothing.
    function test_onResult_forUncompletedRequest_ignored_noStateChange() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "unc");
        vm.prank(address(intake));
        esc.onResult(requestId, keccak256("x"), "ipfs://x");
        assertEq(_status(orderId), 1, "still Submitted");
        assertEq(esc.getOrder(orderId).reportedAt, 0, "nothing recorded");
        vm.prank(address(intake));
        esc.onFailure(requestId, 2, "x", 0, 0, "");
        assertEq(_status(orderId), 1, "still Submitted");
    }

    /// A second outcome for the same order after a recorded post-refund failure is ignored.
    function test_postRefundOutcome_recordedOnlyOnce() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "once");
        vm.warp(esc.getOrder(orderId).deliverBy + 1);
        esc.refund(orderId);
        _fail(requestId, 2);
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(o.failStatus, 2, "failure recorded after refund");
        // The Intake cannot complete twice; a direct re-entry of the callback from the Intake address is ignored.
        vm.prank(address(intake));
        esc.onResult(requestId, keccak256("later"), "ipfs://later");
        o = esc.getOrder(orderId);
        assertEq(o.lateResultHash, bytes32(0), "no late result after the recorded failure");
        assertEq(o.failStatus, 2, "unchanged");
        assertEq(esc.lateReports(), 0, "no late report counted");
    }

    // ------------------------------------------------------------------ donations

    /// IMD sent straight to the escrow is never owed to anyone: accounting ignores it and refunds/settles stay exact.
    function test_directDonation_doesNotChangeAccounting() public {
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "don", 5);
        vm.prank(MALLORY);
        imd.transfer(address(esc), 3e18);
        _deliver(requestId);
        esc.settle(orderId);
        assertEq(esc.totalEscrowed(), 0, "nothing owed");
        assertEq(imd.balanceOf(address(esc)), 3e18, "donation stays (no sweep exists, by design)");
        assertEq(imd.balanceOf(BURN), 5e17, "burn exact");
        assertEq(imd.balanceOf(W1) + imd.balanceOf(W2), 5e17, "rewards exact");
    }

    // ------------------------------------------------------------------ refund reserve edges

    function test_reserve_fundZero_reverts() public {
        vm.prank(FUNDER);
        vm.expectRevert(ImdPicksRefundReserve.ZeroAmount.selector);
        rr.fund(0);
    }

    function test_reserve_fund_withoutApproval_reverts() public {
        vm.prank(FUNDER);
        vm.expectRevert();
        rr.fund(1e18);
        assertEq(rr.totalFunded(), 0, "nothing funded");
    }

    function test_reserve_unknownOrder_notEligible() public {
        _fund(1e18);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.NotRefunded
            )
        );
        rr.topUp(bytes32("ghost"));
    }

    /// No-report timeout refund on a 1-hour order: the grace runs from the escrow's outer delivery bound
    /// (submittedAt + 3 days), not from the refund. One second before bound + TOPUP_GRACE the top-up is refused,
    /// at the exact second it pays, and the caller gains nothing.
    function test_reserve_graceBoundary_exactSecond() public {
        _fund(1e18);
        (bytes32 orderId,) = _pay(ALICE, "grace");
        vm.warp(esc.getOrder(orderId).deliverBy + 1);
        esc.refund(orderId);
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        uint256 at = uint256(o.submittedAt) + 3 days + 1 days; // the escrow's outer bound + grace, by the brief's numbers
        assertTrue(at > uint256(o.finalizedAt) + rr.TOPUP_GRACE(), "the outer bound is the later of the two here");
        vm.warp(uint256(o.finalizedAt) + rr.TOPUP_GRACE()); // the old rule's moment: no longer enough
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(at - 1);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(at);
        vm.prank(MALLORY);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
        assertEq(imd.balanceOf(MALLORY), 100e18, "caller gains nothing");
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.AlreadyToppedUp));
        rr.topUp(orderId);
    }

    /// A refund called after the outer bound: the grace counts from the refund itself, to the second.
    function test_reserve_graceBoundary_lateRefund_countsFromRefund() public {
        _fund(1e18);
        (bytes32 orderId,) = _pay(ALICE, "graceLate");
        vm.warp(uint256(esc.getOrder(orderId).submittedAt) + 5 days);
        esc.refund(orderId);
        uint256 fin = esc.getOrder(orderId).finalizedAt;
        vm.warp(fin + 1 days - 1);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
        rr.topUp(orderId);
        vm.warp(fin + 1 days);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
    }

    /// A Swarm failure (status 2) recorded after a no-report timeout refund is eligible at once: the grace exists
    /// only to let a slow report land, and a failure is the opposite of a report.
    function test_reserve_failureAfterTimeoutRefund_skipsGrace() public {
        _fund(1e18);
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "failAfter");
        vm.warp(esc.getOrder(orderId).deliverBy + 1);
        esc.refund(orderId);
        assertEq(_why(orderId), uint256(ImdPicksRefundReserve.Ineligible.GracePending), "pending before the failure");
        _fail(requestId, 2);
        assertEq(_why(orderId), uint256(ImdPicksRefundReserve.Ineligible.None), "eligible once the failure lands");
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
    }

    /// A refusal (status 1) recorded after a no-report timeout refund closes the top-up for good.
    function test_reserve_refusalAfterTimeoutRefund_neverToppedUp() public {
        _fund(1e18);
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "refuseAfter");
        vm.warp(esc.getOrder(orderId).deliverBy + 1);
        esc.refund(orderId);
        _fail(requestId, 1);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.Refused));
        rr.topUp(orderId);
        assertEq(rr.available(), 1e18, "reserve untouched");
    }

    /// The grace rule over every allowed deadline and refund time, against an independent model:
    /// eligible exactly from max(submittedAt + 3 days, refund time) + 1 day.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_reserve_graceModel(uint256 deadline, uint256 refundAfter, uint256 probe) public {
        _fund(1e18);
        uint256 t0 = block.timestamp;
        deadline = bound(deadline, 15 minutes, 3 days);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        (bytes32 orderId,) = esc.pay("gm", 1, uint40(t0 + deadline), 1e18, BODY);
        vm.stopPrank();
        refundAfter = bound(refundAfter, deadline + 1, 10 days);
        vm.warp(t0 + refundAfter);
        esc.refund(orderId);
        uint256 earliest = t0 + (refundAfter > 3 days ? refundAfter : 3 days) + 1 days;
        probe = bound(probe, t0 + refundAfter, earliest + 2 days);
        vm.warp(probe);
        if (probe < earliest) {
            vm.expectRevert(_notEligible(ImdPicksRefundReserve.Ineligible.GracePending));
            rr.topUp(orderId);
            assertEq(imd.balanceOf(ALICE), 995e17, "only the escrowed remainder (price - Swarm share) returned");
        } else {
            rr.topUp(orderId);
            assertEq(imd.balanceOf(ALICE), 100e18, "made whole");
        }
    }

    function _notEligible(ImdPicksRefundReserve.Ineligible why) internal pure returns (bytes memory) {
        return abi.encodeWithSelector(ImdPicksRefundReserve.NotEligible.selector, why);
    }

    function _why(bytes32 orderId) internal view returns (uint256) {
        (ImdPicksRefundReserve.Ineligible why,) = rr.eligibility(orderId);
        return uint256(why);
    }

    /// A Late order (report after deadline, refunded) is never topped up; neither is a Delivered-then-unattested one.
    function test_reserve_lateAndUnattested_neverToppedUp() public {
        _fund(5e18);
        (bytes32 late, bytes32 r1) = _pay(ALICE, "l");
        vm.warp(esc.getOrder(late).deliverBy + 1);
        _deliverUnverified(r1);
        esc.refund(late);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.LateReport
            )
        );
        rr.topUp(late);

        (bytes32 un, bytes32 r2) = _pay(ALICE, "u");
        _deliverUnverified(r2);
        vm.warp(block.timestamp + esc.VERIFY_WINDOW() + 1);
        esc.refund(un);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.ReportDelivered
            )
        );
        rr.topUp(un);
        assertEq(rr.available(), 5e18, "reserve untouched");
    }

    /// A settled order is never eligible, however long after.
    function test_reserve_settledOrder_notEligible() public {
        _fund(1e18);
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "s");
        _deliver(requestId);
        esc.settle(orderId);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.NotRefunded
            )
        );
        rr.topUp(orderId);
    }

    /// A reserve donation (direct transfer) is spendable but never counted as funded; top-ups still pay only payers.
    function test_reserve_directTransfer_spendableOnlyAsTopUp() public {
        vm.prank(FUNDER);
        imd.transfer(address(rr), 5e17);
        assertEq(rr.totalFunded(), 0, "not counted as funded");
        assertEq(rr.coverage(), 1, "one top-up covered");
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "dt", 14);
        _fail(requestId, 2);
        esc.refund(orderId);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "tier 3 payer made whole: 1.5 + 0.5");
        assertEq(rr.available(), 0, "spent");
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.AlreadyToppedUp
            )
        );
        rr.topUp(orderId);
    }

    /// The reserve pays the order's recorded payer, never the caller, even when the payer calls for someone else.
    function test_reserve_paysRecordedPayerOnly() public {
        _fund(1e18);
        (bytes32 a, bytes32 ra) = _pay(ALICE, "pa");
        _fail(ra, 2);
        esc.refund(a);
        uint256 bobBefore = imd.balanceOf(BOB);
        vm.prank(BOB);
        rr.topUp(a);
        assertEq(imd.balanceOf(BOB), bobBefore, "caller gets nothing");
        assertEq(imd.balanceOf(ALICE), 100e18, "payer made whole");
    }

    // ------------------------------------------------------------------ fuzz: exact split, any tier and caller

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_settle_anyCaller_exactSplit(uint8 n, address caller) public {
        n = uint8(bound(n, 1, 14));
        if (caller == address(vm)) caller = MALLORY;
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "fz", n);
        _deliver(requestId);
        uint256 rest = _p(n) - 5e17;
        uint256 callerBefore = imd.balanceOf(caller);
        vm.prank(caller);
        esc.settle(orderId);
        if (caller != BURN && caller != W1 && caller != W2 && caller != address(esc)) {
            assertEq(imd.balanceOf(caller), callerBefore, "caller balance unchanged");
        }
        assertEq(imd.balanceOf(BURN), rest / 2, "burn = half of remainder");
        assertEq(imd.balanceOf(W1), rest / 4, "w1 = quarter");
        assertEq(imd.balanceOf(W2), rest / 4, "w2 = quarter");
        assertEq(imd.balanceOf(TREASURY), 5e17, "Swarm 0.5");
        assertEq(imd.balanceOf(ALICE), 100e18 - _p(n), "payer charged exactly the tier price");
    }
}
