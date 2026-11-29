// SPDX-License-Identifier: MIT
pragma solidity 0.8.28;

import {IIntake} from "../../src/Interfaces.sol";

/// @notice Model of IdentityMD Intake v2 (Sourcify-verified source of 0xa43e6F75ee006411F79Ac1C84120606C2330DE82,
/// src/Intake.sol) on the paths the escrow uses, INCLUDING the live contract's gas floor in `complete`:
/// `needed = stipend + stipend / 63 + CALLBACK_RESERVE` and `revert CallbackGasShort(needed, gasleft())` below it.
/// `MockIntake` in Mocks.sol omits that floor. The wallet-gas checks run against this model so the lowest gas
/// limit they find is the one the live Intake would accept.
contract GasFloorIntake {
    struct Request {
        address payer;
        address callbackTarget;
        bytes4 callbackSelector;
        bool completed;
    }

    uint256 internal constant CALLBACK_RESERVE = 20_000;

    address public payTo;
    address public writer;
    uint64 public callbackGas;
    uint256 public nonce;
    mapping(bytes32 => mapping(address => uint256)) public priceOf;
    mapping(bytes32 => Request) public requests;
    mapping(bytes32 => bytes4) public failureSelectorOf;

    error ActionNotSold(bytes32 action, address asset);
    error PriceNotMet(uint256 price, uint256 amount);
    error NotWriter();
    error AlreadyCompleted(bytes32);
    error UnknownRequest(bytes32);
    error FailureArgsMismatch(bytes32 requestId, uint8 status);
    error CallbackGasShort(uint256 needed, uint256 left);

    event Requested(
        bytes32 indexed requestId,
        address indexed payer,
        bytes32 indexed action,
        bytes body,
        address callbackTarget,
        bytes4 callbackSelector,
        address asset,
        uint256 amount
    );
    event Completed(bytes32 indexed requestId, uint8 status, bytes32 resultHash, string uri, bool delivered);

    function init(address payTo_, address writer_) external {
        payTo = payTo_;
        writer = writer_;
        callbackGas = 200_000;
    }

    function setPrice(bytes32 action, address asset, uint256 amount) external {
        priceOf[action][asset] = amount;
    }

    function setCallbackGas(uint64 g) external {
        callbackGas = g;
    }

    function requestWithFailure(
        bytes32 action,
        bytes calldata body,
        IIntake.Callback calldata cb,
        bytes4 onFailure,
        address asset,
        uint256 amount
    ) external payable returns (bytes32 requestId) {
        uint256 price = priceOf[action][asset];
        if (price == 0) revert ActionNotSold(action, asset);
        if (amount < price) revert PriceNotMet(price, amount);
        require(body.length > 0 && body.length <= 16_384, "body");
        requestId = keccak256(abi.encode(block.chainid, address(this), ++nonce));
        requests[requestId] = Request(msg.sender, cb.target, cb.selector, false);
        if (onFailure != bytes4(0)) failureSelectorOf[requestId] = onFailure;
        (bool ok, bytes memory ret) =
            asset.call(abi.encodeWithSignature("transferFrom(address,address,uint256)", msg.sender, payTo, amount));
        require(ok && (ret.length == 0 || abi.decode(ret, (bool))), "SafeERC20FailedOperation");
        emit Requested(requestId, msg.sender, action, body, cb.target, cb.selector, asset, amount);
    }

    function complete(bytes32 requestId, uint8 status, bytes32 resultHash, string calldata uri, bytes calldata args)
        external
    {
        if (msg.sender != writer) revert NotWriter();
        Request storage stored = requests[requestId];
        if (stored.payer == address(0)) revert UnknownRequest(requestId);
        if (stored.completed) revert AlreadyCompleted(requestId);
        stored.completed = true;
        bytes4 selector = stored.callbackSelector;
        if (status != 0) {
            selector = failureSelectorOf[requestId];
            if (selector != bytes4(0) && args.length != 0) {
                if (args.length < 64 || bytes32(args[0:32]) != requestId || uint256(bytes32(args[32:64])) != status) {
                    revert FailureArgsMismatch(requestId, status);
                }
            } else {
                selector = bytes4(0);
            }
        }
        bool delivered;
        if ((status == 0 || selector != bytes4(0)) && stored.callbackTarget != address(0)) {
            uint256 stipend = callbackGas;
            uint256 needed = stipend + stipend / 63 + CALLBACK_RESERVE;
            if (gasleft() < needed) revert CallbackGasShort(needed, gasleft());
            bytes memory data = bytes.concat(selector, args);
            address target = stored.callbackTarget;
            if (target.code.length > 0) {
                assembly ("memory-safe") {
                    delivered := call(stipend, target, 0, add(data, 0x20), mload(data), 0, 0)
                }
            }
        }
        emit Completed(requestId, status, resultHash, uri, delivered);
    }
}
