// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {Base} from "./utils/Base.sol";
import {ImdPicksEscrow} from "../src/ImdPicksEscrow.sol";
import {ImdPicksRefundReserve} from "../src/ImdPicksRefundReserve.sol";
import {IERC20Min, IIntake} from "../src/Interfaces.sol";

/// @notice Runs the escrow against the real IMD token and the real Intake v2 on a local fork of
/// Ethereum Mainnet. Nothing is broadcast: the fork lives in this process only. Reported as SKIPPED unless
/// FORK_URL is set (e.g. FORK_URL=https://ethereum-rpc.publicnode.com).
contract ImdPicksEscrowForkTest is Base {
    IERC20Min internal constant IMD = IERC20Min(0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7);
    IIntake internal constant INTAKE = IIntake(0xa43e6F75ee006411F79Ac1C84120606C2330DE82);
    address internal constant BURN = 0x000000000000000000000000000000000000dEaD;
    address internal constant W1 = 0x83027AD9d0D5374335086c539dADD1db983441B0;
    address internal constant W2 = 0xA02c46e76283677Ca4cB7cf152474477C0f40A88;
    address internal constant VERIFIER = 0x3322E6DD06Ade8377F1f1BCb766f6133d7b64D69; // the reserve's checkEscrow requires it
    address internal constant CUSTOMER = address(0xC0FFEE);
    address internal constant TIER_CUSTOMER = address(0x71E2);
    address internal constant INTAKE_OWNER = 0x047F606fD5b2BaA5f5C6c4aB8958E45CB6B054B7;

    ImdPicksEscrow internal esc;
    bool internal on;
    address internal treasury;
    address internal writer;

    function setUp() public {
        string memory url = vm.envOr("FORK_URL", string(""));
        if (bytes(url).length == 0) return;
        uint256 blk = vm.envOr("FORK_BLOCK", uint256(0));
        if (blk == 0) vm.createSelectFork(url);
        else vm.createSelectFork(url, blk);
        on = true;
        esc = new ImdPicksEscrow(VERIFIER);
        treasury = INTAKE.payTo();
        writer = INTAKE.writer();
        // Fund a fresh customer with 3 IMD from the Swarm treasury (fork-local impersonation).
        vm.prank(treasury);
        IMD.transfer(CUSTOMER, 3e18);
        vm.prank(treasury);
        IMD.transfer(TIER_CUSTOMER, 10e18);
    }

    /// @dev Launch audit fix (finding 0dfd646d): without a fork these tests used to return early and count as
    /// PASSED with no assertion run. They now report SKIPPED, so an offline result never claims the fork checks.
    function _skipped() internal returns (bool) {
        if (on) return false;
        vm.skip(true);
        return true;
    }

    function _pay(bytes32 cid) internal returns (bytes32 orderId, bytes32 requestId) {
        vm.startPrank(CUSTOMER);
        IMD.approve(address(esc), 1e18);
        (orderId, requestId) = esc.pay(
            cid, 4, uint40(block.timestamp + 1 hours), 1e18, bytes('{"objective":"IMD PICKS fork test","events":[]}')
        );
        vm.stopPrank();
    }

    function test_fork_realTokenAndIntake_settle() public {
        if (_skipped()) return;
        assertEq(INTAKE.priceOf(esc.ACTION(), address(IMD)), 5e17, "live Intake price is 0.5 IMD");
        uint256 t0 = IMD.balanceOf(treasury);
        uint256 b0 = IMD.balanceOf(BURN);
        uint256 w10 = IMD.balanceOf(W1);
        uint256 w20 = IMD.balanceOf(W2);
        (bytes32 orderId, bytes32 requestId) = _pay("fork-1");
        assertEq(IMD.balanceOf(CUSTOMER), 2e18, "customer paid exactly 1 IMD");
        assertEq(IMD.balanceOf(treasury), t0 + 5e17, "Swarm treasury +0.5");
        assertEq(IMD.balanceOf(address(esc)), 5e17, "escrow 0.5");
        assertEq(IMD.allowance(address(esc), address(INTAKE)), 0, "allowance cleared");

        bytes32 h = keccak256("report.json");
        vm.prank(writer);
        INTAKE.complete(requestId, 0, h, "ipfs://bafyforktest", abi.encode(requestId, h, "ipfs://bafyforktest"));
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(uint256(o.status), 2, "Delivered through the real Intake callback and stipend");
        assertEq(o.resultHash, h, "result hash");

        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, h, keccak256("artifacts")); // the brief's verifier
        esc.settle(orderId);
        assertEq(IMD.balanceOf(BURN), b0 + 25e16, "burn +0.25");
        assertEq(IMD.balanceOf(W1), w10 + 125e15, "w1 +0.125");
        assertEq(IMD.balanceOf(W2), w20 + 125e15, "w2 +0.125");
        assertEq(IMD.balanceOf(address(esc)), 0, "escrow empty");
    }

    function test_fork_realIntake_failure_refund() public {
        if (_skipped()) return;
        (bytes32 orderId, bytes32 requestId) = _pay("fork-2");
        vm.prank(writer);
        INTAKE.complete(
            requestId,
            2,
            bytes32(0),
            "",
            abi.encode(requestId, uint256(2), bytes32("no result"), uint16(3), uint16(1), bytes(""))
        );
        assertEq(uint256(esc.getOrder(orderId).status), 3, "Failed via the real failure hook");
        esc.refund(orderId);
        assertEq(IMD.balanceOf(CUSTOMER), 25e17, "0.5 refunded");
    }

    function test_fork_refusedOrder_onlyRefund_noSecondCharge() public {
        if (_skipped()) return;
        (bytes32 orderId, bytes32 first) = _pay("fork-3");
        vm.prank(writer);
        INTAKE.complete(
            first, 1, bytes32(0), "", abi.encode(first, uint256(1), bytes32("refused"), uint16(0), uint16(0), bytes(""))
        );
        uint256 before = IMD.balanceOf(CUSTOMER);
        vm.startPrank(CUSTOMER);
        IMD.approve(address(esc), 5e17);
        (bool reran,) = address(esc).call(abi.encodeWithSignature("retry(bytes32,bytes)", orderId, bytes("{}")));
        vm.stopPrank();
        assertTrue(!reran, "no paid re-run");
        assertEq(IMD.balanceOf(CUSTOMER), before, "nothing more charged");
        esc.refund(orderId);
        assertEq(IMD.balanceOf(CUSTOMER), before + 5e17, "0.5 refunded");
        assertEq(IMD.balanceOf(address(esc)), 0, "escrow empty");
    }

    function test_fork_tokenFacts() public {
        if (_skipped()) return;
        (bool ok, bytes memory ret) = address(IMD).staticcall(abi.encodeWithSignature("decimals()"));
        assertTrue(ok && abi.decode(ret, (uint8)) == 18, "decimals 18");
        (ok,) = address(IMD).staticcall(abi.encodeWithSignature("burn(uint256)", 1));
        assertTrue(!ok, "no burn(uint256)");
        vm.prank(treasury);
        (ok,) = address(IMD).call(abi.encodeWithSignature("transfer(address,uint256)", address(0), 1));
        assertTrue(!ok, "transfer to address(0) reverts, so the dead address is the burn");
        (ok,) = address(IMD).staticcall(abi.encodeWithSignature("DOMAIN_SEPARATOR()"));
        assertTrue(!ok, "no EIP-2612 permit: approval is a separate exact-amount transaction");
    }

    // ------------------------------------------------------------ audit round V (2026-11-28)

    /// V-1 against the real Intake: completing request A with args that name an open request B
    /// does not deliver B (the real Intake forwards status-0 args unchecked).
    function test_fork_V1_resultArgsNamingAnotherRequest_ignored() public {
        if (_skipped()) return;
        (bytes32 orderA, bytes32 reqA) = _pay("fork-v1-a");
        (bytes32 orderB, bytes32 reqB) = _pay("fork-v1-b");
        bytes32 h = keccak256("x");
        vm.prank(writer);
        INTAKE.complete(reqA, 0, h, "ipfs://x", abi.encode(reqB, h, "ipfs://x"));
        assertEq(uint256(esc.getOrder(orderB).status), 1, "B still Submitted");
        assertEq(uint256(esc.getOrder(orderA).status), 1, "A untouched");
        vm.prank(writer);
        INTAKE.complete(reqB, 0, h, "ipfs://b", abi.encode(reqB, h, "ipfs://b"));
        assertEq(uint256(esc.getOrder(orderB).status), 2, "B delivered by its own completion");
    }

    /// Settlement failure mode: the Intake owner lowers the stipend so the callback starves. The
    /// write still succeeds, the order stays Submitted and the timeout refund recovers the escrow.
    function test_fork_starvedCallback_timeoutRefund() public {
        if (_skipped()) return;
        (bytes32 orderId, bytes32 requestId) = _pay("fork-starve");
        vm.prank(INTAKE_OWNER);
        (bool ok,) = address(INTAKE).call(abi.encodeWithSignature("setCallbackGas(uint64)", uint64(5_000)));
        assertTrue(ok, "owner can lower the stipend on the fork");
        bytes32 h = keccak256("r");
        vm.prank(writer);
        INTAKE.complete(requestId, 0, h, "ipfs://r", abi.encode(requestId, h, "ipfs://r"));
        assertEq(uint256(esc.getOrder(orderId).status), 1, "callback starved: still Submitted");
        vm.expectRevert(ImdPicksEscrow.NotRefundable.selector);
        esc.refund(orderId);
        vm.warp(block.timestamp + 3 days + 1);
        esc.refund(orderId);
        assertEq(IMD.balanceOf(CUSTOMER), 25e17, "0.5 back after the timeout");
    }

    /// Full-refund option with the real token: the reserve tops a failed order up to the full 1 IMD.
    function test_fork_refundReserve_fullRefund() public {
        if (_skipped()) return;
        ImdPicksRefundReserve rr = new ImdPicksRefundReserve(address(esc));
        vm.startPrank(treasury);
        IMD.approve(address(rr), 1e18);
        rr.fund(1e18);
        vm.stopPrank();
        (bytes32 orderId, bytes32 requestId) = _pay("fork-reserve");
        vm.prank(writer);
        INTAKE.complete(
            requestId,
            2,
            bytes32(0),
            "",
            abi.encode(requestId, uint256(2), bytes32("no result"), uint16(3), uint16(1), bytes(""))
        );
        esc.refund(orderId);
        uint256 g = gasleft();
        rr.topUp(orderId);
        emit log_named_uint("gas topUp (real IMD)", g - gasleft());
        assertEq(IMD.balanceOf(CUSTOMER), 3e18, "customer whole: 1 IMD back");
        assertEq(rr.available(), 5e17, "reserve -0.5");
    }

    /// Gas figures on the real token and Intake (cold storage, as a first customer would see).
    function test_fork_gasFigures() public {
        if (_skipped()) return;
        vm.startPrank(CUSTOMER);
        uint256 g = gasleft();
        // V9.1: approve exactly the 14-event tier price (2 IMD), as the checkout does.
        uint256 price14 = esc.priceFor(14);
        assertEq(price14, 2e18, "tier 3 price");
        IMD.approve(address(esc), price14);
        emit log_named_uint("gas approve 2 IMD", g - gasleft());
        bytes memory body = new bytes(7_100); // the 14-event brief is about 7.1 KB
        for (uint256 i; i < body.length; i++) {
            body[i] = "a";
        }
        g = gasleft();
        (bytes32 orderId, bytes32 requestId) = esc.pay("fork-gas", 14, uint40(block.timestamp + 1 hours), price14, body);
        emit log_named_uint("gas pay (14 events, 7.1 KB body; excl. calldata)", g - gasleft());
        vm.stopPrank();
        bytes32 h = keccak256("r");
        vm.prank(writer);
        g = gasleft();
        INTAKE.complete(requestId, 0, h, "ipfs://bafyreport", abi.encode(requestId, h, "ipfs://bafyreport"));
        emit log_named_uint("gas Intake.complete incl. onResult (paid by the Swarm writer)", g - gasleft());
        g = gasleft();
        vm.prank(VERIFIER);
        esc.verifyDelivery(orderId, h, keccak256("artifacts"));
        emit log_named_uint("gas verifyDelivery (keeper)", g - gasleft());
        g = gasleft();
        esc.settle(orderId);
        emit log_named_uint("gas settle (keeper)", g - gasleft());
        (bytes32 o2, bytes32 r2) = _pay("fork-gas-2");
        vm.prank(writer);
        INTAKE.complete(
            r2, 2, bytes32(0), "", abi.encode(r2, uint256(2), bytes32("x"), uint16(0), uint16(0), bytes(""))
        );
        g = gasleft();
        esc.refund(o2);
        emit log_named_uint("gas refund (keeper or customer)", g - gasleft());
        emit log_named_uint("escrow runtime bytes", address(esc).code.length);
    }

    /// V10: every tier buys the real Intake job with exactly 0.5 IMD and settles the exact remainder split.
    function test_fork_V10_tiers_realIntake_settle() public {
        if (_skipped()) return;
        uint8[3] memory n = [uint8(1), 5, 14];
        uint256[3] memory p = [uint256(1e18), 15e17, 2e18];
        for (uint256 i; i < 3; i++) {
            uint256 t0 = IMD.balanceOf(treasury);
            uint256 b0 = IMD.balanceOf(BURN);
            uint256 w10 = IMD.balanceOf(W1);
            uint256 w20 = IMD.balanceOf(W2);
            uint256 c0 = IMD.balanceOf(TIER_CUSTOMER);
            vm.startPrank(TIER_CUSTOMER);
            IMD.approve(address(esc), p[i]);
            (bytes32 orderId, bytes32 requestId) = esc.pay(
                bytes32(i + 100),
                n[i],
                uint40(block.timestamp + 1 hours),
                p[i],
                bytes('{"objective":"IMD PICKS V10 fork tier","events":[]}')
            );
            vm.stopPrank();
            assertEq(c0 - IMD.balanceOf(TIER_CUSTOMER), p[i], "exact tier charge");
            assertEq(IMD.balanceOf(treasury) - t0, 5e17, "Swarm funded with exactly 0.5 IMD, the live job price");
            assertEq(IMD.allowance(address(esc), address(INTAKE)), 0, "allowance cleared");
            assertEq(IMD.allowance(TIER_CUSTOMER, address(esc)), 0, "exact approval consumed");
            bytes32 h = keccak256(abi.encode("tier", i));
            vm.prank(writer);
            INTAKE.complete(requestId, 0, h, "ipfs://bafytier", abi.encode(requestId, h, "ipfs://bafytier"));
            vm.prank(VERIFIER);
            esc.verifyDelivery(orderId, h, keccak256("artifacts"));
            esc.settle(orderId);
            assertEq(IMD.balanceOf(BURN) - b0, (p[i] - 5e17) / 2, "burn: 0.25 / 0.5 / 0.75");
            assertEq(IMD.balanceOf(W1) - w10, (p[i] - 5e17) / 4, "w1: 0.125 / 0.25 / 0.375");
            assertEq(IMD.balanceOf(W2) - w20, (p[i] - 5e17) / 4, "w2: 0.125 / 0.25 / 0.375");
            assertEq(c0 - IMD.balanceOf(TIER_CUSTOMER), p[i], "nothing refunded on a delivered order");
        }
        assertEq(IMD.balanceOf(address(esc)), 0, "escrow empty");
    }

    /// V10: a failed 10-14 event order on the real Intake refunds 1.5 IMD; the Swarm keeps exactly 0.5.
    function test_fork_V10_tier3_failure_refund() public {
        if (_skipped()) return;
        uint256 c0 = IMD.balanceOf(TIER_CUSTOMER);
        vm.startPrank(TIER_CUSTOMER);
        IMD.approve(address(esc), 2e18);
        (bytes32 orderId, bytes32 requestId) = esc.pay(
            "t3fail",
            12,
            uint40(block.timestamp + 1 hours),
            2e18,
            bytes('{"objective":"IMD PICKS V10 fork refund","events":[]}')
        );
        vm.stopPrank();
        vm.prank(writer);
        INTAKE.complete(
            requestId,
            2,
            bytes32(0),
            "",
            abi.encode(requestId, uint256(2), bytes32("x"), uint16(0), uint16(0), bytes(""))
        );
        esc.refund(orderId);
        assertEq(c0 - IMD.balanceOf(TIER_CUSTOMER), 5e17, "only the 0.5 Swarm share was spent");
        assertEq(esc.totalRefunded(), 15e17, "1.5 refunded");
    }

    /// V10.1: the pinned Swarm treasury is the live Intake's payTo; if the Intake owner moves it, pay reverts.
    function test_fork_V10_1_pinnedTreasury_and_payToChange_reverts() public {
        if (_skipped()) return;
        assertEq(esc.SWARM_TREASURY(), INTAKE.payTo(), "pinned treasury == live Intake payTo");
        address other = address(0xBAD7EA5);
        vm.prank(INTAKE_OWNER);
        (bool ok,) = address(INTAKE).call(abi.encodeWithSignature("setPayTo(address)", other));
        assertTrue(ok, "owner setPayTo on the fork");
        assertEq(INTAKE.payTo(), other, "moved on the fork");
        uint256 c0 = IMD.balanceOf(CUSTOMER);
        vm.startPrank(CUSTOMER);
        IMD.approve(address(esc), 1e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.SwarmTreasuryChanged.selector, other));
        esc.pay(
            "fork-moved",
            4,
            uint40(block.timestamp + 1 hours),
            1e18,
            bytes('{"objective":"IMD PICKS fork test","events":[]}')
        );
        vm.stopPrank();
        assertEq(IMD.balanceOf(CUSTOMER), c0, "customer whole");
        assertEq(IMD.balanceOf(other), 0, "replacement got nothing");
    }

    // ------------------------------------------------------------ launch adaptation (audit of the imported code)

    function _fundedReserve() internal returns (ImdPicksRefundReserve rr) {
        rr = new ImdPicksRefundReserve(address(esc));
        rr.checkEscrow();
        vm.startPrank(TIER_CUSTOMER);
        IMD.approve(address(rr), 2e18);
        rr.fund(2e18);
        vm.stopPrank();
    }

    /// Finding f44a20ff against the real Intake: the permissionless timeout refund runs first, the Swarm's failure
    /// (status 2) is reported afterwards. The escrow records it and the reserve makes the customer whole.
    function test_fork_launch_failureAfterTimeoutRefund_recorded_toppedUp() public {
        if (_skipped()) return;
        ImdPicksRefundReserve rr = _fundedReserve();
        uint256 c0 = IMD.balanceOf(CUSTOMER);
        (bytes32 orderId, bytes32 requestId) = _pay("fork-late-failure");
        vm.warp(block.timestamp + 1 hours + 1);
        esc.refund(orderId);
        vm.prank(writer);
        INTAKE.complete(
            requestId,
            2,
            bytes32(0),
            "",
            abi.encode(requestId, uint256(2), bytes32("job-failed"), uint16(0), uint16(0), bytes(""))
        );
        ImdPicksEscrow.Order memory o = esc.getOrder(orderId);
        assertEq(uint256(o.status), 5, "still Refunded");
        assertEq(uint256(o.failStatus), 2, "failure recorded inside the live callback stipend");
        assertEq(IMD.balanceOf(address(esc)), 0, "no funds moved by the callback");
        rr.topUp(orderId);
        assertEq(IMD.balanceOf(CUSTOMER), c0, "customer made whole: 0.5 escrow + 0.5 reserve");
    }

    /// Finding 98720c13 against the real Intake: a report delivered on time and rejected by the verifier refunds the
    /// escrowed remainder, and the reserve refuses the top-up.
    function test_fork_launch_rejectedDelivery_notToppedUp() public {
        if (_skipped()) return;
        ImdPicksRefundReserve rr = _fundedReserve();
        uint256 c0 = IMD.balanceOf(CUSTOMER);
        (bytes32 orderId, bytes32 requestId) = _pay("fork-rejected");
        bytes32 h = keccak256("report");
        vm.prank(writer);
        INTAKE.complete(requestId, 0, h, "ipfs://bafyreport", abi.encode(requestId, h, "ipfs://bafyreport"));
        vm.prank(VERIFIER);
        esc.rejectDelivery(orderId, "report-schema-invalid"); // the brief's verifier
        esc.refund(orderId);
        vm.expectRevert(
            abi.encodeWithSelector(
                ImdPicksRefundReserve.NotEligible.selector, ImdPicksRefundReserve.Ineligible.ReportDelivered
            )
        );
        rr.topUp(orderId);
        assertEq(c0 - IMD.balanceOf(CUSTOMER), 5e17, "the payer paid the Swarm share");
        assertEq(rr.available(), 2e18, "reserve untouched");
    }

    /// Finding 01d76ce7 against the real Intake: a 14-event order with a 10-minute deadline charges nothing.
    function test_fork_launch_shortDeadline_reverts_noCharge() public {
        if (_skipped()) return;
        uint256 c0 = IMD.balanceOf(TIER_CUSTOMER);
        uint40 by = uint40(block.timestamp + 10 minutes);
        vm.startPrank(TIER_CUSTOMER);
        IMD.approve(address(esc), 2e18);
        vm.expectRevert(abi.encodeWithSelector(ImdPicksEscrow.BadDeadline.selector, uint256(by)));
        esc.pay("short", 14, by, 2e18, bytes('{"objective":"IMD PICKS fork test","events":[]}'));
        vm.stopPrank();
        assertEq(IMD.balanceOf(TIER_CUSTOMER), c0, "nothing charged");
    }

    /// The launch's fixed facts, read from Mainnet: the pinned treasury is the Intake's payTo, the Intake sells the
    /// job for exactly the Swarm share, and its callback stipend covers both callbacks.
    function test_fork_launch_liveFacts() public {
        if (_skipped()) return;
        assertEq(INTAKE.payTo(), esc.SWARM_TREASURY(), "official Intake treasury == pinned SWARM_TREASURY");
        assertEq(INTAKE.priceOf(esc.ACTION(), address(IMD)), esc.SWARM_SHARE(), "Intake price == Swarm share");
        assertTrue(INTAKE.callbackGas() >= 100_000, "callback stipend");
        assertEq(esc.WALLET_1(), W1, "developer wallet 1");
        assertEq(esc.WALLET_2(), W2, "developer wallet 2");
    }
}
