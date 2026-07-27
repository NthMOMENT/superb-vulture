// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {IPool} from "aave-v3-core/contracts/interfaces/IPool.sol";
import {IFlashLoanSimpleReceiver} from "aave-v3-core/contracts/flashloan/interfaces/IFlashLoanSimpleReceiver.sol";
import {IPoolAddressesProvider} from "aave-v3-core/contracts/interfaces/IPoolAddressesProvider.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "openzeppelin-contracts/contracts/utils/ReentrancyGuard.sol";
import {MaatVerifier} from "./MaatVerifier.sol";

interface ISwapRouter {
    struct ExactInputSingleParams {
        address tokenIn;
        address tokenOut;
        uint24 fee;
        address recipient;
        uint256 deadline;
        uint256 amountIn;
        uint256 amountOutMinimum;
        uint160 sqrtPriceLimitX96;
    }

    function exactInputSingle(ExactInputSingleParams calldata params) external payable returns (uint256 amountOut);
}

/// @title SuperbVulture
/// @notice Aave V3 flash-loan-funded liquidation executor for Ethereum mainnet. Borrows the
///         debt asset via `flashLoanSimple`, liquidates an undercollateralized position, swaps
///         the seized collateral back to the debt asset on Uniswap V3, repays the loan, and
///         keeps whatever remains as profit. Reverts atomically if the trade isn't profitable.
/// @dev Opportunity discovery (who to liquidate, how much, what price) happens off-chain; this
///      contract only handles safe, atomic execution of a pre-selected target.
contract SuperbVulture is IFlashLoanSimpleReceiver, ReentrancyGuard {
    using SafeERC20 for IERC20;

    error Unauthorized();
    error UnprofitableLiquidation(uint256 amountOut, uint256 amountOwed);

    /// @notice Aave V3 Pool on Ethereum mainnet — the only address permitted to invoke the
    ///         flash loan callback.
    IPool public constant POOL = IPool(0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2);

    /// @notice Aave V3 PoolAddressesProvider on Ethereum mainnet, kept for reference/verification.
    IPoolAddressesProvider public constant ADDRESSES_PROVIDER =
        IPoolAddressesProvider(0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e);

    /// @notice Uniswap V3 SwapRouter on Ethereum mainnet, used to convert seized collateral
    ///         back into the flash-loaned debt asset.
    ISwapRouter public constant SWAP_ROUTER = ISwapRouter(0xE592427A0AEce92De3Edee1F18E0157C05861564);

    address public immutable owner;

    /// @notice Verifies the Rule 1 ZK uniqueness proof and registers the position hash before
    ///         any flash loan is taken, blocking double-liquidation races (see MaatVerifier).
    MaatVerifier public immutable MAAT_VERIFIER;

    /// @param borrower Address of the undercollateralized Aave user being liquidated.
    /// @param debtAsset Asset borrowed by `borrower`, repaid by this contract (and flash-loaned).
    /// @param collateralAsset Asset seized from `borrower` as a result of the liquidation.
    /// @param debtToCover Amount of `debtAsset` to repay on the borrower's behalf. Must respect
    ///        Aave's close-factor limit for the position, computed off-chain before calling.
    /// @param uniswapFee Uniswap V3 fee tier (e.g. 500/3000/10000) for the collateral/debt pool
    ///        used to swap seized collateral back into the debt asset.
    /// @param minProfit Minimum amount of `debtAsset` this liquidation must net after repaying
    ///        the flash loan (principal + premium), or the entire transaction reverts.
    struct LiquidationParams {
        address borrower;
        address debtAsset;
        address collateralAsset;
        uint256 debtToCover;
        uint24 uniswapFee;
        uint256 minProfit;
    }

    event LiquidationExecuted(
        address indexed borrower,
        address indexed collateralAsset,
        address indexed debtAsset,
        uint256 debtCovered,
        uint256 collateralSeized,
        uint256 profit
    );

    event ProfitWithdrawn(address indexed token, address indexed to, uint256 amount);

    constructor(address owner_, address maatVerifier_) {
        owner = owner_;
        MAAT_VERIFIER = MaatVerifier(maatVerifier_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    /// @notice Triggers a flash-loan-funded liquidation. Reverts atomically if the swapped
    ///         collateral doesn't cover the flash loan plus `minProfit`, or if the ZK uniqueness
    ///         proof is invalid or this position has already been liquidated.
    /// @dev Guarded for the whole liquidation flow: Aave calls back into `executeOperation`
    ///      synchronously within this same call, so the callback is intentionally left
    ///      unguarded by `nonReentrant` itself (it would deadlock against this same lock) and
    ///      instead relies on the pool/initiator checks below for its own authorization.
    /// @param proofSeal Groth16 proof bytes from the Rule 1 liquidation-uniqueness circuit.
    /// @param proofJournal Journal bytes committed by the same proof (position hash, uniqueness
    ///        flag, registry snapshot hash) — see MaatVerifier.verifyAndRegister.
    function executeLiquidation(LiquidationParams calldata params, bytes calldata proofSeal, bytes calldata proofJournal)
        external
        onlyOwner
        nonReentrant
    {
        MAAT_VERIFIER.verifyAndRegister(params.borrower, params.collateralAsset, params.debtAsset, proofSeal, proofJournal);

        POOL.flashLoanSimple({
            receiverAddress: address(this),
            asset: params.debtAsset,
            amount: params.debtToCover,
            params: abi.encode(params),
            referralCode: 0
        });
    }

    /// @inheritdoc IFlashLoanSimpleReceiver
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata data)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert Unauthorized();
        if (initiator != address(this)) revert Unauthorized();

        LiquidationParams memory params = abi.decode(data, (LiquidationParams));

        IERC20(asset).forceApprove(address(POOL), amount);
        POOL.liquidationCall(params.collateralAsset, params.debtAsset, params.borrower, params.debtToCover, false);

        uint256 collateralSeized = IERC20(params.collateralAsset).balanceOf(address(this));
        uint256 amountOwed = amount + premium;

        uint256 debtAssetOut;
        if (params.collateralAsset == params.debtAsset) {
            debtAssetOut = collateralSeized;
        } else {
            IERC20(params.collateralAsset).forceApprove(address(SWAP_ROUTER), collateralSeized);
            // amountOutMinimum is 0 here on purpose: the minProfit check below is the real
            // slippage/sandwich guard and reverts the entire liquidation (undoing the flash
            // loan) if the swap comes back short, rather than failing the swap in isolation.
            debtAssetOut = SWAP_ROUTER.exactInputSingle(
                ISwapRouter.ExactInputSingleParams({
                    tokenIn: params.collateralAsset,
                    tokenOut: params.debtAsset,
                    fee: params.uniswapFee,
                    recipient: address(this),
                    deadline: block.timestamp,
                    amountIn: collateralSeized,
                    amountOutMinimum: 0,
                    sqrtPriceLimitX96: 0
                })
            );
        }

        if (debtAssetOut < amountOwed + params.minProfit) {
            revert UnprofitableLiquidation(debtAssetOut, amountOwed + params.minProfit);
        }
        uint256 profit = debtAssetOut - amountOwed;

        IERC20(asset).forceApprove(address(POOL), amountOwed);

        emit LiquidationExecuted(
            params.borrower, params.collateralAsset, params.debtAsset, params.debtToCover, collateralSeized, profit
        );
        return true;
    }

    /// @notice Withdraws accumulated profit (or any residual token balance) to the owner.
    function withdrawProfit(address token, uint256 amount) external onlyOwner nonReentrant {
        IERC20(token).safeTransfer(owner, amount);
        emit ProfitWithdrawn(token, owner, amount);
    }
}
