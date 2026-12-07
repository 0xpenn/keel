// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {SafeCast} from "@openzeppelin/contracts/utils/math/SafeCast.sol";
import {IKeelVault} from "./interfaces/IKeelVault.sol";
import {IPriceOracle} from "./interfaces/IPriceOracle.sol";

/// @title KeelEngine
/// @notice Trader side of Keel: holds collateral and positions.
/// @dev Size, collateral, PnL and fees are all in token units (collateral is a 1 USD stablecoin).
///      Prices and the borrow rate/index are 1e18-scaled.
contract KeelEngine is Ownable, ReentrancyGuard {
    using SafeERC20 for IERC20;
    using Math for uint256;
    using SafeCast for uint256;

    uint256 public constant BPS = 10_000;
    uint256 public constant PRECISION = 1e18;
    uint256 public constant MAX_POSITION_FEE_BPS = 100; // 1% of the size change
    uint256 public constant MAX_BORROW_RATE = PRECISION / 365 days; // 100% per year, per second

    struct Position {
        address owner;
        bytes32 market;
        bool isLong;
        uint256 size; // notional, token units
        uint256 collateral; // token units
        uint256 entryPrice; // 1e18-scaled
        uint256 borrowIndex; // value of the global borrowIndex when fees were last settled
    }

    IERC20 public immutable asset;
    IKeelVault public immutable vault;
    IPriceOracle public immutable oracle;

    uint256 public maxLeverage; // max size / collateral
    uint256 public positionFeeBps; // % of size change, charged from collateral
    uint256 public maintenanceMarginBps; // liquidatable below this share of size
    uint256 public liquidationFeeBps; // % of position size, capped at remaining collateral
    uint256 public borrowRate; // fee per unit of size per second, 1e18-scaled
    uint256 public borrowIndex; // cumulative fee per unit of size, 1e18-scaled
    uint256 public lastIndexUpdate;

    uint256 public nextPositionId = 1;
    mapping(uint256 => Position) public positions;

    event RiskSet(uint256 maxLeverage, uint256 positionFeeBps, uint256 maintenanceMarginBps, uint256 liquidationFeeBps);
    event BorrowRateSet(uint256 borrowRate);
    event PositionOpened(
        uint256 indexed id,
        address indexed owner,
        bytes32 indexed market,
        bool isLong,
        uint256 size,
        uint256 collateral,
        uint256 entryPrice
    );
    event PositionIncreased(uint256 indexed id, uint256 sizeDelta, uint256 collateralDelta, uint256 newEntryPrice);
    event PositionClosed(uint256 indexed id, uint256 collateralReturned);
    event BorrowFeePaid(uint256 indexed id, uint256 fee);

    error ZeroAmount();
    error InvalidParam();
    error LeverageTooHigh();
    error NotPositionOwner();

    constructor(
        IKeelVault vault_,
        IPriceOracle oracle_,
        address admin,
        uint256 maxLev,
        uint256 positionFeeBps_,
        uint256 maintenanceBps,
        uint256 liquidationFeeBps_,
        uint256 borrowRate_
    ) Ownable(admin) {
        vault = vault_;
        oracle = oracle_;
        asset = IERC20(vault_.asset()); // same token as the vault, by construction
        lastIndexUpdate = block.timestamp;
        _setRisk(maxLev, positionFeeBps_, maintenanceBps, liquidationFeeBps_);
        _setBorrowRate(borrowRate_);
    }

    // ---- admin ----

    function setRisk(uint256 maxLev, uint256 positionFeeBps_, uint256 maintenanceBps, uint256 liquidationFeeBps_)
        external
        onlyOwner
    {
        _setRisk(maxLev, positionFeeBps_, maintenanceBps, liquidationFeeBps_);
    }

    function setBorrowRate(uint256 rate) external onlyOwner {
        _setBorrowRate(rate);
    }

    function _setRisk(uint256 maxLev, uint256 positionFeeBps_, uint256 maintenanceBps, uint256 liquidationFeeBps_)
        internal
    {
        if (
            maxLev == 0 || positionFeeBps_ > MAX_POSITION_FEE_BPS || maintenanceBps == 0
                || liquidationFeeBps_ > maintenanceBps || maintenanceBps * maxLev >= BPS
        ) revert InvalidParam();
        (maxLeverage, positionFeeBps, maintenanceMarginBps, liquidationFeeBps) =
        (maxLev, positionFeeBps_, maintenanceBps, liquidationFeeBps_);
        emit RiskSet(maxLev, positionFeeBps_, maintenanceBps, liquidationFeeBps_);
    }

    /// @dev Settles the index at the old rate first, so a rate change never reprices the past.
    function _setBorrowRate(uint256 rate) internal {
        if (rate > MAX_BORROW_RATE) revert InvalidParam();
        _accrueIndex();
        borrowRate = rate;
        emit BorrowRateSet(rate);
    }

    /// @dev Advances the meter: index += rate × seconds since the last update.
    function _accrueIndex() internal {
        borrowIndex += borrowRate * (block.timestamp - lastIndexUpdate);
        lastIndexUpdate = block.timestamp;
    }

    /// @notice Borrowing fee a position owes right now, without settling it.
    function pendingBorrowFee(uint256 id) external view returns (uint256) {
        Position memory p = positions[id];
        if (p.owner == address(0)) revert NotPositionOwner();
        return _pendingFee(p);
    }

    /// @dev fee = size × (meter now − meter at last settlement) / 1e18, rounded up.
    function _pendingFee(Position memory p) internal view returns (uint256) {
        uint256 index = borrowIndex + borrowRate * (block.timestamp - lastIndexUpdate);
        return p.size.mulDiv(index - p.borrowIndex, PRECISION, Math.Rounding.Ceil);
    }

    /// @dev Moves the fee from the position's collateral to the vault (LPs) and resets its meter reading.
    ///      Any shortfall beyond the collateral is not collected (bad debt, handled by liquidation).
    function _settleFee(uint256 id, Position storage p) internal {
        _accrueIndex();
        uint256 paid = Math.min(_pendingFee(p), p.collateral);
        p.borrowIndex = borrowIndex;
        if (paid > 0) {
            p.collateral -= paid;
            asset.safeTransfer(address(vault), paid);
            emit BorrowFeePaid(id, paid);
        }
    }

    // ---- traders ----

    /// @notice Open a position of `size` notional backed by `collateral`.
    function openPosition(bytes32 market, bool isLong, uint256 size, uint256 collateral)
        external
        nonReentrant
        returns (uint256 id)
    {
        if (size == 0 || collateral == 0) revert ZeroAmount();
        if (size > collateral * maxLeverage) revert LeverageTooHigh();

        uint256 price = oracle.getPrice(market); // reverts if disabled, bad or stale
        _accrueIndex();

        id = nextPositionId++;
        positions[id] = Position(msg.sender, market, isLong, size, collateral, price, borrowIndex);

        asset.safeTransferFrom(msg.sender, address(this), collateral);
        vault.reserve(size); // reverts if it would breach the utilization cap

        emit PositionOpened(id, msg.sender, market, isLong, size, collateral, price);
    }

    /// @notice Grow a position, optionally topping up collateral. Entry price becomes size-weighted.
    function increasePosition(uint256 id, uint256 sizeDelta, uint256 collateralDelta) external nonReentrant {
        Position storage p = positions[id];
        if (p.owner != msg.sender) revert NotPositionOwner();
        if (sizeDelta == 0) revert ZeroAmount();

        _settleFee(id, p); // collateral is now net of the borrowing fee

        uint256 newSize = p.size + sizeDelta;
        uint256 newCollateral = p.collateral + collateralDelta;
        if (newSize > newCollateral * maxLeverage) revert LeverageTooHigh();

        uint256 price = oracle.getPrice(p.market);
        p.entryPrice = (p.size * p.entryPrice + sizeDelta * price) / newSize;
        p.size = newSize;
        p.collateral = newCollateral;

        if (collateralDelta > 0) asset.safeTransferFrom(msg.sender, address(this), collateralDelta);
        vault.reserve(sizeDelta);

        emit PositionIncreased(id, sizeDelta, collateralDelta, p.entryPrice);
    }

    /// @notice Close a position: pay the borrowing fee, unlock its reserve, return what's left of the collateral.
    function closePosition(uint256 id) external nonReentrant {
        Position storage p = positions[id];
        if (p.owner != msg.sender) revert NotPositionOwner();

        _settleFee(id, p);
        uint256 size = p.size;
        uint256 collateral = p.collateral;
        delete positions[id];

        vault.release(size);
        asset.safeTransfer(msg.sender, collateral);
        emit PositionClosed(id, collateral);
    }

    // ---- views ----

    /// @notice Unrealized PnL of a position at the current oracle price (token units).
    function getPnl(uint256 id) external view returns (int256) {
        Position memory p = positions[id];
        if (p.owner == address(0)) revert NotPositionOwner();
        return _pnl(p, oracle.getPrice(p.market));
    }

    /// @dev Long: size × (P − entry) / entry. Short: size × (entry − P) / entry.
    ///      Profit rounds down and is capped at `size`; loss rounds up.
    function _pnl(Position memory p, uint256 price) internal pure returns (int256) {
        bool up = price > p.entryPrice;
        uint256 diff = up ? price - p.entryPrice : p.entryPrice - price;
        if (up == p.isLong) {
            return Math.min(p.size.mulDiv(diff, p.entryPrice), p.size).toInt256();
        }
        return -p.size.mulDiv(diff, p.entryPrice, Math.Rounding.Ceil).toInt256();
    }
}
