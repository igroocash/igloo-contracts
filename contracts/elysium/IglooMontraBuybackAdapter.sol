// SPDX-License-Identifier: MIT
pragma solidity 0.8.30;

struct MontraPoolKey {
    address currency0;
    address currency1;
    uint24 fee;
    int24 tickSpacing;
    address hooks;
}

interface IMontraLaunchRouter {
    struct ExactIn {
        MontraPoolKey key;
        bool zeroForOne;
        uint128 amountIn;
        uint128 minAmountOut;
        address recipient;
        uint256 deadline;
    }

    function poolManager() external view returns (address);
    function swapExactIn(ExactIn calldata swap) external payable returns (uint256 amountOut);
}

interface IMontraLaunchToken {
    function balanceOf(address owner) external view returns (uint256);
    function hook() external view returns (address);
    function poolId() external view returns (bytes32);
}

interface IMontraLaunchHook {
    function poolManager() external view returns (address);
    function poolKey(bytes32 poolId) external view returns (MontraPoolKey memory);
}

contract IglooMontraBuybackAdapter {
    uint24 private constant DYNAMIC_FEE = 0x800000;

    address public immutable token;
    address public immutable router;
    address public immutable burner;
    address public immutable hook;
    address public immutable poolManager;
    bytes32 public immutable poolId;
    int24 private immutable tickSpacing;
    bytes32 private immutable tokenCodeHash;
    bytes32 private immutable routerCodeHash;
    bytes32 private immutable hookCodeHash;
    bytes32 private immutable managerCodeHash;

    error InvalidDependency();
    error InvalidPool();
    error UnauthorizedBurner();
    error InvalidToken();
    error InvalidAmount();
    error IntentExpired();
    error InvalidSwapResult();
    error RouteChanged();

    constructor(address token_, address router_, address burner_) {
        if (token_.code.length == 0 || router_.code.length == 0 || burner_ == address(0) || burner_ == address(this)) {
            revert InvalidDependency();
        }
        address hook_ = IMontraLaunchToken(token_).hook();
        address manager = IMontraLaunchRouter(router_).poolManager();
        if (hook_.code.length == 0 || manager.code.length == 0 || IMontraLaunchHook(hook_).poolManager() != manager) {
            revert InvalidPool();
        }
        bytes32 poolId_ = IMontraLaunchToken(token_).poolId();
        MontraPoolKey memory key = IMontraLaunchHook(hook_).poolKey(poolId_);
        if (
            key.currency0 != address(0) || key.currency1 != token_ || key.hooks != hook_ || key.fee != DYNAMIC_FEE
                || key.tickSpacing <= 0 || keccak256(abi.encode(key)) != poolId_
        ) revert InvalidPool();

        token = token_;
        router = router_;
        burner = burner_;
        hook = hook_;
        poolManager = manager;
        poolId = poolId_;
        tickSpacing = key.tickSpacing;
        tokenCodeHash = token_.codehash;
        routerCodeHash = router_.codehash;
        hookCodeHash = hook_.codehash;
        managerCodeHash = manager.codehash;
    }

    /// @notice Trades native HYPE for the launch token and delivers it directly to the calling burner.
    function buy(address token_, uint256 minTokensOut, uint64 expiry) external payable {
        if (msg.sender != burner) revert UnauthorizedBurner();
        if (token_ != token) revert InvalidToken();
        if (block.timestamp > expiry) revert IntentExpired();
        if (msg.value == 0 || msg.value > type(uint128).max || minTokensOut == 0 || minTokensOut > type(uint128).max) {
            revert InvalidAmount();
        }
        IMontraLaunchToken asset = IMontraLaunchToken(token);
        IMontraLaunchRouter swapRouter = IMontraLaunchRouter(router);
        if (
            token.codehash != tokenCodeHash || router.codehash != routerCodeHash || hook.codehash != hookCodeHash
                || poolManager.codehash != managerCodeHash || asset.hook() != hook || asset.poolId() != poolId
                || swapRouter.poolManager() != poolManager
        ) revert RouteChanged();

        uint256 hypeBefore = address(this).balance - msg.value;
        uint256 burnerHypeBefore = burner.balance;
        uint256 tokensBefore = asset.balanceOf(burner);
        uint256 reported = swapRouter.swapExactIn{value: msg.value}(
            IMontraLaunchRouter.ExactIn(poolKey(), true, uint128(msg.value), uint128(minTokensOut), burner, expiry)
        );
        uint256 tokensAfter = asset.balanceOf(burner);
        if (
            reported < minTokensOut || tokensAfter < tokensBefore || tokensAfter - tokensBefore != reported
                || address(this).balance != hypeBefore || burner.balance != burnerHypeBefore
        ) revert InvalidSwapResult();
    }

    function poolKey() public view returns (MontraPoolKey memory) {
        return MontraPoolKey(address(0), token, DYNAMIC_FEE, tickSpacing, hook);
    }
}
