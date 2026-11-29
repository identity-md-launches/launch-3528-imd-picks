// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {WalletGas} from "./utils/WalletGas.sol";
import {MockIMD} from "./utils/Mocks.sol";
import {GasFloorIntake} from "./utils/GasFloorIntake.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";

/// @notice Every transaction a person or a bot sends in the IMD PICKS flow does the same at a wallet's gas
/// (the lowest limit that does not revert, as eth_estimateGas finds it) as with gas to spare.
/// The one call in the flow that forwards a fixed amount of gas and catches a failure is the Intake's
/// `complete` (the Swarm writer's transaction, which calls the escrow's `onResult`/`onFailure` under a fixed
/// stipend). It runs here against `GasFloorIntake`, which reproduces the live Intake's gas floor.
contract ImdPicksWalletGasTest is WalletGas {
    address internal constant VERIFIER = 0x3322E6DD06Ade8377F1f1BCb766f6133d7b64D69; // the brief's verifier
    address internal constant TREASURY = 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc;
    address internal constant WRITER = address(0x3217E2);
    address internal constant ALICE = address(0xA11CE);
    address internal constant KEEPER = address(0x4EE9E2);
    address internal constant FUNDER = address(0xF00D);
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;
    address internal constant W1 = 0x83027AD9d0D5374335086c539dADD1db983441B0;
    address internal constant W2 = 0xA02c46e76283677Ca4cB7cf152474477C0f40A88;
    bytes internal constant BODY = bytes('{"objective":"IMD PICKS analysis","events":[{"label":"A vs B"}]}');

    ImdPicksEscrow internal esc;
    ImdPicksRefundReserve internal rr;
    MockIMD internal imd;
    GasFloorIntake internal intake;

    function setUp() public {
        esc = new ImdPicksEscrow(VERIFIER);
        rr = new ImdPicksRefundReserve(address(esc));
        vm.etch(address(esc.IMD()), type(MockIMD).runtimeCode);
        vm.etch(address(esc.INTAKE()), type(GasFloorIntake).runtimeCode);
        imd = MockIMD(address(esc.IMD()));
        intake = GasFloorIntake(address(esc.INTAKE()));
        intake.init(TREASURY, WRITER);
        intake.setPrice(esc.ACTION(), address(imd), 5e17);
        imd.mint(ALICE, 100e18);
        imd.mint(FUNDER, 100e18);
        vm.warp(1_800_000_000);
    }

    function _price(uint8 n) internal pure returns (uint256) {
        return n >= 10 ? 2e18 : n >= 5 ? 15e17 : 1e18;
    }

    function _payData(bytes32 cid, uint8 n) internal view returns (bytes memory) {
        return abi.encodeCall(esc.pay, (cid, n, uint40(block.timestamp + 1 hours), _price(n), BODY));
    }

    function _pay(bytes32 cid, uint8 n) internal returns (bytes32 orderId, bytes32 requestId) {
        vm.prank(ALICE);
        imd.approve(address(esc), _price(n));
        vm.prank(ALICE);
        (orderId, requestId) = esc.pay(cid, n, uint40(block.timestamp + 1 hours), _price(n), BODY);
    }

    function _resultData(bytes32 requestId) internal pure returns (bytes memory) {
        bytes32 h = keccak256("report");
        return abi.encodeCall(
            GasFloorIntake.complete,
            (requestId, 0, h, "ipfs://bafyreport", abi.encode(requestId, h, "ipfs://bafyreport"))
        );
    }

    function _failureData(bytes32 requestId, uint8 s) internal pure returns (bytes memory) {
        return abi.encodeCall(
            GasFloorIntake.complete,
            (
                requestId,
                s,
                bytes32(0),
                "",
                abi.encode(requestId, uint256(s), bytes32("no-result"), uint16(0), uint16(0), bytes(""))
            )
        );
    }

    function _deliverAndVerify(bytes32 orderId, bytes32 requestId) internal {
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_resultData(requestId));
        assertTrue(ok, "complete");
        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("artifacts"));
    }

    // ------------------------------------------------------------------ customer

    function test_walletGas_pay_everyTier() public {
        uint8[6] memory ns = [uint8(1), 4, 5, 9, 10, 14];
        for (uint256 i; i < ns.length; i++) {
            vm.prank(ALICE);
            imd.approve(address(esc), _price(ns[i]));
            assertSameAtWalletGas(ALICE, address(esc), _payData(bytes32(i + 1), ns[i]));
        }
    }

    function test_walletGas_pay_largestBody() public {
        bytes memory body = new bytes(16_384);
        for (uint256 i; i < body.length; i++) {
            body[i] = "a";
        }
        vm.prank(ALICE);
        imd.approve(address(esc), 2e18);
        assertSameAtWalletGas(
            ALICE, address(esc), abi.encodeCall(esc.pay, ("big", 14, uint40(block.timestamp + 1 hours), 2e18, body))
        );
    }

    // ------------------------------------------------------------------ the Swarm writer (fixed-stipend callback)

    /// The writer's `complete` forwards a fixed 200,000 gas to `onResult` and records the outcome. At a wallet's
    /// gas the live Intake's floor keeps the stipend whole, so the escrow records the delivery exactly as with gas
    /// to spare (same Completed(delivered = true) and OrderDelivered events).
    function test_walletGas_intakeComplete_result_deliversCallback() public {
        (bytes32 orderId, bytes32 requestId) = _pay("r", 1);
        assertSameAtWalletGas(WRITER, address(intake), _resultData(requestId));
        // Nothing was left changed by the check; now run it and confirm the work it compared.
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_resultData(requestId));
        assertTrue(ok, "complete");
        assertEq(uint256(esc.getOrder(orderId).status), uint256(ImdPicksEscrow.Status.Delivered), "Delivered");
    }

    /// The same for a long URI (the callback's heaviest path) on a tier-3 order.
    function test_walletGas_intakeComplete_longUri() public {
        (, bytes32 requestId) = _pay("long", 14);
        bytes memory uri = new bytes(2048);
        for (uint256 i; i < uri.length; i++) {
            uri[i] = "a";
        }
        bytes32 h = keccak256("r");
        assertSameAtWalletGas(
            WRITER,
            address(intake),
            abi.encodeCall(
                GasFloorIntake.complete, (requestId, 0, h, string(uri), abi.encode(requestId, h, string(uri)))
            )
        );
    }

    function test_walletGas_intakeComplete_failure_deliversCallback() public {
        (bytes32 orderId, bytes32 requestId) = _pay("f", 5);
        assertSameAtWalletGas(WRITER, address(intake), _failureData(requestId, 2));
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_failureData(requestId, 2));
        assertTrue(ok, "complete");
        assertEq(uint256(esc.getOrder(orderId).status), uint256(ImdPicksEscrow.Status.Failed), "Failed");
        assertEq(esc.getOrder(orderId).failStatus, 2, "failStatus");
    }

    function test_walletGas_intakeComplete_afterTimeoutRefund_recordsFailure() public {
        (bytes32 orderId, bytes32 requestId) = _pay("tf", 1);
        vm.warp(block.timestamp + 1 hours + 1);
        esc.refund(orderId);
        assertSameAtWalletGas(WRITER, address(intake), _failureData(requestId, 2));
    }

    function test_walletGas_intakeComplete_lateResult() public {
        (, bytes32 requestId) = _pay("late", 10);
        vm.warp(block.timestamp + 2 hours);
        assertSameAtWalletGas(WRITER, address(intake), _resultData(requestId));
    }

    // ------------------------------------------------------------------ verifier and keepers

    function test_walletGas_verifyDelivery_and_settle() public {
        (bytes32 orderId, bytes32 requestId) = _pay("v", 10);
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_resultData(requestId));
        assertTrue(ok, "complete");
        assertSameAtWalletGas(
            VERIFIER, address(esc), abi.encodeCall(esc.verifyDelivery, (orderId, keccak256("report"), keccak256("a")))
        );
        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, keccak256("report"), keccak256("a"));
        assertSameAtWalletGas(KEEPER, address(esc), abi.encodeCall(esc.settle, (orderId)));
        esc.settle(orderId);
        assertEq(imd.balanceOf(BURN), 75e16, "burn");
        assertEq(imd.balanceOf(W1), 375e15, "w1");
        assertEq(imd.balanceOf(W2), 375e15, "w2");
    }

    function test_walletGas_rejectDelivery_and_refund() public {
        (bytes32 orderId, bytes32 requestId) = _pay("rej", 5);
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_resultData(requestId));
        assertTrue(ok, "complete");
        assertSameAtWalletGas(VERIFIER, address(esc), abi.encodeCall(esc.rejectDelivery, (orderId, bytes32("bad"))));
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "bad");
        assertSameAtWalletGas(KEEPER, address(esc), abi.encodeCall(esc.refund, (orderId)));
    }

    function test_walletGas_timeoutRefund() public {
        (bytes32 orderId,) = _pay("to", 14);
        vm.warp(block.timestamp + 1 hours + 1);
        assertSameAtWalletGas(ALICE, address(esc), abi.encodeCall(esc.refund, (orderId)));
    }

    function test_walletGas_unverifiedDeliveryRefund() public {
        (bytes32 orderId, bytes32 requestId) = _pay("uv", 1);
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_resultData(requestId));
        assertTrue(ok, "complete");
        vm.warp(block.timestamp + esc.VERIFY_WINDOW() + 1);
        assertSameAtWalletGas(KEEPER, address(esc), abi.encodeCall(esc.refund, (orderId)));
    }

    // ------------------------------------------------------------------ refund reserve

    function test_walletGas_reserve_fund_and_topUp() public {
        vm.prank(FUNDER);
        imd.approve(address(rr), 1e18);
        assertSameAtWalletGas(FUNDER, address(rr), abi.encodeCall(rr.fund, (1e18)));
        vm.prank(FUNDER);
        rr.fund(1e18);

        (bytes32 orderId, bytes32 requestId) = _pay("top", 5);
        vm.prank(WRITER);
        (bool ok,) = address(intake).call(_failureData(requestId, 2));
        assertTrue(ok, "complete");
        esc.refund(orderId);
        assertSameAtWalletGas(KEEPER, address(rr), abi.encodeCall(rr.topUp, (orderId)));
        uint256 before = imd.balanceOf(ALICE);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE) - before, 5e17, "top-up");
    }

    /// A no-report timeout refund's top-up, which reads the Intake after the grace: same at wallet gas.
    function test_walletGas_reserve_topUp_afterGrace() public {
        vm.prank(FUNDER);
        imd.approve(address(rr), 1e18);
        vm.prank(FUNDER);
        rr.fund(1e18);
        (bytes32 orderId,) = _pay("graceGas", 1);
        vm.warp(block.timestamp + 1 hours + 1);
        esc.refund(orderId);
        vm.warp(uint256(esc.getOrder(orderId).submittedAt) + 4 days);
        assertSameAtWalletGas(KEEPER, address(rr), abi.encodeCall(rr.topUp, (orderId)));
        uint256 before = imd.balanceOf(ALICE);
        rr.topUp(orderId);
        assertEq(imd.balanceOf(ALICE) - before, 5e17, "top-up");
    }

    /// The deliver-verify-settle path at wallet gas, composed: every step's lowest passing gas does the work.
    function test_walletGas_fullSettlePath_endState() public {
        (bytes32 orderId, bytes32 requestId) = _pay("path", 1);
        _deliverAndVerify(orderId, requestId);
        assertSameAtWalletGas(KEEPER, address(esc), abi.encodeCall(esc.settle, (orderId)));
        esc.settle(orderId);
        assertEq(uint256(esc.getOrder(orderId).status), uint256(ImdPicksEscrow.Status.Settled), "Settled");
        assertEq(imd.balanceOf(address(esc)), 0, "escrow empty");
    }
}
