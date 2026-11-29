// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IERC20Min, IIntake} from "./Interfaces.sol";

/// @title IMD PICKS payment engine: tiered price per analysis, conditional escrow, automatic split
/// @notice V10 payment distribution (customer prices unchanged from V9). A customer pays a fixed, event-count-based
/// price per analysis: 1-4 events: 1.0 IMD, 5-9 events: 1.5 IMD, 10-14 events: 2.0 IMD (`priceFor`), plus gas.
/// The customer must name the price it saw (`expectedPrice`); a mismatch reverts and charges nothing.
/// In the same transaction exactly SWARM_SHARE (0.5 IMD, the Intake's flat price for one complete "job.open" (version "job-1")
/// job of up to 14 events) buys one real Swarm job through the IdentityMD Intake. The rest of the price
/// (0.5, 1.0 or 1.5 IMD) stays in this contract, conditional on the job's outcome. On a verified, timely delivery it
/// becomes 50% burn + 25% wallet 1 + 25% wallet 2 of that remainder (`splitOf`):
///   1 IMD:   Swarm 0.5 + burn 0.25 + wallet 1 0.125 + wallet 2 0.125
///   1.5 IMD: Swarm 0.5 + burn 0.50 + wallet 1 0.250 + wallet 2 0.250
///   2 IMD:   Swarm 0.5 + burn 0.75 + wallet 1 0.375 + wallet 2 0.375
/// Otherwise the remainder is refunded to the payer:
///
/// - The Intake reports a verified result (status 0, non-zero result hash, non-empty URI) at or before the
///   order's `deliverBy` deadline and the verifier attests the artifacts: anyone may call `settle`, which sends
///   the tier's burn to the burn address and the tier's reward to each developer wallet, in one call.
/// - The Intake reports a refusal or failure, an unverifiable artifact, a result AFTER `deliverBy` (V8: a late
///   report is never settled and never labelled pre-event), or nothing at all by `deliverBy`: the customer gets
///   the escrowed remainder (0.5, 1.0 or 1.5 IMD) back (`refund`, callable by anyone, always paid to the payer).
///
/// V8 (late-delivery and race fix): the outcome is decided by the block timestamp against one per-order deadline
/// `deliverBy`, chosen by the client from the dynamic research deadline (the earliest event start minus a margin)
/// and bounded here to [minDeliveryWindowFor(events), MAX_DELIVERY_WINDOW] after payment. Before or at `deliverBy` only a
/// delivery (-> settle) or a failure (-> refund) is possible; after it only a refund is possible. Settle and refund
/// therefore never compete for the same order, whatever the transaction order. A result reported after a timeout
/// refund is still recorded (`lateResultHash`) without moving funds, so the reserve can refuse a top-up for it; a
/// failure reported after a timeout refund is recorded the same way (`failStatus`), so the reserve treats it exactly
/// as it treats the same failure reported before the refund.
///
/// There is no paid re-run: an order is one Swarm job and one charge of exactly its tier price, never more.
/// A customer who wants the research again after a refund opens a new order (a new analysis at its tier price);
/// the escrowed remainder is never spent on research, and no order can pull a second payment.
///
/// Nothing irreversible (burn, developer rewards) happens before the Swarm has delivered, and the
/// escrowed remainder can only become exactly the tier's burn + wallet 1 + wallet 2 (on delivery) or a refund
/// to the payer (after a failure or timeout).
///
/// V8.1 (verified-artifact gate): a Delivered order settles only after the immutable `VERIFIER` (the archive keeper,
/// fixed at deployment) has attested that every required report artifact was retrieved and matched its hash and the
/// report schema (`verifyDelivery`). The verifier can only choose between the two outcomes the order already allows:
/// attest (-> `settle`, fixed recipients) or reject (-> refund to the payer). It can never move funds elsewhere.
/// A delivery that is neither attested nor rejected within VERIFY_WINDOW of the callback becomes refundable, so an
/// archive outage or a silent verifier never strands the customer's 0.5 IMD. Attestation is only possible inside
/// the window and refund of an unverified delivery only after it, so settle and refund still never race.
///
/// There is no owner, no admin, no upgrade, no pause, no withdraw and no setter. Recipients (including the
/// Swarm treasury, checked against the Intake's payTo on every payment), amounts, token, Intake and action are
/// compile-time constants. The only external parties that
/// can change an order's state are the payer (pay) and the
/// Intake (its two callbacks); `settle` and `refund` are permissionless but can only move escrowed
/// IMD to the fixed recipients or back to the payer.
contract ImdPicksEscrow {
    // ---------------------------------------------------------------- constants

    IERC20Min public constant IMD = IERC20Min(0xD34a99Bc0f67aE1bbd63C660e6d0b0dd03E263B7);
    IIntake public constant INTAKE = IIntake(0xa43e6F75ee006411F79Ac1C84120606C2330DE82);
    /// @dev The IMD token has no burn()/burnFrom() and reverts on transfer to address(0), so the
    /// permanent burn is a transfer to the dead address, which no key controls.
    address public constant BURN = 0x000000000000000000000000000000000000dEaD;
    address public constant WALLET_1 = 0x83027AD9d0D5374335086c539dADD1db983441B0;
    address public constant WALLET_2 = 0xA02c46e76283677Ca4cB7cf152474477C0f40A88;
    /// @notice V10.1: the Swarm treasury that must receive every 0.5 IMD Swarm share. The Intake forwards payments
    /// to its owner-configurable `payTo`; this escrow pins the value read on Ethereum Mainnet (Intake.payTo() at
    /// block 26,517,210) and `pay` reverts, charging nothing, whenever the Intake's `payTo` differs from it or the
    /// treasury's balance does not rise by exactly the share. A future treasury migration by the Intake owner
    /// therefore pauses this escrow (every pay reverts) instead of redirecting funds; resuming needs a new,
    /// separately authorized escrow deployment pinned to the new treasury (docs/ACTIVATION.md, "Treasury migration").
    address public constant SWARM_TREASURY = 0x4e0fA57Bde726079356537E2F34d671E9F41ADbc;
    /// @dev The string job.open + at sign + job-1, right-padded to 32 bytes.
    bytes32 public constant ACTION = "job.open@job-1";

    /// @notice V9 price tiers (IMD has 18 decimals, verified on chain).
    uint256 public constant PRICE_TIER_1 = 1e18; // 1-4 events: 1.0 IMD
    uint256 public constant PRICE_TIER_2 = 15e17; // 5-9 events: 1.5 IMD
    uint256 public constant PRICE_TIER_3 = 2e18; // 10-14 events: 2.0 IMD
    uint256 public constant TIER_2_MIN_EVENTS = 5;
    uint256 public constant TIER_3_MIN_EVENTS = 10;
    /// @notice V10: the Swarm share of every order, whatever its tier: exactly 0.5 IMD, the Intake's flat price for
    /// one complete job of 1-14 events (Intake priceOf for this ACTION and IMD = 5e17, read on chain). `pay` reverts and
    /// charges nothing if the Intake's price is 0 or above this share.
    uint256 public constant SWARM_SHARE = 5e17;

    uint256 public constant MAX_EVENTS = 14;
    uint256 public constant MAX_BODY_BYTES = 16_384; // the Intake's own limit
    /// @notice Payment engine revision (V10: fixed 0.5 IMD Swarm share, remainder split 50/25/25; V9: tiered pricing;
    /// V8: per-order deadline, late reports refunded, artifact checks).
    uint256 public constant ENGINE_VERSION = 10;
    /// @notice The absolute lower bound of any delivery window (kept for the SDK's deployment check). The binding
    /// floor of an order is `minDeliveryWindowFor(events)`, which is longer for every event count.
    uint256 public constant MIN_DELIVERY_WINDOW = 10 minutes;
    /// @notice Launch audit fix (finding 01d76ce7): the shortest delivery window a payment of a given size may declare.
    /// The payer chooses `deliverBy`, and a report that lands after it refunds the whole escrowed remainder, so a
    /// window shorter than the Swarm needs made the burn and both developer shares optional. Each floor is the
    /// project's own lead-time target for the size band (20 / 30 / 45 minutes before the earliest start, see
    /// web/src/engine/deadline.ts) minus 5 minutes: the site's 2-minute delivery margin plus 3 minutes for signing
    /// and inclusion, so a deadline the site computes always clears it. A validated target leaves at least 10 minutes
    /// above the measured p95 delivery time, so each floor stays above it too. Residual, accepted: a Swarm slower
    /// than the floor still delivers late and the customer is refunded (the intended V8 protection).
    uint256 public constant MIN_DELIVERY_WINDOW_SMALL = 15 minutes; // 1-3 events
    uint256 public constant MIN_DELIVERY_WINDOW_MEDIUM = 25 minutes; // 4-7 events
    uint256 public constant MIN_DELIVERY_WINDOW_LARGE = 40 minutes; // 8-14 events
    uint256 public constant MEDIUM_WINDOW_MIN_EVENTS = 4;
    uint256 public constant LARGE_WINDOW_MIN_EVENTS = 8;
    /// @notice The longest delivery window: a refund always opens no later than this after payment.
    uint256 public constant MAX_DELIVERY_WINDOW = 3 days;
    /// @notice V8.1: how long after a delivery callback the verifier has to attest or reject the artifacts. After it,
    /// an unattested delivery is refundable to the payer (timedOut = true, failStatus 3: unverifiable artifact).
    uint256 public constant VERIFY_WINDOW = 6 hours;
    /// @notice V8.1: the only address that may attest or reject a delivered report's artifacts. Set once at deployment.
    address public immutable VERIFIER;

    // ---------------------------------------------------------------- state

    enum Status {
        None, // 0: no such order
        Submitted, // 1: paid; Swarm job running; 0.5 IMD escrowed
        Delivered, // 2: Intake reported a result; escrow awaits settle()
        Failed, // 3: Intake reported a refusal/failure; the escrow is refundable to the payer
        Settled, // 4: burn + both developer rewards paid (final)
        Refunded, // 5: escrow returned to the payer (final)
        Late // 6: a result arrived after deliverBy; refundable, never settled
    }

    struct Order {
        address payer; // who paid; the only refund destination
        uint8 events; // 1..14, as declared at payment
        Status status;
        uint40 submittedAt; // time of the current Swarm request
        uint40 deliverBy; // V8: the report must be reported by the Intake at or before this time to settle
        uint40 reportedAt; // V8: when the Intake's callback arrived (0 if none)
        uint40 finalizedAt; // V8: when settle or refund ran (0 while open)
        uint96 escrow; // IMD still held for this order, in wei (price - SWARM_SHARE while open, 0 once final)
        bytes32 requestId; // the order's Intake request id (persistent Swarm task id)
        bytes32 bodyHash; // keccak256 of the job body submitted
        bytes32 resultHash; // hash of the delivered report (Intake's resultHash)
        uint8 failStatus; // Intake failure status (1 refused, 2 failed, 3 unverifiable artifact), 0 otherwise
        bytes32 lateResultHash; // V8: a result reported after deliverBy (Late) or after a timeout refund
        uint40 verifiedAt; // V8.1: when the verifier attested the retrieved artifacts (0 = not verified)
        bytes32 artifactsHash; // V8.1: keccak256 of the verifier's canonical list of verified artifact hashes
        uint96 price; // V9: the tier price charged for this order (1, 1.5 or 2 IMD), fixed at payment
    }

    mapping(bytes32 orderId => Order) private _orders;
    /// @notice The order a given Intake request belongs to.
    mapping(bytes32 requestId => bytes32 orderId) public orderOfRequest;

    /// @notice Total IMD this contract owes (escrow of open orders). balanceOf(this) >= totalEscrowed.
    uint256 public totalEscrowed;
    /// @notice Lifetime totals, in wei. They reconcile exactly: see the invariant tests.
    /// totalPaid is exactly priceFor(events) per order: no order is ever charged a second time.
    uint256 public totalPaid;
    uint256 public totalSwarmFunded;
    uint256 public totalBurned;
    uint256 public totalWallet1;
    uint256 public totalWallet2;
    uint256 public totalRefunded;
    /// @notice V8 audit counters: orders by final outcome, and late reports recorded.
    uint256 public ordersSettled;
    uint256 public ordersRefunded;
    uint256 public lateReports;
    /// @notice V9: orders paid per tier (index 1, 2, 3; index 0 unused).
    uint256[4] public ordersByTier;

    uint256 private _lock = 1;

    // ---------------------------------------------------------------- events

    event OrderPaid(
        bytes32 indexed orderId,
        address indexed payer,
        bytes32 indexed requestId,
        bytes32 clientOrderId,
        uint8 events,
        bytes32 bodyHash,
        uint40 deliverBy,
        uint256 price
    );
    event OrderDelivered(bytes32 indexed orderId, bytes32 indexed requestId, bytes32 resultHash, string uri);
    /// @notice V8: a report arrived after the order's deadline. It is kept for the customer, labelled late, and the
    /// order refunds instead of settling. `afterRefund` is true when the order had already been refunded on timeout.
    event OrderDeliveredLate(
        bytes32 indexed orderId, bytes32 indexed requestId, bytes32 resultHash, string uri, bool afterRefund
    );
    event OrderFailed(bytes32 indexed orderId, bytes32 indexed requestId, uint8 status, bytes32 reason);
    event OrderSettled(bytes32 indexed orderId, uint256 burned, uint256 wallet1, uint256 wallet2);
    event OrderRefunded(bytes32 indexed orderId, address indexed payer, uint256 amount, bool timedOut);
    /// @notice A callback for a request this contract does not know or no longer acts on. Recorded, never reverted.
    event CallbackIgnored(bytes32 indexed requestId, bytes4 selector);
    /// @notice V8.1: every required artifact of the delivered report was retrieved and verified; settle may run.
    event DeliveryVerified(bytes32 indexed orderId, bytes32 indexed resultHash, bytes32 artifactsHash);
    /// @notice V8.1: the delivered report could not be retrieved or verified; the order is refundable.
    event DeliveryRejected(bytes32 indexed orderId, bytes32 reason);

    // ---------------------------------------------------------------- errors

    error Reentrancy();
    error OrderExists(bytes32 orderId);
    error UnknownOrder(bytes32 orderId);
    error BadEventCount(uint256 events);
    error EmptyBody();
    error BodyTooLong(uint256 length);
    error IntakePriceAboveShare(uint256 price);
    error TokenTransferMismatch(uint256 expected, uint256 actual);
    error TokenCallFailed();
    error WrongStatus(Status status);
    error NotIntake();
    error NotRefundable();
    error BadDeadline(uint256 deliverBy);
    error NotVerifier();
    error NotVerified();
    error VerifyWindowClosed();
    error BadArtifacts();
    error ZeroVerifier();
    error PriceMismatch(uint256 expected, uint256 price);
    error SwarmTreasuryChanged(address payTo);
    error NotATierPrice(uint256 price);

    /// @param verifier The archive keeper's address (V8.1 artifact gate). Required; it holds no funds and no other power.
    constructor(address verifier) {
        if (verifier == address(0)) revert ZeroVerifier();
        VERIFIER = verifier;
    }

    modifier nonReentrant() {
        if (_lock != 1) revert Reentrancy();
        _lock = 2;
        _;
        _lock = 1;
    }

    // ---------------------------------------------------------------- views

    /// @notice The order id for a payer and the client's id. Including the payer means nobody can
    /// occupy another customer's order id; including chain and contract rules out cross-deployment replay.
    function orderIdOf(address payer, bytes32 clientOrderId) public view returns (bytes32) {
        return keccak256(abi.encode(block.chainid, address(this), payer, clientOrderId));
    }

    /// @notice V9: the price of an analysis of `events` events. Reverts outside 1..14.
    function priceFor(uint256 events) public pure returns (uint256) {
        if (events == 0 || events > MAX_EVENTS) revert BadEventCount(events);
        if (events >= TIER_3_MIN_EVENTS) return PRICE_TIER_3;
        if (events >= TIER_2_MIN_EVENTS) return PRICE_TIER_2;
        return PRICE_TIER_1;
    }

    /// @notice The shortest delivery window (seconds after payment) an order of `events` events may declare:
    /// 15 minutes for 1-3 events, 25 for 4-7, 40 for 8-14. Reverts outside 1..14.
    function minDeliveryWindowFor(uint256 events) public pure returns (uint256) {
        if (events == 0 || events > MAX_EVENTS) revert BadEventCount(events);
        if (events >= LARGE_WINDOW_MIN_EVENTS) return MIN_DELIVERY_WINDOW_LARGE;
        if (events >= MEDIUM_WINDOW_MIN_EVENTS) return MIN_DELIVERY_WINDOW_MEDIUM;
        return MIN_DELIVERY_WINDOW_SMALL;
    }

    /// @notice V9: the tier (1, 2 or 3) of an analysis of `events` events.
    function tierOf(uint256 events) public pure returns (uint8) {
        uint256 p = priceFor(events);
        return p == PRICE_TIER_3 ? 3 : p == PRICE_TIER_2 ? 2 : 1;
    }

    /// @notice V10: the exact split of a tier price: SWARM_SHARE (0.5 IMD) to the Swarm, then of the remainder 50% burn,
    /// 25% wallet 1 and 25% wallet 2. Exact in wei for every tier (0.25/0.125/0.125, 0.5/0.25/0.25, 0.75/0.375/0.375).
    /// Reverts for a price that is not one of the three tier prices, so no other split can ever be computed or paid.
    function splitOf(uint256 price)
        public
        pure
        returns (uint256 swarm, uint256 burn, uint256 wallet1, uint256 wallet2)
    {
        if (price != PRICE_TIER_1 && price != PRICE_TIER_2 && price != PRICE_TIER_3) revert NotATierPrice(price);
        swarm = SWARM_SHARE;
        uint256 rest = price - swarm;
        burn = rest / 2;
        wallet1 = rest / 4;
        wallet2 = rest - burn - wallet1;
    }

    /// @notice V10: the full distribution of an analysis of `events` events (1..14), for dashboards and the SDK.
    function distributionOf(uint256 events)
        external
        pure
        returns (uint256 price, uint256 swarm, uint256 burn, uint256 wallet1, uint256 wallet2)
    {
        price = priceFor(events);
        (swarm, burn, wallet1, wallet2) = splitOf(price);
    }

    function getOrder(bytes32 orderId) external view returns (Order memory) {
        return _orders[orderId];
    }

    /// @notice Whether `refund` would succeed now, and whether it would be a timeout refund.
    function refundable(bytes32 orderId) public view returns (bool ok, bool timedOut) {
        Order storage o = _orders[orderId];
        if (o.escrow == 0) return (false, false);
        if (o.status == Status.Failed || o.status == Status.Late) return (true, false);
        if (o.status == Status.Submitted && block.timestamp > o.deliverBy) return (true, true);
        if (
            o.status == Status.Delivered && o.verifiedAt == 0 && block.timestamp > uint256(o.reportedAt) + VERIFY_WINDOW
        ) {
            return (true, true);
        }
        return (false, false);
    }

    // ---------------------------------------------------------------- customer

    /// @notice Pays the tier price for one analysis and submits the Swarm job, atomically. Approve this contract
    /// for exactly `priceFor(events)` first. Reverts (and charges nothing) if the order id was used, the input is
    /// invalid, `expectedPrice` is not the tier price, or the Intake's price exceeds the order's Swarm share.
    /// @param clientOrderId The client's unique id for this order (the SDK derives it from the
    /// sorted event selection and an attempt number, so the same selection cannot be paid twice).
    /// @param events Number of events in the body, 1 to 14.
    /// @param deliverBy Unix time by which the report must be delivered to settle (the dynamic research deadline:
    /// before the earliest selected event starts). Must lie minDeliveryWindowFor(events)..MAX_DELIVERY_WINDOW after now.
    /// @param expectedPrice V9: the price the customer was shown and approved; must equal `priceFor(events)`.
    /// @param body The Swarm job body (UTF-8 JSON), emitted whole by the Intake's `Requested` event.
    function pay(bytes32 clientOrderId, uint8 events, uint40 deliverBy, uint256 expectedPrice, bytes calldata body)
        external
        nonReentrant
        returns (bytes32 orderId, bytes32 requestId)
    {
        uint256 price = priceFor(events); // reverts BadEventCount outside 1..14
        if (expectedPrice != price) revert PriceMismatch(expectedPrice, price);
        _checkBody(body);
        if (
            deliverBy < block.timestamp + minDeliveryWindowFor(events)
                || deliverBy > block.timestamp + MAX_DELIVERY_WINDOW
        ) {
            revert BadDeadline(deliverBy);
        }
        orderId = orderIdOf(msg.sender, clientOrderId);
        Order storage o = _orders[orderId];
        if (o.status != Status.None) revert OrderExists(orderId);

        // Effects first: the order exists before any external call.
        o.payer = msg.sender;
        o.events = events;
        o.status = Status.Submitted;
        o.submittedAt = uint40(block.timestamp);
        o.deliverBy = deliverBy;
        uint256 swarmShare = SWARM_SHARE; // V10: 0.5 IMD for every tier
        uint256 escrowShare = price - swarmShare; // 0.5, 1.0 or 1.5 IMD
        o.escrow = uint96(escrowShare);
        o.price = uint96(price);
        o.bodyHash = keccak256(body);
        totalPaid += price;
        totalSwarmFunded += swarmShare;
        totalEscrowed += escrowShare;
        ordersByTier[tierOf(events)] += 1;

        // Pull exactly the tier price and prove it arrived in full.
        _pull(price);

        requestId = _submit(orderId, body, swarmShare);
        o.requestId = requestId;
        _emitPaid(orderId, clientOrderId);
    }

    /// @notice Returns the escrowed remainder of the price (V10: 0.5, 1.0 or 1.5 IMD by tier) to the payer after a reported
    /// failure, a late report, or no report by `deliverBy`. Anyone may call it; the IMD only ever goes to the payer.
    function refund(bytes32 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        if (o.status == Status.None) revert UnknownOrder(orderId);
        (bool ok, bool timedOut) = refundable(orderId);
        if (!ok) revert NotRefundable();
        uint256 amount = o.escrow;
        // An unverified delivery that timed out is refunded as an unverifiable artifact. The reserve does not top it
        // up: the report was delivered on time (`resultHash` is set) and the payer holds it.
        if (o.status == Status.Delivered) o.failStatus = 3;
        o.escrow = 0;
        o.status = Status.Refunded;
        o.finalizedAt = uint40(block.timestamp);
        totalEscrowed -= amount;
        totalRefunded += amount;
        ordersRefunded += 1;
        _send(o.payer, amount);
        emit OrderRefunded(orderId, o.payer, amount, timedOut);
    }

    /// @notice Pays the burn and both developer rewards for a delivered order. Permissionless and
    /// idempotent: the second call reverts with WrongStatus and moves nothing.
    function settle(bytes32 orderId) external nonReentrant {
        Order storage o = _orders[orderId];
        if (o.status == Status.None) revert UnknownOrder(orderId);
        if (o.status != Status.Delivered) revert WrongStatus(o.status);
        if (o.verifiedAt == 0) revert NotVerified(); // V8.1: no burn or reward before the artifacts are verified
        uint256 amount = o.escrow; // price - SWARM_SHARE: a Delivered order always still holds its escrow
        (, uint256 burn, uint256 w1, uint256 w2) = splitOf(o.price);
        // burn + w1 + w2 == price - SWARM_SHARE == amount, exactly, for every tier (checked by tests and invariants).
        if (burn + w1 + w2 != amount) revert TokenTransferMismatch(amount, burn + w1 + w2);
        o.escrow = 0;
        o.status = Status.Settled;
        o.finalizedAt = uint40(block.timestamp);
        ordersSettled += 1;
        totalEscrowed -= amount;
        totalBurned += burn;
        totalWallet1 += w1;
        totalWallet2 += w2;
        _send(BURN, burn);
        _send(WALLET_1, w1);
        _send(WALLET_2, w2);
        emit OrderSettled(orderId, burn, w1, w2);
    }

    /// @notice V8.1: the verifier attests that every required artifact of the delivered report was retrieved and
    /// matched its declared hash and the report schema. Only inside VERIFY_WINDOW after the callback.
    function verifyDelivery(bytes32 orderId, bytes32 resultHash, bytes32 artifactsHash) external nonReentrant {
        if (msg.sender != VERIFIER) revert NotVerifier();
        Order storage o = _orders[orderId];
        if (o.status == Status.None) revert UnknownOrder(orderId);
        if (o.status != Status.Delivered || o.verifiedAt != 0) revert WrongStatus(o.status);
        if (block.timestamp > uint256(o.reportedAt) + VERIFY_WINDOW) revert VerifyWindowClosed();
        if (resultHash != o.resultHash || artifactsHash == bytes32(0)) revert BadArtifacts();
        o.verifiedAt = uint40(block.timestamp);
        o.artifactsHash = artifactsHash;
        emit DeliveryVerified(orderId, resultHash, artifactsHash);
    }

    /// @notice V8.1: the verifier reports that the delivered report cannot be retrieved or fails verification. The
    /// order becomes Failed (unverifiable artifact) and its escrowed remainder is refundable to the payer at once.
    function rejectDelivery(bytes32 orderId, bytes32 reason) external nonReentrant {
        if (msg.sender != VERIFIER) revert NotVerifier();
        Order storage o = _orders[orderId];
        if (o.status == Status.None) revert UnknownOrder(orderId);
        if (o.status != Status.Delivered || o.verifiedAt != 0) revert WrongStatus(o.status);
        o.status = Status.Failed;
        o.failStatus = 3;
        emit DeliveryRejected(orderId, reason);
    }

    // ---------------------------------------------------------------- Intake callbacks

    /// @notice The Intake's result callback: `(requestId, resultHash, uri)` on status 0. Runs under
    /// the Intake's fixed gas stipend, so it only records; `settle` moves the IMD. Never reverts for
    /// the Intake: an unknown or stale request is recorded and ignored.
    /// @dev On status 0 the Intake forwards the writer's `args` unchecked (it binds only failure
    /// args to the request), so the requestId in the arguments is confirmed against the Intake's
    /// own record: this escrow opened it and `complete` has run for it (audit V-1).
    function onResult(bytes32 requestId, bytes32 resultHash, string calldata uri) external {
        if (msg.sender != address(INTAKE)) revert NotIntake();
        bytes32 orderId = orderOfRequest[requestId];
        Order storage o = _orders[orderId];
        if (orderId == bytes32(0) || o.requestId != requestId || !_completedByIntake(requestId)) {
            emit CallbackIgnored(requestId, this.onResult.selector);
            return;
        }
        if (o.status == Status.Refunded && o.reportedAt == 0 && o.failStatus == 0) {
            // The Intake's outcome after a timeout refund: recorded for the customer and the reserve; no funds move.
            o.reportedAt = uint40(block.timestamp);
            if (resultHash == bytes32(0) || bytes(uri).length == 0) {
                // Launch audit fix (finding f44a20ff): no verifiable artifact is a Swarm failure whether it is
                // reported before or after the permissionless timeout refund.
                o.failStatus = 3;
                emit OrderFailed(orderId, requestId, 3, "unverifiable-artifact");
                return;
            }
            o.lateResultHash = resultHash;
            lateReports += 1;
            emit OrderDeliveredLate(orderId, requestId, resultHash, uri, true);
            return;
        }
        if (o.status != Status.Submitted) {
            emit CallbackIgnored(requestId, this.onResult.selector);
            return;
        }
        o.reportedAt = uint40(block.timestamp);
        if (resultHash == bytes32(0) || bytes(uri).length == 0) {
            // No verifiable artifact: treated as a Swarm failure (refundable, eligible for the reserve top-up).
            o.status = Status.Failed;
            o.failStatus = 3;
            emit OrderFailed(orderId, requestId, 3, "unverifiable-artifact");
            return;
        }
        if (block.timestamp > o.deliverBy) {
            o.status = Status.Late;
            o.lateResultHash = resultHash;
            lateReports += 1;
            emit OrderDeliveredLate(orderId, requestId, resultHash, uri, false);
            return;
        }
        o.status = Status.Delivered;
        o.resultHash = resultHash;
        emit OrderDelivered(orderId, requestId, resultHash, uri);
    }

    /// @notice The Intake's failure callback: `(requestId, status, reason, agreed, answered, signature)`.
    function onFailure(bytes32 requestId, uint8 status, bytes32 reason, uint16, uint16, bytes calldata) external {
        if (msg.sender != address(INTAKE)) revert NotIntake();
        bytes32 orderId = orderOfRequest[requestId];
        Order storage o = _orders[orderId];
        if (orderId == bytes32(0) || o.requestId != requestId || !_completedByIntake(requestId)) {
            emit CallbackIgnored(requestId, this.onFailure.selector);
            return;
        }
        if (o.status == Status.Refunded && o.reportedAt == 0 && o.failStatus == 0) {
            // Launch audit fix (finding f44a20ff): a failure reported after a timeout refund is recorded, like a
            // late report is, so the reserve's answer no longer depends on whether the permissionless `refund` or
            // the Intake's callback landed first. No funds move: the escrow was already returned to the payer.
            o.reportedAt = uint40(block.timestamp);
            o.failStatus = status == 1 ? 1 : 2;
            emit OrderFailed(orderId, requestId, status, reason);
            return;
        }
        if (o.status != Status.Submitted) {
            emit CallbackIgnored(requestId, this.onFailure.selector);
            return;
        }
        o.status = Status.Failed;
        o.reportedAt = uint40(block.timestamp);
        o.failStatus = status == 1 ? 1 : 2;
        emit OrderFailed(orderId, requestId, status, reason);
    }

    // ---------------------------------------------------------------- internal

    /// @dev True when the Intake records `requestId` as opened by this escrow and already completed.
    /// `complete` sets `completed` before it makes the callback, so a genuine callback always passes;
    /// arguments naming another, still-open request do not.
    function _completedByIntake(bytes32 requestId) private view returns (bool) {
        (address payer,,, bool completed) = INTAKE.requests(requestId);
        return payer == address(this) && completed;
    }

    function _checkBody(bytes calldata body) private pure {
        if (body.length == 0) revert EmptyBody();
        if (body.length > MAX_BODY_BYTES) revert BodyTooLong(body.length);
    }

    /// @dev Buys one Swarm job for exactly `share` (SWARM_SHARE, 0.5 IMD), approving exactly that amount and proving
    /// afterwards that exactly that amount left, that the pinned SWARM_TREASURY received exactly that amount, and
    /// that no allowance remains. Reverts (the whole payment, so the payer is charged nothing) if the Intake's
    /// `payTo` is not SWARM_TREASURY.
    function _submit(bytes32 orderId, bytes calldata body, uint256 share) private returns (bytes32 requestId) {
        uint256 price = INTAKE.priceOf(ACTION, address(IMD));
        if (price == 0 || price > share) revert IntakePriceAboveShare(price);
        address payTo = INTAKE.payTo();
        if (payTo != SWARM_TREASURY) revert SwarmTreasuryChanged(payTo);
        uint256 treasuryBefore = IMD.balanceOf(SWARM_TREASURY);
        uint256 before = IMD.balanceOf(address(this));
        _call(abi.encodeCall(IERC20Min.approve, (address(INTAKE), share)));
        requestId = INTAKE.requestWithFailure(
            ACTION,
            body,
            IIntake.Callback(address(this), this.onResult.selector),
            this.onFailure.selector,
            address(IMD),
            share
        );
        uint256 spent = before - IMD.balanceOf(address(this));
        if (spent != share) revert TokenTransferMismatch(share, spent);
        uint256 received = IMD.balanceOf(SWARM_TREASURY) - treasuryBefore;
        if (received != share) revert TokenTransferMismatch(share, received);
        if (IMD.allowance(address(this), address(INTAKE)) != 0) {
            _call(abi.encodeCall(IERC20Min.approve, (address(INTAKE), 0)));
        }
        orderOfRequest[requestId] = orderId;
    }

    /// @dev Emits OrderPaid from the stored order (kept apart from `pay` for stack depth).
    function _emitPaid(bytes32 orderId, bytes32 clientOrderId) private {
        Order storage o = _orders[orderId];
        emit OrderPaid(orderId, o.payer, o.requestId, clientOrderId, o.events, o.bodyHash, o.deliverBy, o.price);
    }

    /// @dev Pulls exactly `amount` IMD from the caller and proves it arrived in full.
    function _pull(uint256 amount) private {
        uint256 before = IMD.balanceOf(address(this));
        _call(abi.encodeCall(IERC20Min.transferFrom, (msg.sender, address(this), amount)));
        uint256 got = IMD.balanceOf(address(this)) - before;
        if (got != amount) revert TokenTransferMismatch(amount, got);
    }

    /// @dev Sends IMD and proves the recipient's balance rose by exactly `amount`.
    function _send(address to, uint256 amount) private {
        uint256 before = IMD.balanceOf(to);
        _call(abi.encodeCall(IERC20Min.transfer, (to, amount)));
        uint256 got = IMD.balanceOf(to) - before;
        if (got != amount) revert TokenTransferMismatch(amount, got);
    }

    /// @dev SafeERC20-style call: reverts on failure or on a `false` return.
    function _call(bytes memory data) private {
        (bool ok, bytes memory ret) = address(IMD).call(data);
        if (!ok || (ret.length != 0 && !abi.decode(ret, (bool))) || (ret.length == 0 && address(IMD).code.length == 0))
        {
            revert TokenCallFailed();
        }
    }
}
