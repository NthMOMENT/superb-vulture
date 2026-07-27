// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import {Test, console} from "forge-std/Test.sol";
import {SuperbVulture} from "../src/SuperbVulture.sol";
import {LiquidationRegistry} from "../src/LiquidationRegistry.sol";
import {MaatVerifier} from "../src/MaatVerifier.sol";
import {IRiscZeroVerifier, Receipt} from "risc0-ethereum/IRiscZeroVerifier.sol";
import {IPool} from "aave-v3-core/contracts/interfaces/IPool.sol";
import {IPoolAddressesProvider} from "aave-v3-core/contracts/interfaces/IPoolAddressesProvider.sol";
import {IPriceOracleGetter} from "aave-v3-core/contracts/interfaces/IPriceOracleGetter.sol";
import {DataTypes} from "aave-v3-core/contracts/protocol/libraries/types/DataTypes.sol";
import {IERC20} from "openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

/// @dev Accepts any seal unconditionally, so these tests exercise MaatVerifier/SuperbVulture
///      wiring (position-hash binding, uniqueness, registry snapshot) without needing a genuine
///      Groth16 proof from the Rule 1 circuit.
contract MockRiscZeroVerifier is IRiscZeroVerifier {
    function verify(bytes calldata, bytes32, bytes32) external pure override {}
    function verifyIntegrity(Receipt calldata) external pure override {}
}

/// @dev Mainnet fork tests for SuperbVulture. Requires network access; pinned to a fixed
///      block for reproducibility. Override the RPC with MAINNET_RPC_URL if the default
///      public endpoint is unavailable/rate-limited.
contract SuperbVultureTest is Test {
    // Ethereum mainnet addresses
    address constant AAVE_POOL = 0x87870Bca3F3fD6335C3F4ce8392D69350B4fA4E2;
    address constant AAVE_ADDRESSES_PROVIDER = 0x2f39d218133AFaB8F2B819B1066c7E434Ad94E9e;
    address constant WETH = 0xC02aaA39b223FE8D0A0e5C4F27eAD9083C756Cc2;
    address constant USDC = 0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48;
    uint24 constant UNISWAP_FEE_WETH_USDC = 500;

    uint256 constant FORK_BLOCK = 25_500_000;

    SuperbVulture liquidator;
    address owner = makeAddr("owner");
    address stranger = makeAddr("stranger");
    address borrower = makeAddr("borrower");

    function _fork() internal {
        string memory rpcUrl = vm.envOr("MAINNET_RPC_URL", string("https://eth-mainnet.public.blastapi.io"));
        vm.createSelectFork(rpcUrl, FORK_BLOCK);
    }

    function setUp() public {
        liquidator = _deployLiquidator();
    }

    /// @dev Deploys a fresh LiquidationRegistry + mock RISC Zero verifier + MaatVerifier +
    ///      SuperbVulture and wires them together. Used both in setUp() and inside fork tests
    ///      (which run on a separate, freshly-forked EVM state where setUp()'s deployments
    ///      don't exist).
    function _deployLiquidator() internal returns (SuperbVulture) {
        LiquidationRegistry registry = new LiquidationRegistry(owner);
        MockRiscZeroVerifier mockVerifier = new MockRiscZeroVerifier();
        MaatVerifier maatVerifier = new MaatVerifier(owner, address(mockVerifier), bytes32(uint256(1)), address(registry));

        vm.prank(owner);
        registry.setVerifier(address(maatVerifier));

        SuperbVulture liq = new SuperbVulture(owner, address(maatVerifier));

        vm.prank(owner);
        maatVerifier.setExecutor(address(liq));

        return liq;
    }

    /// @dev Builds a journal that MaatVerifier accepts as the first-ever liquidation of this
    ///      position (registry snapshot hash 0x00 = a fresh, empty LiquidationRegistry). Seal is
    ///      empty since MockRiscZeroVerifier accepts any seal unconditionally.
    function _buildProof(address borrower_, address collateralAsset, address debtAsset)
        internal
        view
        returns (bytes memory seal, bytes memory journal)
    {
        bytes32 positionHash = keccak256(abi.encodePacked(borrower_, collateralAsset, debtAsset, block.chainid));
        seal = "";
        journal = abi.encode(positionHash, true, bytes32(0));
    }

    // ---------------------------------------------------------------------
    // Callback sender validation (fake pool attack)
    // ---------------------------------------------------------------------

    function test_RevertsOnFakePoolCallback() public {
        // An attacker who is not the real Aave Pool tries to invoke the flash loan callback
        // directly, e.g. to trick the contract into "liquidating" with attacker-controlled data.
        vm.prank(stranger);
        vm.expectRevert(SuperbVulture.Unauthorized.selector);
        liquidator.executeOperation(USDC, 1_000e6, 1e6, address(liquidator), "");
    }

    function test_RevertsOnFakeInitiator() public {
        // Even a call genuinely from the real Aave Pool address must have originated from an
        // executeLiquidation() call by this contract itself — not a flash loan initiated by
        // some other borrower/contract that merely names this contract as the receiver.
        vm.prank(AAVE_POOL);
        vm.expectRevert(SuperbVulture.Unauthorized.selector);
        liquidator.executeOperation(USDC, 1_000e6, 1e6, stranger, "");
    }

    // ---------------------------------------------------------------------
    // Access control
    // ---------------------------------------------------------------------

    function test_RevertsForUnauthorizedTrigger() public {
        SuperbVulture.LiquidationParams memory params = SuperbVulture.LiquidationParams({
            borrower: borrower,
            debtAsset: USDC,
            collateralAsset: WETH,
            debtToCover: 1_000e6,
            uniswapFee: UNISWAP_FEE_WETH_USDC,
            minProfit: 0
        });

        vm.prank(stranger);
        vm.expectRevert(SuperbVulture.Unauthorized.selector);
        liquidator.executeLiquidation(params, "", "");
    }

    // ---------------------------------------------------------------------
    // Fork-based liquidation scenarios
    // ---------------------------------------------------------------------

    /// @dev Supplies WETH and borrows USDC near max LTV for `borrower`, then warps time
    ///      forward until accrued variable interest pushes the health factor below 1.
    ///      Returns the USDC debt token balance (post-interest) at that point.
    function _createLiquidatablePosition() internal returns (uint256 debtBalance) {
        IPool pool = IPool(AAVE_POOL);
        IPriceOracleGetter oracle = IPriceOracleGetter(IPoolAddressesProvider(AAVE_ADDRESSES_PROVIDER).getPriceOracle());

        deal(WETH, borrower, 50e18);

        vm.startPrank(borrower);
        IERC20(WETH).approve(AAVE_POOL, type(uint256).max);
        pool.supply(WETH, 50e18, borrower, 0);

        (,, uint256 availableBorrowsBase,,,) = pool.getUserAccountData(borrower);
        uint256 usdcPrice = oracle.getAssetPrice(USDC);
        uint256 borrowAmount = (availableBorrowsBase * 1e6 * 99) / (usdcPrice * 100);

        pool.borrow(USDC, borrowAmount, 2, 0, borrower);
        vm.stopPrank();

        uint256 healthFactor;
        for (uint256 i = 0; i < 20; i++) {
            (,,,,, healthFactor) = pool.getUserAccountData(borrower);
            if (healthFactor < 1e18) break;
            vm.warp(block.timestamp + 365 days);
        }
        assertLt(healthFactor, 1e18, "position never became liquidatable");

        DataTypes.ReserveData memory reserveData = pool.getReserveData(USDC);
        debtBalance = IERC20(reserveData.variableDebtTokenAddress).balanceOf(borrower);
    }

    function test_ProfitableLiquidation_Fork() public {
        _fork();
        liquidator = _deployLiquidator();

        uint256 debtBalance = _createLiquidatablePosition();
        uint256 debtToCover = debtBalance / 2; // respect Aave's close-factor cap

        SuperbVulture.LiquidationParams memory params = SuperbVulture.LiquidationParams({
            borrower: borrower,
            debtAsset: USDC,
            collateralAsset: WETH,
            debtToCover: debtToCover,
            uniswapFee: UNISWAP_FEE_WETH_USDC,
            minProfit: 1e6 // require at least 1 USDC of profit
        });

        (bytes memory seal, bytes memory journal) = _buildProof(borrower, WETH, USDC);

        vm.prank(owner);
        liquidator.executeLiquidation(params, seal, journal);

        uint256 profit = IERC20(USDC).balanceOf(address(liquidator));
        assertGt(profit, 1e6, "liquidation did not yield expected minimum profit");

        vm.prank(owner);
        liquidator.withdrawProfit(USDC, profit);
        assertEq(IERC20(USDC).balanceOf(owner), profit);
    }

    function test_RevertsOnUnprofitableLiquidation_Fork() public {
        _fork();
        liquidator = _deployLiquidator();

        uint256 debtBalance = _createLiquidatablePosition();
        uint256 debtToCover = debtBalance / 2;

        SuperbVulture.LiquidationParams memory params = SuperbVulture.LiquidationParams({
            borrower: borrower,
            debtAsset: USDC,
            collateralAsset: WETH,
            debtToCover: debtToCover,
            uniswapFee: UNISWAP_FEE_WETH_USDC,
            minProfit: 1_000_000e6 // demand far more profit than any liquidation bonus can yield
        });

        (bytes memory seal, bytes memory journal) = _buildProof(borrower, WETH, USDC);

        vm.prank(owner);
        vm.expectRevert(); // UnprofitableLiquidation(amountOut, amountOwed) — dynamic amounts
        liquidator.executeLiquidation(params, seal, journal);
    }
}
