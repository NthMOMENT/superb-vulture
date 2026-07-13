// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

/// @dev Minimal mocks of the Aave V3 surface AaveLiquidator touches, so the liquidation +
///      flash-loan-repayment + profitability logic can be unit tested without a mainnet fork.
///      These are NOT full IPool/IPoolAddressesProvider implementations — only the functions
///      AaveLiquidator actually calls, matched by selector via the interface cast in the base contract.
contract MockERC20 {
    string public name;
    mapping(address => uint256) public balanceOf;
    mapping(address => mapping(address => uint256)) public allowance;

    constructor(string memory _name) {
        name = _name;
    }

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function approve(address spender, uint256 amount) external returns (bool) {
        allowance[msg.sender][spender] = amount;
        return true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        _transfer(msg.sender, to, amount);
        return true;
    }

    function transferFrom(address from, address to, uint256 amount) external returns (bool) {
        uint256 allowed = allowance[from][msg.sender];
        require(allowed >= amount, "allowance");
        if (allowed != type(uint256).max) allowance[from][msg.sender] = allowed - amount;
        _transfer(from, to, amount);
        return true;
    }

    function _transfer(address from, address to, uint256 amount) internal {
        require(balanceOf[from] >= amount, "balance");
        balanceOf[from] -= amount;
        balanceOf[to] += amount;
    }
}

interface IFlashBorrower {
    function executeOperation(address asset, uint256 amount, uint256 premium, address initiator, bytes calldata params)
        external
        returns (bool);
}

contract MockPool {
    uint256 public constant PREMIUM_BPS = 9; // 0.09%, matches Aave V3 mainnet default
    /// @dev bonus paid out on top of debtToCover, in basis points of the collateral leg.
    uint256 public liquidationBonusBps = 500; // 5%

    function setLiquidationBonusBps(uint256 bps) external {
        liquidationBonusBps = bps;
    }

    function flashLoanSimple(address receiverAddress, address asset, uint256 amount, bytes calldata params, uint16)
        external
    {
        uint256 premium = (amount * PREMIUM_BPS) / 10_000;
        MockERC20(asset).mint(receiverAddress, amount);

        bool ok = IFlashBorrower(receiverAddress).executeOperation(asset, amount, premium, msg.sender, params);
        require(ok, "callback failed");

        require(MockERC20(asset).transferFrom(receiverAddress, address(this), amount + premium), "repay failed");
    }

    /// @dev Pulls debtToCover from the caller and pays out collateral at debtToCover + bonus,
    ///      1:1 price for simplicity (mock has no oracle).
    function liquidationCall(address collateralAsset, address debtAsset, address, uint256 debtToCover, bool) external {
        require(MockERC20(debtAsset).transferFrom(msg.sender, address(this), debtToCover), "debt pull failed");
        uint256 collateralOut = debtToCover + (debtToCover * liquidationBonusBps) / 10_000;
        MockERC20(collateralAsset).mint(msg.sender, collateralOut);
    }
}

contract MockAddressesProvider {
    address public pool;

    constructor(address _pool) {
        pool = _pool;
    }

    function getPool() external view returns (address) {
        return pool;
    }
}
