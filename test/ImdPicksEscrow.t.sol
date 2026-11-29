// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Fixture} from "./utils/Fixture.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";

contract Reenterer {
    ImdPicksEscrow internal esc;
    bytes32 public orderId;

    constructor(ImdPicksEscrow e) {
        esc = e;
    }

    function attackSettle(bytes32 id) external {
        esc.settle(id);
    }
}

contract ImdPicksEscrowTest is Fixture {
    // ------------------------------------------------------------ constants and accounting

    function test_constants_exactSplit() public view {
        assertEq(esc.priceFor(1), 1e18, "price tier 1");
        (uint256 sw, uint256 b, uint256 a, uint256 c) = esc.splitOf(1e18);
        assertEq(sw + b + a + c, 1e18, "sum");
        assertEq(sw, 5e17, "swarm 0.5");
        assertEq(b, 25e16, "burn 0.25");
        assertEq(a, 125e15, "w1 0.125");
        assertEq(c, 125e15, "w2 0.125");
        assertEq(esc.WALLET_1(), W1, "w1");
        assertEq(esc.WALLET_2(), W2, "w2");
        assertEq(esc.BURN(), BURN, "burn");
        assertEq(esc.ACTION(), bytes32("job.open@job-1"), "action");
    }

    function test_pay_pullsOneImd_fundsSwarm_escrowsHalf() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "sel-1");
        assertEq(imd.balanceOf(ALICE), 99e18, "alice paid exactly 1");
        assertEq(imd.balanceOf(TREASURY), 5e17, "swarm got 0.5");
        assertEq(imd.balanceOf(address(esc)), 5e17, "escrow holds 0.5");
        assertEq(esc.totalEscrowed(), 5e17, "totalEscrowed");
        assertEq(imd.allowance(address(esc), address(intake)), 0, "no leftover intake allowance");
        assertEq(imd.allowance(ALICE, address(esc)), 0, "exact approval consumed");
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(o.payer, ALICE, "payer");
        assertEq(o.requestId, requestId, "request id stored");
        assertEq(esc.orderOfRequest(requestId), orderId, "reverse index");
        assertEq(o.bodyHash, keccak256(BODY), "body hash");
        assertEq(_status(orderId), 1, "Submitted");
        (address payer,,,) = intake.requests(requestId);
        assertEq(payer, address(esc), "intake payer is escrow");
    }

    function test_settle_exactDistribution() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "sel-1");
        _deliver(requestId);
        assertTrue(intake.lastDelivered(), "callback delivered within the 200k stipend");
        assertEq(_status(orderId), 2, "Delivered");
        assertEq(esc.getOrder(orderId).resultHash, keccak256("report"), "result hash");
        vm.prank(BOB); // anyone may settle
        esc.settle(orderId);
        assertEq(imd.balanceOf(BURN), 25e16, "burn 0.25");
        assertEq(imd.balanceOf(W1), 125e15, "w1 0.125");
        assertEq(imd.balanceOf(W2), 125e15, "w2 0.125");
        assertEq(imd.balanceOf(address(esc)), 0, "escrow empty");
        assertEq(_status(orderId), 4, "Settled");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Settled));
        esc.settle(orderId);
    }

    function test_settle_beforeDelivery_reverts() public {
        (bytes32 orderId,) = _pay(ALICE, "sel-1");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Submitted));
        esc.settle(orderId);
    }

    // ------------------------------------------------------------ duplicates, replay, squatting

    function test_duplicateOrder_reverts_noSecondCharge() public {
        (bytes32 orderId,) = _pay(ALICE, "sel-1");
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.OrderExists.selector, orderId));
        esc.pay("sel-1", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 99e18, "charged once");
    }

    function test_orderId_boundToPayer_noSquatting() public {
        (bytes32 a,) = _pay(ALICE, "same");
        (bytes32 b,) = _pay(BOB, "same");
        assertTrue(a != b, "distinct per payer");
        assertEq(a, esc.orderIdOf(ALICE, "same"), "derivation");
    }

    function test_orderId_includesChainAndContract() public {
        bytes32 here = esc.orderIdOf(ALICE, "x");
        ImdPicksEscrow other = new ImdPicksEscrow(VERIFIER);
        assertTrue(other.orderIdOf(ALICE, "x") != here, "other deployment differs");
    }

    // ------------------------------------------------------------ malicious and invalid inputs

    function test_badEventCounts_revert() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, 0));
        esc.pay("x", 0, uint40(block.timestamp + 1 hours), _p(0), BODY);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, 15));
        esc.pay("x", 15, uint40(block.timestamp + 1 hours), _p(15), BODY);
        vm.expectRevert(ImdPicksEscrow.EmptyBody.selector);
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), "");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BodyTooLong.selector, 16_385));
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), new bytes(16_385));
        imd.approve(address(esc), 2e18);
        esc.pay("x", 14, uint40(block.timestamp + 1 hours), _p(14), new bytes(16_384)); // limits are inclusive
        vm.stopPrank();
    }

    function test_insufficientApproval_reverts() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18 - 1);
        vm.expectRevert(ImdPicksEscrow.TokenCallFailed.selector);
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "nothing moved");
    }

    function test_largerApproval_onlyOneImdTaken() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 5e18);
        esc.pay("x", 3, uint40(block.timestamp + 1 hours), _p(3), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 99e18, "exactly 1 IMD");
        assertEq(imd.allowance(ALICE, address(esc)), 4e18, "rest of the approval untouched");
    }

    function test_intakePriceAboveShare_reverts_noCharge() public {
        intake.setPrice(esc.ACTION(), address(imd), 5e17 + 1);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.IntakePriceAboveShare.selector, 5e17 + 1));
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "no charge");
    }

    function test_intakeNotSelling_reverts() public {
        intake.setPrice(esc.ACTION(), address(imd), 0);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.IntakePriceAboveShare.selector, 0));
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
    }

    function test_intakePriceBelowShare_stillFundsFullShare() public {
        intake.setPrice(esc.ACTION(), address(imd), 1e17);
        _pay(ALICE, "x");
        assertEq(imd.balanceOf(TREASURY), 5e17, "always exactly the 0.5 IMD Swarm share");
    }

    function test_feeOnTransferToken_rejected() public {
        imd.setFee(10); // 0.1%
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.TokenTransferMismatch.selector, 1e18, 1e18 - 1e15));
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
    }

    function test_falseReturningToken_rejected() public {
        imd.setReturnFalse(true);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(ImdPicksEscrow.TokenCallFailed.selector);
        esc.pay("x", 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
    }

    function test_failedTransferToRecipient_revertsWholeSettle() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _deliver(requestId);
        imd.setBlocked(W2);
        vm.expectRevert(ImdPicksEscrow.TokenCallFailed.selector);
        esc.settle(orderId);
        assertEq(imd.balanceOf(BURN), 0, "atomic: burn rolled back");
        assertEq(imd.balanceOf(address(esc)), 5e17, "escrow intact");
        assertEq(_status(orderId), 2, "still Delivered; settle can be retried");
        imd.setBlocked(address(0));
        esc.settle(orderId);
        assertEq(imd.balanceOf(W2), 125e15, "settled after recovery");
    }

    function test_reentrancy_viaTokenHook_blocked() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _deliver(requestId);
        // The first transfer inside settle calls back into settle: the guard stops it.
        imd.setHook(address(esc), abi.encodeCall(ImdPicksEscrow.settle, (orderId)));
        esc.settle(orderId);
        assertTrue(!imd.hookResult(), "re-entrant settle failed");
        assertEq(imd.balanceOf(BURN), 25e16, "paid once");
        assertEq(imd.balanceOf(W1) + imd.balanceOf(W2), 25e16, "paid once");
    }

    function test_reentrancy_refundDuringPay_blocked() public {
        imd.setHook(address(esc), abi.encodeCall(ImdPicksEscrow.refund, (bytes32(0))));
        _pay(ALICE, "x");
        assertTrue(!imd.hookResult(), "re-entrant call failed");
    }

    // ------------------------------------------------------------ unauthorized access

    function test_callbacks_onlyIntake() public {
        (, bytes32 requestId) = _pay(ALICE, "x");
        vm.prank(BOB);
        vm.expectRevert(ImdPicksEscrow.NotIntake.selector);
        esc.onResult(requestId, bytes32(uint256(1)), "ipfs://fake");
        vm.prank(W1); // not even a developer wallet
        vm.expectRevert(ImdPicksEscrow.NotIntake.selector);
        esc.onFailure(requestId, 2, bytes32(0), 0, 0, "");
    }

    function test_failedOrder_cannotBeChargedAgain_byPayerOrAnyone() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _fail(requestId, 2);
        // There is no re-run entry point: no call can pull a second payment for an order.
        vm.startPrank(ALICE);
        imd.approve(address(esc), 5e17);
        (bool ok,) = address(esc).call(abi.encodeWithSignature("retry(bytes32,bytes)", orderId, BODY));
        assertTrue(!ok, "no retry()");
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 99e18, "only the 1 IMD payment left the customer");
        assertEq(imd.allowance(ALICE, address(esc)), 5e17, "a stray approval is never spent");
        assertEq(_status(orderId), 3, "still Failed");
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "half refunded");
        assertEq(esc.totalPaid(), 1e18, "exactly 1 IMD per order");
    }

    function test_noAdminSurface() public view {
        // The contract has no owner and no withdraw/sweep/setter; a direct transfer of IMD to it
        // cannot be taken by anyone, including the developers.
        (bool ok,) = address(esc).staticcall(abi.encodeWithSignature("owner()"));
        assertTrue(!ok, "no owner()");
    }

    // ------------------------------------------------------------ failure, recovery, refunds

    function test_failure_refundToPayer_byAnyone() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _fail(requestId, 2);
        assertTrue(intake.lastDelivered(), "failure callback delivered");
        assertEq(_status(orderId), 3, "Failed");
        vm.prank(BOB);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "payer got 0.5 back");
        assertEq(imd.balanceOf(BOB), 100e18, "caller got nothing");
        assertEq(imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2), 0, "nothing burned or distributed");
        assertEq(_status(orderId), 5, "Refunded");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
    }

    function test_refusal_status1_refundable() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _fail(requestId, 1);
        assertEq(esc.getOrder(orderId).failStatus, 1, "refused");
        esc.refund(orderId);
        assertEq(_status(orderId), 5, "Refunded");
    }

    function test_refund_beforeTimeout_reverts_afterTimeout_ok() public {
        (bytes32 orderId,) = _pay(ALICE, "x");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.warp(esc.getOrder(orderId).deliverBy); // at the deadline: still on time, not refundable
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.warp(block.timestamp + 1);
        (bool ok, bool timedOut) = esc.refundable(orderId);
        assertTrue(ok && timedOut, "timeout refund open");
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "refunded");
    }

    function test_deliveredOrder_notRefundable() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _deliver(requestId);
        vm.warp(block.timestamp + 30 days);
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
    }

    function test_lateResult_afterTimeoutRefund_ignored() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.warp(block.timestamp + 4 days);
        esc.refund(orderId);
        _deliver(requestId);
        assertTrue(intake.lastDelivered(), "callback did not revert");
        assertEq(_status(orderId), 5, "stays Refunded");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Refunded));
        esc.settle(orderId);
    }

    function test_failureWithoutArgs_noCallback_timeoutRefund() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.prank(WRITER);
        intake.complete(requestId, 2, bytes32(0), "", ""); // Intake skips the failure hook on empty args
        assertEq(_status(orderId), 1, "still Submitted");
        vm.warp(block.timestamp + 3 days + 1);
        esc.refund(orderId);
        assertEq(_status(orderId), 5, "Refunded after timeout");
    }

    function test_callbackStarved_timeoutRefund() public {
        intake.setCallbackGas(1_000); // the Intake owner lowers the stipend
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        _deliver(requestId);
        assertTrue(!intake.lastDelivered(), "callback ran out of gas");
        vm.warp(block.timestamp + 3 days + 1);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "customer protected");
    }

    function test_customerDebit_isExactlyOneImd_onDelivery() public {
        (bytes32 orderId, bytes32 first) = _pay(ALICE, "x");
        _deliver(first);
        esc.settle(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18, "customer paid exactly 1 IMD");
        assertEq(imd.balanceOf(TREASURY), 5e17, "one Swarm job at 0.5");
        assertEq(imd.balanceOf(BURN), 25e16, "burn 0.250");
        assertEq(imd.balanceOf(W1), 125e15, "w1 0.125");
        assertEq(imd.balanceOf(W2), 125e15, "w2 0.125");
        assertEq(esc.totalPaid(), 1e18, "paid");
    }

    function test_refundThenNewOrder_isASeparateOneImdAnalysis() public {
        (bytes32 orderId, bytes32 first) = _pay(ALICE, "x");
        _fail(first, 2);
        esc.refund(orderId);
        (bytes32 second, bytes32 req2) = _pay(ALICE, "y");
        assertTrue(second != orderId, "a new order id");
        _deliver(req2);
        esc.settle(second);
        assertEq(imd.balanceOf(ALICE), 98e18 + 5e17, "1 - 0.5 refund + 1 for the new analysis");
        assertEq(esc.totalPaid(), 2e18, "two orders, 1 IMD each");
        assertEq(_status(orderId), 5, "first stays Refunded");
    }

    function test_staleCallback_afterFailure_ignored() public {
        (bytes32 orderId, bytes32 first) = _pay(ALICE, "x");
        _fail(first, 2);
        // A forged/late result for a failed request cannot turn the order into a settleable one.
        vm.prank(address(intake));
        esc.onResult(first, bytes32(uint256(7)), "ipfs://late");
        assertEq(_status(orderId), 3, "still Failed");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Failed));
        esc.settle(orderId);
    }

    function test_lateCallback_afterTimeoutRefund_ignored() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.warp(block.timestamp + 3 days + 1);
        esc.refund(orderId);
        vm.prank(address(intake));
        esc.onResult(requestId, bytes32(uint256(7)), "ipfs://late");
        assertEq(_status(orderId), 5, "still Refunded");
    }

    function test_unknownRequestCallback_ignored() public {
        vm.prank(address(intake));
        esc.onResult(bytes32(uint256(123)), bytes32(0), "");
        vm.prank(address(intake));
        esc.onFailure(bytes32(uint256(123)), 2, bytes32(0), 0, 0, "");
    }

    function test_settle_unknownOrder_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.UnknownOrder.selector, bytes32(uint256(9))));
        esc.settle(bytes32(uint256(9)));
    }

    // ------------------------------------------------------------ fuzz

    function testFuzz_pay_anyValidInput(bytes32 cid, uint8 events, uint16 len, uint256 approveExtra) public {
        events = uint8(bound(events, 1, 14));
        len = uint16(bound(len, 1, 16_384));
        approveExtra = bound(approveExtra, 0, 50e18);
        vm.startPrank(ALICE);
        imd.approve(address(esc), _p(events) + approveExtra);
        (bytes32 orderId,) = esc.pay(cid, events, uint40(block.timestamp + 1 hours), _p(events), new bytes(len));
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18 - _p(events), "exactly the tier price");
        assertEq(imd.allowance(ALICE, address(esc)), approveExtra, "allowance math");
        assertEq(esc.getOrder(orderId).events, events, "events");
        assertEq(imd.allowance(address(esc), address(intake)), 0, "no standing intake allowance");
    }

    function testFuzz_invalidEvents_revert(uint8 events) public {
        vm.assume(events == 0 || events > 14);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, events));
        esc.pay("x", events, uint40(block.timestamp + 1 hours), _p(events), BODY);
        vm.stopPrank();
    }

    function testFuzz_outcomes_conserveValue(uint8 n, uint256 seed) public {
        n = uint8(bound(n, 1, 20));
        uint256 delivered;
        uint256 refunded;
        for (uint256 i; i < n; i++) {
            uint256 r = uint256(keccak256(abi.encode(seed, i)));
            (bytes32 orderId, bytes32 requestId) = _pay(i % 2 == 0 ? ALICE : BOB, bytes32(i));
            if (r % 3 == 0) {
                _deliver(requestId);
                esc.settle(orderId);
                delivered++;
            } else if (r % 3 == 1) {
                _fail(requestId, uint8(1 + (r >> 8) % 2));
                esc.refund(orderId);
                refunded++;
            }
        }
        assertEq(imd.balanceOf(TREASURY), uint256(n) * 5e17, "swarm funded per order");
        assertEq(imd.balanceOf(BURN), delivered * 25e16, "burn");
        assertEq(imd.balanceOf(W1), delivered * 125e15, "w1");
        assertEq(imd.balanceOf(W2), imd.balanceOf(W1), "50/50");
        assertEq(imd.balanceOf(address(esc)), (uint256(n) - delivered - refunded) * 5e17, "escrow");
        assertEq(imd.balanceOf(ALICE) + imd.balanceOf(BOB), 200e18 - uint256(n) * 1e18 + refunded * 5e17, "customers");
    }

    // ------------------------------------------------------------ audit round V (2026-11-28)

    /// V-1: on status 0 the Intake forwards the writer's args unchecked. A completion of request A whose
    /// args name another customer's still-open request B must not mark B delivered.
    function test_V1_resultArgsNamingAnotherOpenRequest_ignored() public {
        (bytes32 orderA, bytes32 reqA) = _pay(ALICE, "a");
        (bytes32 orderB, bytes32 reqB) = _pay(BOB, "b");
        vm.prank(WRITER);
        intake.complete(reqA, 0, keccak256("x"), "ipfs://x", abi.encode(reqB, keccak256("x"), "ipfs://x"));
        assertEq(_status(orderB), 1, "B still Submitted: its request was not completed");
        assertEq(_status(orderA), 1, "A not touched by args naming B");
        // B's genuine completion still works, and A falls back to the timeout refund.
        _deliver(reqB);
        assertEq(_status(orderB), 2, "B delivered by its own completion");
        vm.warp(block.timestamp + 3 days + 1);
        esc.refund(orderA);
        assertEq(_status(orderA), 5, "A refunded after the timeout");
    }

    /// V-1: the Intake address calling a callback for an open request it has not completed is ignored.
    function test_V1_callbackForUncompletedRequest_ignored() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.prank(address(intake));
        esc.onResult(requestId, bytes32(uint256(1)), "ipfs://early");
        assertEq(_status(orderId), 1, "still Submitted");
        vm.prank(address(intake));
        esc.onFailure(requestId, 2, bytes32(0), 0, 0, "");
        assertEq(_status(orderId), 1, "still Submitted");
    }

    /// V8 fix of the V7 late-delivery bug: in V7 a report arriving after the timeout but before anyone refunded was
    /// settled (burn + rewards) although it was late. Now it is Late: refundable, never settled, labelled late.
    function test_V8_lateDelivery_beforeRefund_isLate_refundedNotSettled() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        _deliver(requestId);
        assertEq(_status(orderId), 6, "Late");
        assertEq(esc.getOrder(orderId).lateResultHash, keccak256("report"), "late report recorded");
        assertEq(esc.getOrder(orderId).resultHash, bytes32(0), "never recorded as an on-time result");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Late));
        esc.settle(orderId);
        (bool ok, bool timedOut) = esc.refundable(orderId);
        assertTrue(ok && !timedOut, "late is refundable");
        vm.prank(BOB);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "customer gets the escrowed half back");
        assertEq(imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2), 0, "no burn or reward on a late report");
        assertEq(esc.lateReports(), 1, "counter");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
    }

    /// Race, order 1: refund first, then the late report. Funds move once; the report is still recorded.
    function test_V8_race_refundThenLateReport_recordedNoFunds() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        esc.refund(orderId);
        uint256 bal = imd.balanceOf(address(esc));
        _deliver(requestId);
        assertEq(_status(orderId), 5, "stays Refunded");
        assertEq(esc.getOrder(orderId).lateResultHash, keccak256("report"), "late report recorded after refund");
        assertEq(imd.balanceOf(address(esc)), bal, "no funds moved");
        vm.prank(address(intake)); // a replayed callback (the Intake itself completes once): ignored
        esc.onResult(requestId, keccak256("other"), "ipfs://other");
        assertEq(esc.getOrder(orderId).lateResultHash, keccak256("report"), "first record kept");
        assertEq(esc.lateReports(), 1, "recorded once");
    }

    /// Race, same block as the deadline: delivery exactly at deliverBy settles; one second later it cannot.
    function test_V8_deadlineBoundary_exactSecond() public {
        (bytes32 a, bytes32 ra) = _pay(ALICE, "a");
        (bytes32 b, bytes32 rb) = _pay(ALICE, "b");
        vm.warp(esc.getOrder(a).deliverBy);
        _deliver(ra);
        assertEq(_status(a), 2, "on time at the deadline second");
        vm.warp(block.timestamp + 1);
        _deliver(rb);
        assertEq(_status(b), 6, "late one second after");
        esc.settle(a);
        esc.refund(b);
        assertEq(esc.ordersSettled(), 1, "settled count");
        assertEq(esc.ordersRefunded(), 1, "refunded count");
        assertTrue(esc.getOrder(a).finalizedAt == block.timestamp, "finalizedAt audit");
    }

    /// Deadline bounds: too short or too long a delivery window reverts and charges nothing.
    function test_V8_badDeadline_reverts_noCharge() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 1e18);
        // Launch audit fix (finding 01d76ce7): the floor for 1-3 events is 15 minutes, no longer the flat 10.
        uint40 short_ = uint40(block.timestamp + 15 minutes - 1);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(short_)));
        esc.pay("d", 1, short_, _p(1), BODY);
        uint40 long_ = uint40(block.timestamp + 3 days + 1);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(long_)));
        esc.pay("d", 1, long_, _p(1), BODY);
        esc.pay("d", 1, uint40(block.timestamp + 15 minutes), _p(1), BODY); // inclusive bounds
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 99e18, "charged exactly once");
    }

    /// Verified artifacts: a status-0 report with no hash or no URI is a failure, never a settlement.
    function test_V8_unverifiableArtifact_isFailure() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        vm.prank(WRITER);
        intake.complete(requestId, 0, bytes32(0), "", abi.encode(requestId, bytes32(0), ""));
        assertEq(_status(orderId), 3, "Failed");
        assertEq(uint256(esc.getOrder(orderId).failStatus), 3, "artifact failure");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Failed));
        esc.settle(orderId);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 99e18 + 5e17, "refunded");
    }

    /// Fuzz: whatever the report time relative to the deadline, exactly one of settle/refund succeeds.
    function testFuzz_V8_settleXorRefund(uint32 dt, bool deliver) public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "z");
        vm.warp(block.timestamp + bound(dt, 0, 5 days));
        if (deliver) _deliver(requestId);
        bool late = block.timestamp > esc.getOrder(orderId).deliverBy;
        (bool canRefund,) = esc.refundable(orderId);
        bool canSettle = esc.getOrder(orderId).status == ImdPicksEscrow.Status.Delivered;
        assertTrue(!(canRefund && canSettle), "never both");
        if (deliver) assertTrue(canSettle == !late && canRefund == late, "delivery classified by the deadline");
        else assertTrue(canRefund == late && !canSettle, "no report: refund only after the deadline");
        if (canSettle) esc.settle(orderId);
        if (canRefund) esc.refund(orderId);
        assertEq(esc.totalEscrowed(), (canSettle || canRefund) ? 0 : 5e17, "escrow released at most once");
    }

    /// Callback gas: onResult stays well under the live 200,000 stipend even with a long URI.
    function test_onResult_gasUnderStipend_longUri() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "x");
        intake.setCallbackGas(100_000);
        bytes memory uri = new bytes(2048);
        for (uint256 i; i < uri.length; i++) {
            uri[i] = "a";
        }
        vm.prank(WRITER);
        intake.complete(requestId, 0, keccak256("r"), string(uri), abi.encode(requestId, keccak256("r"), string(uri)));
        assertTrue(intake.lastDelivered(), "delivered under a 100k stipend with a 2 KB uri");
        assertEq(_status(orderId), 2, "Delivered");
    }

    // ------------------------------------------------------------ V8.1 verified-artifact gate

    function test_V81_settle_requiresVerifiedArtifacts() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "gate");
        _deliverUnverified(requestId);
        vm.expectRevert(ImdPicksEscrow.NotVerified.selector);
        esc.settle(orderId);
        (bool ok,) = esc.refundable(orderId);
        assertTrue(!ok, "not refundable inside the verify window");
        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("artifacts"));
        esc.settle(orderId);
        assertEq(imd.balanceOf(BURN), 25e16, "burn after verification only");
    }

    function test_V81_onlyVerifier_rightHash_insideWindow() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "gate2");
        _deliverUnverified(requestId);
        vm.prank(ALICE);
        vm.expectRevert(ImdPicksEscrow.NotVerifier.selector);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("artifacts"));
        vm.startPrank(VERIFIER);
        vm.expectRevert(ImdPicksEscrow.BadArtifacts.selector);
        esc.verifyDelivery(orderId, keccak256("other"), keccak256("artifacts"));
        vm.expectRevert(ImdPicksEscrow.BadArtifacts.selector);
        esc.verifyDelivery(orderId, keccak256("report"), bytes32(0));
        vm.warp(uint256(esc.getOrder(orderId).reportedAt) + esc.VERIFY_WINDOW() + 1);
        vm.expectRevert(ImdPicksEscrow.VerifyWindowClosed.selector);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("artifacts"));
        vm.stopPrank();
    }

    function test_V81_unverifiedDelivery_refundableAfterWindow() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "gate3");
        _deliverUnverified(requestId);
        uint256 b = imd.balanceOf(ALICE);
        vm.warp(uint256(esc.getOrder(orderId).reportedAt) + esc.VERIFY_WINDOW());
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.warp(block.timestamp + 1);
        vm.prank(BOB);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), b + 5e17, "payer refunded");
        assertEq(esc.getOrder(orderId).failStatus, 3, "unverifiable artifact");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Refunded));
        esc.settle(orderId);
    }

    function test_V81_reject_refundsAtOnce_neverSettles() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "gate4");
        _deliverUnverified(requestId);
        vm.prank(BOB);
        vm.expectRevert(ImdPicksEscrow.NotVerifier.selector);
        esc.rejectDelivery(orderId, "x");
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "hash-mismatch");
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Failed));
        esc.settle(orderId);
        esc.refund(orderId);
        assertEq(uint256(esc.getOrder(orderId).status), 5, "refunded");
    }

    function test_V81_verifiedDelivery_neverRefundable() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "gate5");
        _deliver(requestId);
        vm.warp(block.timestamp + 30 days);
        (bool ok,) = esc.refundable(orderId);
        assertTrue(!ok, "verified delivery settles, never refunds");
        vm.prank(VERIFIER);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.WrongStatus.selector, ImdPicksEscrow.Status.Delivered));
        esc.rejectDelivery(orderId, "late-reject");
    }

    function test_V81_zeroVerifier_rejected() public {
        vm.expectRevert(ImdPicksEscrow.ZeroVerifier.selector);
        new ImdPicksEscrow(address(0));
    }

    // ------------------------------------------------------------ V9 tiered pricing

    function test_V9_priceBoundaries() public view {
        uint8[6] memory n = [uint8(1), 4, 5, 9, 10, 14];
        uint256[6] memory want = [uint256(1e18), 1e18, 15e17, 15e17, 2e18, 2e18];
        uint8[6] memory tier = [uint8(1), 1, 2, 2, 3, 3];
        for (uint256 i; i < 6; i++) {
            assertEq(esc.priceFor(n[i]), want[i], "tier price");
            assertEq(esc.tierOf(n[i]), tier[i], "tier");
        }
    }

    function test_V9_priceFor_outOfRange_reverts() public {
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, 0));
        esc.priceFor(0);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadEventCount.selector, 15));
        esc.priceFor(15);
    }

    /// V10: 1 IMD -> 0.5/0.25/0.125/0.125; 1.5 IMD -> 0.5/0.5/0.25/0.25; 2 IMD -> 0.5/0.75/0.375/0.375.
    function test_V10_splitExact_allTiers() public view {
        uint256[3] memory ps = [uint256(1e18), 15e17, 2e18];
        uint256[3] memory burns = [uint256(25e16), 5e17, 75e16];
        uint256[3] memory wallets = [uint256(125e15), 25e16, 375e15];
        for (uint256 i; i < 3; i++) {
            (uint256 sw, uint256 b, uint256 a, uint256 c) = esc.splitOf(ps[i]);
            assertEq(sw, 5e17, "Swarm 0.5 IMD for every tier");
            assertEq(b, burns[i], "burn");
            assertEq(a, wallets[i], "w1");
            assertEq(c, wallets[i], "w2, equal to w1");
            assertEq(sw + b + a + c, ps[i], "no remainder, no hidden fee");
        }
        assertEq(esc.SWARM_SHARE(), 5e17, "constant");
        assertEq(esc.ENGINE_VERSION(), 10, "engine version");
    }

    function test_V10_distributionOf_everyEventCount() public view {
        for (uint256 n = 1; n <= 14; n++) {
            (uint256 p, uint256 sw, uint256 b, uint256 a, uint256 c) = esc.distributionOf(n);
            assertEq(p, _p(n), "price");
            assertEq(sw, 5e17, "swarm");
            assertEq(b, (p - 5e17) / 2, "burn is half the remainder");
            assertEq(a, (p - 5e17) / 4, "w1 a quarter");
            assertEq(c, a, "w2 == w1");
            assertEq(sw + b + a + c, p, "sum");
        }
    }

    function test_V10_splitOf_onlyTierPrices() public {
        uint256[6] memory bad = [uint256(0), 5e17, 1e18 - 1, 1e18 + 1, 3e18, type(uint256).max];
        for (uint256 i; i < bad.length; i++) {
            vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.NotATierPrice.selector, bad[i]));
            esc.splitOf(bad[i]);
        }
    }

    function testFuzz_V10_splitOf_rejectsNonTier(uint256 price) public {
        vm.assume(price != 1e18 && price != 15e17 && price != 2e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.NotATierPrice.selector, price));
        esc.splitOf(price);
    }

    function test_V10_tier1_fourEvents_settle() public {
        uint256 a0 = imd.balanceOf(ALICE);
        _settleTier(4, "t1");
        assertEq(a0 - imd.balanceOf(ALICE), 1e18, "charged 1");
        assertEq(imd.balanceOf(TREASURY), 5e17, "swarm 0.5");
        assertEq(imd.balanceOf(BURN), 25e16, "burn 0.25");
        assertEq(imd.balanceOf(W1), 125e15, "w1 0.125");
        assertEq(imd.balanceOf(W2), 125e15, "w2 0.125");
        assertEq(imd.balanceOf(address(esc)), 0, "escrow empty");
    }

    function _settleTier(uint8 n, bytes32 cid) internal returns (bytes32 orderId) {
        bytes32 requestId;
        (orderId, requestId) = _payN(ALICE, cid, n);
        _deliver(requestId);
        esc.settle(orderId);
    }

    function test_V9_tier2_fiveEvents_settle() public {
        uint256 a0 = imd.balanceOf(ALICE);
        bytes32 orderId = _settleTier(5, "t2");
        assertEq(a0 - imd.balanceOf(ALICE), 15e17, "charged 1.5");
        assertEq(imd.balanceOf(TREASURY), 5e17, "swarm 0.5");
        assertEq(imd.balanceOf(BURN), 5e17, "burn 0.5");
        assertEq(imd.balanceOf(W1), 25e16, "w1 0.25");
        assertEq(imd.balanceOf(W2), 25e16, "w2 0.25");
        assertEq(imd.balanceOf(address(esc)), 0, "escrow empty");
        assertEq(uint256(esc.getOrder(orderId).price), 15e17, "price recorded");
        assertEq(esc.ordersByTier(2), 1, "tier counter");
    }

    function test_V9_tier3_fourteenEvents_settle() public {
        _settleTier(14, "t3");
        assertEq(esc.totalPaid(), 2e18, "charged 2");
        assertEq(imd.balanceOf(TREASURY), 5e17, "swarm 0.5");
        assertEq(imd.balanceOf(BURN), 75e16, "burn 0.75");
        assertEq(imd.balanceOf(W1), 375e15, "w1 0.375");
        assertEq(imd.balanceOf(W2), 375e15, "w2 0.375");
        assertEq(
            esc.totalBurned() + esc.totalWallet1() + esc.totalWallet2() + esc.totalSwarmFunded(),
            esc.totalPaid(),
            "books"
        );
    }

    function test_V9_boundaries_1_4_5_9_10_14_charge() public {
        uint8[6] memory n = [uint8(1), 4, 5, 9, 10, 14];
        uint256 total;
        for (uint256 i; i < 6; i++) {
            uint256 before = imd.balanceOf(ALICE);
            _payN(ALICE, bytes32(uint256(i + 1)), n[i]);
            assertEq(before - imd.balanceOf(ALICE), _p(n[i]), "exact tier charge");
            total += _p(n[i]);
        }
        assertEq(esc.totalPaid(), total, "total");
        assertEq(esc.ordersByTier(1) + esc.ordersByTier(2) + esc.ordersByTier(3), 6, "tiers");
        assertEq(imd.allowance(ALICE, address(esc)), 0, "exact approvals consumed");
    }

    function test_V9_priceMismatch_reverts_noCharge() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 2e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.PriceMismatch.selector, 1e18, 15e17));
        esc.pay("m", 5, uint40(block.timestamp + 1 hours), 1e18, BODY); // stale UI price for 5 events
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.PriceMismatch.selector, 2e18, 1e18));
        esc.pay("m", 4, uint40(block.timestamp + 1 hours), 2e18, BODY); // overpayment is refused too
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "nothing charged");
    }

    function test_V9_tier2Approval_tooLowFor_tier3_reverts() public {
        vm.startPrank(ALICE);
        imd.approve(address(esc), 15e17);
        vm.expectRevert();
        esc.pay("a", 10, uint40(block.timestamp + 1 hours), 2e18, BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "nothing charged");
    }

    function test_V9_refund_scalesByTier() public {
        (bytes32 o2, bytes32 r2) = _payN(ALICE, "r2", 9);
        (bytes32 o3, bytes32 r3) = _payN(BOB, "r3", 10);
        _fail(r2, 2);
        _fail(r3, 2);
        esc.refund(o2);
        esc.refund(o3);
        assertEq(imd.balanceOf(ALICE), 100e18 - 5e17, "tier 2: 1.0 back, only the 0.5 Swarm share spent");
        assertEq(imd.balanceOf(BOB), 100e18 - 5e17, "tier 3: 1.5 back, only the 0.5 Swarm share spent");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(o3); // no double refund
        assertEq(esc.totalRefunded(), 25e17, "refunded books");
    }

    /// V10: every tier sends the same 0.5 IMD, so an Intake price above it blocks every tier, before any charge.
    function test_V10_intakeAbove05_blocksEveryTier_noCharge() public {
        intake.setPrice(esc.ACTION(), address(imd), 5e17 + 1);
        uint8[3] memory n = [uint8(1), 5, 14];
        vm.startPrank(ALICE);
        for (uint256 i; i < 3; i++) {
            imd.approve(address(esc), _p(n[i]));
            vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.IntakePriceAboveShare.selector, 5e17 + 1));
            esc.pay(bytes32(i + 1), n[i], uint40(block.timestamp + 1 hours), _p(n[i]), BODY);
        }
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "nothing charged");
        assertEq(esc.totalPaid(), 0, "no order");
    }

    /// V10: the escrow's refund plus the Swarm share is exactly the price, for every event count.
    function testFuzz_V10_refundPlusSwarmIsPrice(uint8 n, uint8 how) public {
        n = uint8(bound(n, 1, 14));
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "rf", n);
        uint256 mode = how % 3;
        if (mode == 0) {
            _fail(requestId, 2);
        } else if (mode == 1) {
            vm.warp(block.timestamp + 1 hours + 1); // no report by deliverBy
        } else {
            _deliverUnverified(requestId);
            vm.warp(block.timestamp + esc.VERIFY_WINDOW() + 1);
        }
        vm.prank(BOB);
        esc.refund(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18 - 5e17, "refund == price - 0.5");
        assertEq(esc.totalRefunded() + esc.totalSwarmFunded(), _p(n), "refund + swarm == price");
        assertEq(imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2), 0, "no burn or reward on a refund");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
    }

    function testFuzz_V9_tierChargeAndSplit(uint8 n, bool deliver) public {
        n = uint8(bound(n, 1, 14));
        (bytes32 orderId, bytes32 requestId) = _payN(ALICE, "fz", n);
        uint256 p = _p(n);
        assertEq(imd.balanceOf(ALICE), 100e18 - p, "charge");
        if (deliver) {
            _deliver(requestId);
            esc.settle(orderId);
            assertEq(imd.balanceOf(TREASURY), 5e17, "swarm");
            assertEq(imd.balanceOf(BURN), (p - 5e17) / 2, "burn");
            assertEq(imd.balanceOf(W1), (p - 5e17) / 4, "w1");
            assertEq(imd.balanceOf(W1), imd.balanceOf(W2), "equal developer rewards");
            assertEq(
                imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2) + imd.balanceOf(TREASURY), p, "conserved"
            );
        } else {
            _fail(requestId, 2);
            esc.refund(orderId);
            assertEq(imd.balanceOf(ALICE), 100e18 - 5e17, "everything but the Swarm share refunded");
        }
        assertEq(imd.balanceOf(address(esc)), 0, "escrow empty");
    }

    /// V10.1: the Swarm recipient is pinned. If the Intake owner moves payTo, every payment reverts and charges nothing.
    function test_V10_1_swarmTreasuryChanged_reverts_noCharge() public {
        assertEq(esc.SWARM_TREASURY(), 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc, "pinned treasury");
        address other = address(0xBAD7EA5);
        intake.init(other, WRITER);
        vm.startPrank(ALICE);
        imd.approve(address(esc), 2e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.SwarmTreasuryChanged.selector, other));
        esc.pay("moved", 14, uint40(block.timestamp + 1 hours), 2e18, BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "payer whole");
        assertEq(imd.balanceOf(other), 0, "replacement treasury got nothing");
        assertEq(esc.totalPaid(), 0, "no order recorded");
        // Restoring the pinned treasury restores payments.
        intake.init(TREASURY, WRITER);
        _payN(ALICE, "moved", 14);
        assertEq(imd.balanceOf(TREASURY), 5e17, "pinned treasury +0.5");
    }

    function testFuzz_V10_1_anyOtherTreasury_reverts(address other, uint8 n) public {
        vm.assume(other != TREASURY);
        n = uint8(bound(n, 1, 14));
        intake.init(other, WRITER);
        vm.startPrank(ALICE);
        imd.approve(address(esc), _p(n));
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.SwarmTreasuryChanged.selector, other));
        esc.pay("fz-moved", n, uint40(block.timestamp + 1 hours), _p(n), BODY);
        vm.stopPrank();
        assertEq(imd.balanceOf(ALICE), 100e18, "payer whole");
    }
}
