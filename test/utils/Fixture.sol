// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./Base.sol";
import {MockIMD, MockIntake} from "./Mocks.sol";
import {ImdPicksEscrow} from "../../src/ImdPicksEscrow.sol";

/// @notice Places the mocks at the escrow's constant IMD and Intake addresses and deploys the escrow.
abstract contract Fixture is Base {
    ImdPicksEscrow internal esc;
    MockIMD internal imd;
    MockIntake internal intake;
    address internal constant TREASURY = 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc; // pinned SWARM_TREASURY
    address internal constant WRITER = address(0x3217E2);
    address internal constant ALICE = address(0xA11CE);
    address internal constant BOB = address(0xB0B);
    address internal constant VERIFIER = 0x3322E6DD06Ade8377F1f1BCb766f6133d7b64D69; // the brief's verifier
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;
    address internal constant W1 = 0x83027AD9d0D5374335086c539dADD1db983441B0;
    address internal constant W2 = 0xA02c46e76283677Ca4cB7cf152474477C0f40A88;
    bytes internal constant BODY = bytes('{"objective":"IMD PICKS analysis","events":[{"label":"A vs B"}]}');

    function setUp() public virtual {
        esc = new ImdPicksEscrow(VERIFIER);
        vm.etch(address(esc.IMD()), type(MockIMD).runtimeCode);
        vm.etch(address(esc.INTAKE()), type(MockIntake).runtimeCode);
        imd = MockIMD(address(esc.IMD()));
        intake = MockIntake(address(esc.INTAKE()));
        intake.init(TREASURY, WRITER);
        intake.setPrice(esc.ACTION(), address(imd), 5e17);
        imd.mint(ALICE, 100e18);
        imd.mint(BOB, 100e18);
        vm.warp(1_800_000_000);
    }

    function _pay(address who, bytes32 cid) internal returns (bytes32 orderId, bytes32 requestId) {
        vm.startPrank(who);
        imd.approve(address(esc), 1e18);
        (orderId, requestId) = esc.pay(cid, 1, uint40(block.timestamp + 1 hours), _p(1), BODY);
        vm.stopPrank();
    }

    /// @dev Intake delivery followed by the verifier's artifact attestation (the V8.1 gate), when the order is Delivered.
    function _deliver(bytes32 requestId) internal {
        _deliverUnverified(requestId);
        bytes32 orderId = esc.orderOfRequest(requestId);
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        if (o.status == ImdPicksEscrow.Status.Delivered && o.verifiedAt == 0) {
            vm.prank(VERIFIER);
            esc.verifyDelivery(orderId, o.resultHash, keccak256("artifacts"));
        }
    }

    function _deliverUnverified(bytes32 requestId) internal {
        vm.prank(WRITER);
        intake.complete(
            requestId,
            0,
            keccak256("report"),
            "ipfs://bafyreport",
            abi.encode(requestId, keccak256("report"), "ipfs://bafyreport")
        );
    }

    function _fail(bytes32 requestId, uint8 status) internal {
        vm.prank(WRITER);
        intake.complete(
            requestId,
            status,
            bytes32(0),
            "",
            abi.encode(requestId, uint256(status), bytes32("no-result"), uint16(0), uint16(0), bytes(""))
        );
    }

    /// @dev V9 tier price computed independently of the contract (so expectRevert never meets a priceFor call).
    function _p(uint256 n) internal pure returns (uint256) {
        return n >= 10 ? 2e18 : n >= 5 ? 15e17 : 1e18;
    }

    /// @dev Pays an order of `n` events at its tier price with an exact approval.
    function _payN(address who, bytes32 cid, uint8 n) internal returns (bytes32 orderId, bytes32 requestId) {
        vm.startPrank(who);
        imd.approve(address(esc), _p(n));
        (orderId, requestId) = esc.pay(cid, n, uint40(block.timestamp + 1 hours), _p(n), BODY);
        vm.stopPrank();
    }

    function _status(bytes32 orderId) internal view returns (uint256) {
        return uint256(esc.getOrder(orderId).status);
    }
}
