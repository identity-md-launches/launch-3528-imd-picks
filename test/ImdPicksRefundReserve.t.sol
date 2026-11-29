// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Fixture} from "./utils/Fixture.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice The optional, separately funded full-refund reserve.
contract ImdPicksRefundReserveTest is Fixture {
    ImdPicksRefundReserve internal rr;
    address internal constant SPONSOR = address(0x5905);

    function setUp() public override {
        super.setUp();
        rr = new ImdPicksRefundReserve(address(esc));
        imd.mint(SPONSOR, 10e18);
        vm.startPrank(SPONSOR);
        imd.approve(address(rr), 2e18);
        rr.fund(2e18);
        vm.stopPrank();
    }

    function _refunded(address who, bytes32 cid, uint8 failStatus) internal returns (bytes32 orderId) {
        bytes32 requestId;
        (orderId, requestId) = _pay(who, cid);
        if (failStatus == 0) vm.warp(block.timestamp + 3 days + 1);
        else _fail(requestId, failStatus);
        esc.refund(orderId);
        if (failStatus == 0) vm.warp(block.timestamp + 1 days); // V8 TOPUP_GRACE
    }

    function test_V8_lateReport_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "late");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        _deliver(requestId);
        esc.refund(orderId);
        vm.warp(block.timestamp + 2 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.LateReport
            )
        );
        rr.topUp(orderId);
    }

    function test_V8_reportAfterTimeoutRefund_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "slow");
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        esc.refund(orderId);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.GracePending
            )
        );
        rr.topUp(orderId);
        _deliver(requestId);
        vm.warp(block.timestamp + 1 days);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.LateReport
            )
        );
        rr.topUp(orderId);
        assertEq(rr.available(), 2e18, "reserve protected");
    }

    function test_V8_intakeCompletedWithoutEscrowRecord_notToppedUp() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "starved");
        intake.setCallbackGas(1_000); // the callback runs out of gas: the Intake completes, the escrow sees nothing
        vm.warp(uint256(esc.getOrder(orderId).deliverBy) + 1);
        _deliver(requestId);
        esc.refund(orderId);
        vm.warp(uint256(esc.getOrder(orderId).submittedAt) + 4 days); // past the outer bound + TOPUP_GRACE (finding 13f34e47)
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.IntakeCompleted
            )
        );
        rr.topUp(orderId);
    }

    /// Launch adaptation: the factory runs constructors with no other contract in reach, so the reserve's check of
    /// its escrow moved from the constructor to first use (`checkEscrow`, run by every `fund` and `topUp`).
    function test_nonEscrow_refusedOnFirstUse() public {
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        new ImdPicksRefundReserve(address(0));
        ImdPicksRefundReserve noCode = new ImdPicksRefundReserve(address(0xBEEF));
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        noCode.checkEscrow();
        ImdPicksRefundReserve wrong = new ImdPicksRefundReserve(address(imd)); // has code, but is not the escrow
        vm.expectRevert();
        wrong.checkEscrow();
        vm.startPrank(SPONSOR);
        imd.approve(address(noCode), 1e18);
        vm.expectRevert(ImdPicksRefundReserve.NotEscrow.selector);
        noCode.fund(1e18);
        imd.approve(address(wrong), 1e18);
        vm.expectRevert();
        wrong.fund(1e18);
        vm.stopPrank();
        assertEq(imd.balanceOf(SPONSOR), 8e18, "nothing pulled by a reserve without its escrow");
    }

    function test_failedOrder_fullRefund_exactlyOneImd() public {
        bytes32 orderId = _refunded(ALICE, "f", 2);
        vm.prank(BOB); // anyone may trigger it; only the payer is paid
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "customer whole: 1 IMD paid, 1 IMD back");
        assertEq(imd.balanceOf(BOB), 100e18, "caller receives nothing");
        assertEq(imd.balanceOf(TREASURY), 5e17, "the Swarm keeps the 0.5 it was paid");
        assertEq(imd.balanceOf(BURN) + imd.balanceOf(W1) + imd.balanceOf(W2), 0, "no burn or developer share touched");
        assertEq(rr.available(), 15e17, "reserve -0.5");
        assertEq(rr.totalToppedUp(), 5e17, "counter");
    }

    function test_timeoutOrder_fullRefund() public {
        bytes32 orderId = _refunded(ALICE, "t", 0);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "whole after timeout");
    }

    function test_refusedOrder_notToppedUp() public {
        bytes32 orderId = _refunded(ALICE, "r", 1);
        vm.expectRevert(
            abi.encodeWithSelector(ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.Refused)
        );
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 995e17, "escrowed remainder only");
    }

    /// V10: a refunded 5-9 or 10-14 event order gets price - 0.5 from the escrow and 0.5 from the reserve.
    function test_V10_tiers_fullRefund_escrowPlusHalfImd() public {
        uint8[2] memory n = [uint8(9), 10];
        for (uint256 i; i < 2; i++) {
            uint256 a0 = imd.balanceOf(ALICE);
            (bytes32 orderId, bytes32 requestId) = _payN(ALICE, bytes32(i + 50), n[i]);
            _fail(requestId, 2);
            esc.refund(orderId);
            assertEq(a0 - imd.balanceOf(ALICE), 5e17, "escrow returned price - 0.5");
            assertEq(rr.topUpOf(orderId), 5e17, "top-up 0.5");
            rr.topUp(orderId);
            assertEq(imd.balanceOf(ALICE), a0, "whole: exactly the tier price back");
        }
        assertEq(rr.totalToppedUp(), 1e18, "two top-ups of 0.5");
        assertEq(rr.coverage(), 2, "1 IMD left covers two more top-ups");
        assertEq(rr.TOP_UP(), 5e17, "constant");
    }

    function test_onlyOnce() public {
        bytes32 orderId = _refunded(ALICE, "o", 2);
        rr.topUp(orderId);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.AlreadyToppedUp
            )
        );
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE), 100e18, "never more than 1 IMD back");
    }

    function test_notRefundedStates_notEligible() public {
        (bytes32 orderId, bytes32 requestId) = _pay(ALICE, "s");
        bytes memory notRefunded = abi.encodeWithSelector(
            ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.NotRefunded
        );
        vm.expectRevert(notRefunded);
        rr.topUp(orderId); // Submitted
        _fail(requestId, 2);
        vm.expectRevert(notRefunded);
        rr.topUp(orderId); // Failed, escrow not yet refunded
        (bytes32 o2, bytes32 r2) = _pay(BOB, "d");
        _deliver(r2);
        vm.expectRevert(notRefunded);
        rr.topUp(o2); // Delivered
        esc.settle(o2);
        vm.expectRevert(notRefunded);
        rr.topUp(o2); // Settled
        vm.expectRevert(notRefunded);
        rr.topUp(bytes32(uint256(42))); // unknown
    }

    function test_reserveTooLow_revertsThenWorksAfterFunding() public {
        bytes32 a = _refunded(ALICE, "1", 2);
        bytes32 b = _refunded(ALICE, "2", 2);
        bytes32 c = _refunded(BOB, "3", 0);
        bytes32 d = _refunded(BOB, "4", 2);
        rr.topUp(a);
        rr.topUp(b);
        rr.topUp(c);
        rr.topUp(d);
        bytes32 e = _refunded(ALICE, "5", 2);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksRefundReserve.ReserveTooLow.selector, 0));
        rr.topUp(e);
        vm.startPrank(SPONSOR);
        imd.approve(address(rr), 5e17);
        rr.fund(5e17);
        vm.stopPrank();
        rr.topUp(e);
        assertEq(rr.ordersToppedUp(), 5, "five orders");
        assertEq(imd.balanceOf(address(esc)), 0, "escrow untouched and empty");
    }

    function test_reentrancy_viaTokenHook_blocked() public {
        bytes32 orderId = _refunded(ALICE, "h", 2);
        imd.setHook(address(rr), abi.encodeCall(ImdPicksRefundReserve.topUp, (orderId)));
        rr.topUp(orderId);
        assertTrue(!imd.hookResult(), "re-entrant topUp failed");
        assertEq(imd.balanceOf(ALICE), 100e18, "paid once");
    }

    function test_feeOnTransfer_rejected() public {
        imd.setFee(100);
        vm.startPrank(SPONSOR);
        imd.approve(address(rr), 1e18);
        vm.expectRevert();
        rr.fund(1e18);
        vm.stopPrank();
    }

    function test_noAdminSurface() public {
        bytes4[6] memory sels = [
            bytes4(keccak256("withdraw(uint256)")),
            bytes4(keccak256("owner()")),
            bytes4(keccak256("sweep(address)")),
            bytes4(keccak256("withdraw()")),
            bytes4(keccak256("setEscrow(address)")),
            bytes4(keccak256("rescue(address,uint256)"))
        ];
        for (uint256 i; i < sels.length; i++) {
            (bool ok,) = address(rr).call(abi.encodeWithSelector(sels[i], address(this), 1));
            assertTrue(!ok, "no admin or withdraw function");
        }
    }

    function testFuzz_outcomes_neverOverRefund(uint8 n, uint256 seed) public {
        n = uint8(bound(n, 1, 12));
        uint256 aliceStart = imd.balanceOf(ALICE);
        for (uint256 i; i < n; i++) {
            uint8 s = uint8(uint256(keccak256(abi.encode(seed, i))) % 4); // 0 timeout, 1 refused, 2 failed, 3 delivered
            (bytes32 orderId, bytes32 requestId) = _pay(ALICE, bytes32(i + 1));
            if (s == 3) {
                _deliver(requestId);
                esc.settle(orderId);
                continue;
            }
            if (s == 0) vm.warp(block.timestamp + 3 days + 1);
            else _fail(requestId, s);
            esc.refund(orderId);
            (bool ok,) = address(rr).call(abi.encodeCall(ImdPicksRefundReserve.topUp, (orderId)));
            (bool again,) = address(rr).call(abi.encodeCall(ImdPicksRefundReserve.topUp, (orderId)));
            assertTrue(!again, "never twice");
            if (s == 1) assertTrue(!ok, "refusal never topped up");
        }
        uint256 spent = aliceStart - imd.balanceOf(ALICE);
        assertTrue(spent <= uint256(n) * 1e18, "never charged more than 1 IMD per order");
        assertEq(rr.available() + rr.totalToppedUp(), 2e18, "reserve conserves value");
        assertEq(imd.balanceOf(BURN), imd.balanceOf(W1) + imd.balanceOf(W2), "split untouched");
    }
}
