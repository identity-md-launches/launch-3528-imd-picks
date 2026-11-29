// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20Min} from "./Interfaces.sol";
import {ImdPicksEscrow} from "./ImdPicksEscrow.sol";
import {IIntake} from "./Interfaces.sol";

/// @title IMD PICKS full-refund reserve (optional, separately funded)
/// @notice The escrow can only return the escrowed remainder of the price it holds: the Swarm share (V10: always 0.5 IMD) is
/// forwarded to the Swarm treasury by the Intake when the job opens, and no contract can take it back. This reserve is
/// the separately funded way to make a customer whole. Anyone may fund it with IMD; for every escrow
/// order that ended in a refund because the Swarm FAILED (Intake status 2) or sent nothing within the
/// escrow's timeout, `topUp` pays the order's payer the missing Swarm share (V10: exactly 0.5 IMD for every tier),
/// once, from this reserve.
///
/// - It never touches the escrow, the burn share, the developer shares or another order's funds: it
///   spends only IMD sent to this contract.
/// - It pays only the payer recorded in the escrow, at most once per order, exactly the 0.5 IMD Swarm share, so the
///   customer's total refund is exactly the tier price paid, never more.
/// - Refusals (Intake status 1, the plane declined the ask before any work) are not topped up: a caller
///   could otherwise pay with a deliberately invalid body and move reserve IMD to the Swarm treasury for
///   the price of gas. The customer still receives the escrowed remainder.
/// - There is no owner, no admin, no withdraw, no sweep and no setter. IMD sent here can only ever leave
///   as a top-up to a refunded payer. Fund it in amounts you accept never to recover.
/// - V8: a late report (the Swarm delivered after the order's deadline) that is recorded before the top-up is not
///   topped up: the customer holds the report, labelled late, and gets the escrowed remainder back. A refund for
///   "no report at all" is topped up only once TOPUP_GRACE has passed after both the timeout refund and the escrow's
///   outer delivery bound (submittedAt + MAX_DELIVERY_WINDOW, 3 days after payment), so a payer-shortened deadline does
///   not shorten the wait, and only while the Intake still records the request as not completed. Revision fix
///   (finding 13f34e47): Intake requests never expire, so a report (or refusal) the Swarm sends more than
///   MAX_DELIVERY_WINDOW + TOPUP_GRACE (4 days) after payment can still be recorded on an order already topped up;
///   the reserve cannot take a top-up back. That residual is accepted: closing it fully would remove the top-up for
///   jobs the Swarm silently drops, which is the requester's decision.
/// - A Swarm failure the Intake completes WITHOUT a callback (status != 0 with empty args, or a callback that reverted
///   or ran out of gas) leaves the order with no recorded outcome; after its timeout refund the reserve sees only
///   `completed == true` and cannot tell a failure from a delivery, so it refuses the top-up (IntakeCompleted). The
///   status-2 top-up therefore requires the Intake writer to send failure args (requestId, status); see
///   docs/ACTIVATION.md, "Refund reserve operations".
/// - Launch audit fix (finding 98720c13): an order whose report the Swarm DID deliver on time (`resultHash` set), and
///   which then refunded because the verifier rejected it or did not attest it within the escrow's window, is not
///   topped up. The report's URI is public from the delivery, and the verifier rejects whenever the body the payer
///   chose disagrees with the order, so a top-up there would let a payer take the report at no cost and move reserve
///   IMD to the Swarm treasury for the price of gas. The customer still receives the escrowed remainder.
/// - When the reserve holds less than the order's top-up, `topUp` reverts and the order stays eligible until the
///   reserve is funded again.
contract ImdPicksRefundReserve {
    IERC20Min public constant IMD = IERC20Min(0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7);
    /// @notice V10: the top-up is the order's Swarm share, which the escrow cannot return: 0.5 IMD for every tier.
    uint256 public constant TOP_UP = 5e17;
    /// @notice V8: wait after a no-report timeout refund before a top-up, so a slow report is recorded first.
    uint256 public constant TOPUP_GRACE = 1 days;
    /// @notice The escrow's outer delivery bound (ImdPicksEscrow.MAX_DELIVERY_WINDOW, checked by `checkEscrow`).
    uint256 public constant ESCROW_MAX_DELIVERY_WINDOW = 3 days;
    /// @notice The brief's immutable verifier, which `checkEscrow` requires the escrow to carry.
    address public constant VERIFIER = 0x3322E6DD06Ade8377F1f1BCb766f6133d7b64D69;

    /// @notice The escrow whose refunded orders this reserve tops up (set once, at deployment).
    ImdPicksEscrow public immutable ESCROW;

    mapping(bytes32 orderId => bool) public toppedUp;
    uint256 public totalFunded; // IMD received through fund(); direct transfers count as reserve too
    uint256 public totalToppedUp;
    uint256 public ordersToppedUp;

    uint256 private _lock = 1;

    enum Ineligible {
        None, // eligible
        NotRefunded, // the order is not (yet) refunded by the escrow
        Refused, // Intake status 1: no top-up by design
        AlreadyToppedUp,
        LateReport, // V8: a report was delivered after the deadline; the customer holds it
        GracePending, // V8: no-report refund younger than TOPUP_GRACE
        IntakeCompleted, // V8: the Intake completed the request although the escrow saw no outcome
        ReportDelivered // the Swarm delivered a report on time; it was rejected or not attested (payer keeps the report)
    }

    event ReserveFunded(address indexed from, uint256 amount);
    event RefundToppedUp(bytes32 indexed orderId, address indexed payer, uint256 amount);

    error Reentrancy();
    error NotEscrow();
    error NotEligible(Ineligible why);
    error ReserveTooLow(uint256 available);
    error ZeroAmount();
    error TokenTransferMismatch(uint256 expected, uint256 actual);
    error TokenCallFailed();

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    /// @param escrow The ImdPicksEscrow deployed in the same authorized deployment. The launch factory runs this
    /// constructor without any other contract in reach, so it only stores the address; the escrow's constants are
    /// read back by `checkEscrow` on every `fund` and `topUp`, and a contract with any other token, split, recipient,
    /// verifier, Intake or treasury is refused there, before this reserve accepts or pays a single wei. A hostile
    /// look-alike can still answer every read, so the guarantee rests on the deployment binding this argument to the
    /// ImdPicksEscrow deployed in the same launch.
    constructor(address escrow) {
        if (escrow == address(0)) revert NotEscrow();
        ESCROW = ImdPicksEscrow(escrow);
    }

    /// @notice Reverts unless `ESCROW` is a deployed ImdPicksEscrow with the IMD token, engine version, Swarm share
    /// and tier prices this reserve was written for (the check the constructor made before the launch adaptation).
    function checkEscrow() public view {
        ImdPicksEscrow e = ESCROW;
        if (address(e).code.length == 0) revert NotEscrow();
        if (
            address(e.IMD()) != address(IMD) || e.ENGINE_VERSION() != 10 || e.SWARM_SHARE() != TOP_UP
                || e.priceFor(1) != 1e18 || e.priceFor(4) != 1e18 || e.priceFor(5) != 15e17 || e.priceFor(9) != 15e17
                || e.priceFor(10) != 2e18 || e.priceFor(14) != 2e18
        ) revert NotEscrow();
        // Revision fix (finding 55cc31e8): the recipients, verifier, Intake, treasury, deadline bound and split too.
        if (
            e.WALLET_1() != 0x83027AD9d0D5374335086c539dADD1db983441B0
                || e.WALLET_2() != 0xA02c46e76283677Ca4cB7cf152474477C0f40A88
                || e.BURN() != 0x000000000000000000000000000000000000dEaD
                || address(e.INTAKE()) != 0xa43e6F75ee006411F79Ac1C84120606C2330DE82
                || e.SWARM_TREASURY() != 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc || e.VERIFIER() != VERIFIER
                || e.MAX_DELIVERY_WINDOW() != ESCROW_MAX_DELIVERY_WINDOW
        ) revert NotEscrow();
        _checkSplit(e, 1e18, 25e16, 125e15);
        _checkSplit(e, 15e17, 5e17, 25e16);
        _checkSplit(e, 2e18, 75e16, 375e15);
    }

    function _checkSplit(ImdPicksEscrow e, uint256 price, uint256 burn, uint256 dev) private view {
        (uint256 s, uint256 b, uint256 w1, uint256 w2) = e.splitOf(price);
        if (s != TOP_UP || b != burn || w1 != dev || w2 != dev) revert NotEscrow();
    }

    /// @notice IMD this reserve can pay out now.
    function available() public view returns (uint256) {
        return IMD.balanceOf(address(this));
    }

    /// @notice V10: the top-up an order receives: the 0.5 IMD Swarm share (the same for every tier).
    function topUpOf(bytes32) public pure returns (uint256) {
        return TOP_UP;
    }

    /// @notice V10 disclosure: how many top-ups (of any tier) the reserve can pay right now.
    function coverage() external view returns (uint256 orders) {
        return available() / TOP_UP;
    }

    /// @notice Whether `topUp(orderId)` is allowed by the order's state (the reserve balance aside).
    function eligibility(bytes32 orderId) public view returns (Ineligible why, address payer) {
        ImdPicksEscrow.Order memory o = ESCROW.getOrder(orderId);
        if (toppedUp[orderId]) return (Ineligible.AlreadyToppedUp, o.payer);
        if (o.status != ImdPicksEscrow.Status.Refunded) return (Ineligible.NotRefunded, o.payer);
        if (o.failStatus == 1) return (Ineligible.Refused, o.payer);
        // A report delivered on time, then rejected or left unattested: the payer holds it (see the header).
        if (o.resultHash != bytes32(0)) return (Ineligible.ReportDelivered, o.payer);
        if (o.failStatus >= 2) return (Ineligible.None, o.payer); // Swarm failure or no artifact from the Intake
        if (o.lateResultHash != bytes32(0)) return (Ineligible.LateReport, o.payer);
        // Revision fix (finding 13f34e47): wait TOPUP_GRACE after the later of the refund and the escrow's outer
        // delivery bound, so a payer-chosen short deadline cannot shorten the wait for a slow report.
        uint256 bound = uint256(o.submittedAt) + ESCROW_MAX_DELIVERY_WINDOW;
        if (bound < o.finalizedAt) bound = o.finalizedAt;
        if (block.timestamp < bound + TOPUP_GRACE) return (Ineligible.GracePending, o.payer);
        (,,, bool completed) = IIntake(address(ESCROW.INTAKE())).requests(o.requestId);
        if (completed) return (Ineligible.IntakeCompleted, o.payer);
        return (Ineligible.None, o.payer);
    }

    /// @notice Adds `amount` IMD to the reserve (approve this contract first). Not withdrawable.
    function fund(uint256 amount) external nonReentrant {
        checkEscrow();
        if (amount == 0) revert ZeroAmount();
        uint256 before = IMD.balanceOf(address(this));
        _call(abi.encodeCall(IERC20Min.transferFrom, (msg.sender, address(this), amount)));
        uint256 got = IMD.balanceOf(address(this)) - before;
        if (got != amount) revert TokenTransferMismatch(amount, got);
        totalFunded += amount;
        emit ReserveFunded(msg.sender, amount);
    }

    /// @notice Pays the payer of a failed or timed-out, refunded order the 0.5 IMD Swarm share. Anyone
    /// may call it (the indexer's keeper does); the IMD only ever goes to the order's payer.
    function topUp(bytes32 orderId) external nonReentrant {
        checkEscrow();
        (Ineligible why, address payer) = eligibility(orderId);
        if (why != Ineligible.None) revert NotEligible(why);
        uint256 amount = topUpOf(orderId);
        uint256 bal = IMD.balanceOf(address(this));
        if (bal < amount) revert ReserveTooLow(bal);
        toppedUp[orderId] = true;
        totalToppedUp += amount;
        ordersToppedUp += 1;
        uint256 before = IMD.balanceOf(payer);
        _call(abi.encodeCall(IERC20Min.transfer, (payer, amount)));
        uint256 got = IMD.balanceOf(payer) - before;
        if (got != amount) revert TokenTransferMismatch(amount, got);
        emit RefundToppedUp(orderId, payer, amount);
    }

    function _call(bytes memory data) private {
        (bool ok, bytes memory ret) = address(IMD).call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || (ret.length == 0 && address(IMD).code.length == 0))
        {
            revert TokenCallFailed();
        }
    }
}
