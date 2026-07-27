// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import {FlashLoanSimpleReceiverBase} from "aave-v3-core/contracts/flashloan/base/FlashLoanSimpleReceiverBase.sol";
import {IPoolAddressesProvider} from "aave-v3-core/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPool} from "aave-v3-core/contracts/interfaces/IPool.sol";
import {IERC20} from "aave-v3-core/contracts/dependencies/openzeppelin/contracts/IERC20.sol";
import {MaatVerifier} from "./MaatVerifier.sol";

/// @notice Executes Aave V3 liquidations funded by a same-tx flash loan of the debt asset.
/// @dev Designed to be called by a KeeperHub workflow: the keeper watches health factors
///      off-chain and invokes `liquidate` with the target/collateral/debt already chosen,
///      so this contract only handles execution, not opportunity discovery.
contract AaveLiquidator is FlashLoanSimpleReceiverBase {
    error NotProfitable(uint256 received, uint256 owed);
    error Unauthorized();

    address public immutable owner;

    /// @notice Verifies the Rule 1 ZK uniqueness proof and registers the position hash before
    ///         any flash loan is taken, blocking double-liquidation races (see MaatVerifier).
    MaatVerifier public immutable MAAT_VERIFIER;

    /// @param collateralAsset Asset seized from the borrower.
    /// @param debtAsset Asset repaid on the borrower's behalf (also the flash-loaned asset).
    /// @param user Borrower being liquidated.
    /// @param debtToCover Amount of debtAsset to repay; pass type(uint256).max upstream to
    ///        cap at Aave's close-factor limit before calling this contract.
    /// @param minProfit Minimum amount of debtAsset this call must net after repaying the
    ///        flash loan, or the whole tx reverts. Slippage/profitability guard.
    /// @param swapTarget Router/aggregator contract to call when collateralAsset != debtAsset
    ///        (e.g. 1inch/Paraswap/0x). Leave as address(0) when collateralAsset == debtAsset.
    /// @param swapCalldata Pre-built calldata for `swapTarget`, generated off-chain by the
    ///        keeper at execution time (quotes expire, so this must be built right before send).
    struct LiquidationParams {
        address collateralAsset;
        address debtAsset;
        address user;
        uint256 debtToCover;
        uint256 minProfit;
        address swapTarget;
        bytes swapCalldata;
    }

    event Liquidated(
        address indexed user,
        address indexed collateralAsset,
        address indexed debtAsset,
        uint256 debtCovered,
        uint256 collateralSeized,
        uint256 profit
    );

    constructor(address addressesProvider, address owner_, address maatVerifier_)
        FlashLoanSimpleReceiverBase(IPoolAddressesProvider(addressesProvider))
    {
        owner = owner_;
        MAAT_VERIFIER = MaatVerifier(maatVerifier_);
    }

    modifier onlyOwner() {
        if (msg.sender != owner) revert Unauthorized();
        _;
    }

    /// @notice Entry point for the keeper. Kicks off a flash loan of `debtAsset` and performs
    ///         the liquidation in the `executeOperation` callback. Reverts if the ZK uniqueness
    ///         proof is invalid or this position has already been liquidated.
    /// @param proofSeal Groth16 proof bytes from the Rule 1 liquidation-uniqueness circuit.
    /// @param proofJournal Journal bytes committed by the same proof (position hash, uniqueness
    ///        flag, registry snapshot hash) — see MaatVerifier.verifyAndRegister.
    function liquidate(LiquidationParams calldata params, bytes calldata proofSeal, bytes calldata proofJournal)
        external
        onlyOwner
    {
        MAAT_VERIFIER.verifyAndRegister(params.user, params.collateralAsset, params.debtAsset, proofSeal, proofJournal);

        POOL.flashLoanSimple({
            receiverAddress: address(this),
            asset: params.debtAsset,
            amount: params.debtToCover,
            params: abi.encode(params),
            referralCode: 0
        });
    }

    /// @dev Called by the Aave Pool mid-flash-loan. Performs the liquidationCall, then must
    ///      leave enough of `asset` in this contract to cover `amount + premium`.
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        override
        returns (bool)
    {
        if (msg.sender != address(POOL)) revert Unauthorized();
        if (initiator != address(this)) revert Unauthorized();

        LiquidationParams memory p = abi.decode(params, (LiquidationParams));

        IERC20(asset).approve(address(POOL), amount);
        POOL.liquidationCall(p.collateralAsset, p.debtAsset, p.user, p.debtToCover, false);

        uint256 owed = amount + premium;
        uint256 collateralSeized = IERC20(p.collateralAsset).balanceOf(address(this));

        if (p.collateralAsset != p.debtAsset) {
            IERC20(p.collateralAsset).approve(p.swapTarget, collateralSeized);
            (bool ok,) = p.swapTarget.call(p.swapCalldata);
            require(ok, "swap failed");
        }

        uint256 debtBalance = IERC20(p.debtAsset).balanceOf(address(this));
        if (debtBalance < owed + p.minProfit) revert NotProfitable(debtBalance, owed + p.minProfit);
        uint256 profit = debtBalance - owed;

        IERC20(asset).approve(address(POOL), owed);

        emit Liquidated(p.user, p.collateralAsset, p.debtAsset, p.debtToCover, collateralSeized, profit);
        return true;
    }

    /// @notice Sweep any residual token balance (seized collateral, dust) to the owner.
    function sweep(address token, uint256 amount) external onlyOwner {
        require(IERC20(token).transfer(owner, amount), "transfer failed");
    }
}
