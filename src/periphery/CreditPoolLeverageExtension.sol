// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;

import {Ownable} from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import {IERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "lib/openzeppelin-contracts/contracts/token/ERC20/utils/SafeERC20.sol";
import {Address} from "lib/openzeppelin-contracts/contracts/utils/Address.sol";
import {ReentrancyGuardTransient} from "lib/openzeppelin-contracts/contracts/utils/ReentrancyGuardTransient.sol";
import {Math} from "lib/openzeppelin-contracts/contracts/utils/math/Math.sol";
import {SafeCast} from "lib/openzeppelin-contracts/contracts/utils/math/SafeCast.sol";

import {ICreditPool, ICreditPoolConstants} from "src/interfaces/ICreditPool.sol";
import {ICreditPoolExtension} from "src/interfaces/ICreditPoolExtension.sol";
import {ICreditPoolFactory} from "src/interfaces/ICreditPoolFactory.sol";

interface IMorphoFlashLender {
    function flashLoan(address token, uint256 assets, bytes calldata data) external;
}

struct SwapCall {
    address target;
    address spender;
    bytes data;
}

contract CreditPoolLeverageExtension is ICreditPoolExtension, ICreditPoolConstants, ReentrancyGuardTransient, Ownable {
    using SafeERC20 for IERC20;
    using SafeCast for uint256;

    struct CommonParams {
        ICreditPoolFactory factory;
        ICreditPool pool;
        IMorphoFlashLender flashLender;
        uint64 market;
        uint256 minHealthFactor;
        uint256 deadline;
        SwapCall swap;
    }

    struct LeverageParams {
        CommonParams common;
        uint128 collateralIn;
        uint128 flashAmount;
        uint128 minCollateralOut;
        uint128 maxDebt;
    }

    struct DeleverageParams {
        CommonParams common;
        uint128 debtToRepay;
        uint128 maxCollateralIn;
    }

    struct ReducePositionParams {
        CommonParams common;
        uint128 debtToRepay;
        uint128 minCollateralOut;
        address recipient;
    }

    enum Operation {
        Leverage,
        Repay
    }

    struct FlashLoanContext {
        ICreditPool pool;
        uint64 market;
        uint128 flashAmount;
        address account;
        IERC20 asset;
        IERC20 collateral;
        uint256 assetBefore;
        uint256 collateralBefore;
    }

    struct LeverageAmounts {
        uint128 collateralIn;
        uint128 minCollateralOut;
        uint128 maxDebt;
    }

    struct RepayAmounts {
        uint128 collateralToWithdraw;
        uint128 minCollateralOut;
        address recipient;
    }

    mapping(ICreditPoolFactory factory => bool allowed) public isFactoryAllowed;
    LeverageSwapExecutor public immutable swapExecutor;
    bytes32 private transient _expectedCallback;

    event FactoryAllowed(ICreditPoolFactory indexed factory);

    error InvalidFactory(address factory);
    error InvalidPool(address pool);
    error Expired();
    error InvalidPositionParams();
    error UnexpectedFlashLoanCallback();
    error MissingFlashLoanCallback();
    error BalanceMismatch(address token, uint256 expected, uint256 actual);
    error InsufficientCollateralOut(uint256 minimum, uint256 actual);
    error InsufficientHealthFactor(uint256 minimum, uint256 actual);
    error LeverageNotReduced();
    error HealthFactorChanged(uint256 beforeHF, uint256 afterHF);
    error UnexpectedPositionAfterRepayment();

    constructor(ICreditPoolFactory[] memory factories) Ownable(msg.sender) {
        for (uint256 i = 0; i < factories.length; ++i) {
            _addFactory(factories[i]);
        }
        swapExecutor = new LeverageSwapExecutor();
    }

    function addFactory(ICreditPoolFactory factory) external onlyOwner {
        _addFactory(factory);
    }

    function _addFactory(ICreditPoolFactory factory) private {
        if (address(factory).code.length == 0) revert InvalidFactory(address(factory));
        isFactoryAllowed[factory] = true;
        emit FactoryAllowed(factory);
    }

    function requiredActions() external pure override returns (uint256) {
        return DELEGATE_BORROW | DELEGATE_WITHDRAW | DELEGATE_WITHDRAW_COLLATERAL;
    }

    function description() external pure override returns (string memory) {
        return "CreditPool leverage extension";
    }

    function leverage(LeverageParams calldata params) external nonReentrant {
        CommonParams calldata common = params.common;
        _validatePool(common);
        if (params.collateralIn == 0 || params.flashAmount == 0 || params.minCollateralOut == 0)
            revert InvalidPositionParams();

        FlashLoanContext memory context = _flashLoanContext(common.pool, common.market, params.flashAmount);
        context.collateral.safeTransferFrom(msg.sender, address(this), params.collateralIn);

        LeverageAmounts memory amounts = LeverageAmounts(params.collateralIn, params.minCollateralOut, params.maxDebt);
        _flashLoan(context, common.flashLender, Operation.Leverage, common.swap, abi.encode(amounts));
        _requireHealthFactor(context, common.minHealthFactor);
    }

    function deleverage(DeleverageParams calldata params) external nonReentrant {
        CommonParams calldata common = params.common;
        _validatePool(common);
        uint128 debtBefore = common.pool.debtOf(common.market, msg.sender);
        if (params.debtToRepay == 0 || params.debtToRepay > debtBefore || params.maxCollateralIn == 0)
            revert InvalidPositionParams();
        uint128 collateralBefore = common.pool.collateralOf(common.market, msg.sender);

        FlashLoanContext memory context = _flashLoanContext(common.pool, common.market, params.debtToRepay);
        RepayAmounts memory amounts = RepayAmounts(params.maxCollateralIn, 0, address(0));
        _flashLoan(context, common.flashLender, Operation.Repay, common.swap, abi.encode(amounts));

        uint128 debtAfter = common.pool.debtOf(common.market, msg.sender);
        if (debtAfter != 0) {
            uint128 collateralAfter = common.pool.collateralOf(common.market, msg.sender);
            // Compare both positions at the same collateral price.
            if (uint256(debtAfter) * collateralBefore >= uint256(debtBefore) * collateralAfter)
                revert LeverageNotReduced();
        }
        _requireHealthFactor(context, common.minHealthFactor);
    }

    function reducePosition(ReducePositionParams calldata params) external nonReentrant {
        CommonParams calldata common = params.common;
        _validatePool(common);
        uint128 debtBefore = common.pool.debtOf(common.market, msg.sender);
        if (params.debtToRepay == 0 || params.debtToRepay > debtBefore || params.recipient == address(0))
            revert InvalidPositionParams();
        uint128 collateralBefore = common.pool.collateralOf(common.market, msg.sender);
        // Withdraw the repaid fraction, rounding down to leave any indivisible collateral in the pool.
        uint128 collateralToWithdraw = uint128(uint256(collateralBefore) * params.debtToRepay / debtBefore);
        if (params.minCollateralOut == 0 || params.minCollateralOut >= collateralToWithdraw) revert InvalidPositionParams();

        uint128 remainingDebt = debtBefore - params.debtToRepay;
        uint256 hfBefore = remainingDebt != 0 ? common.pool.getHealthFactor(common.market, msg.sender) : 0;
        FlashLoanContext memory context = _flashLoanContext(common.pool, common.market, params.debtToRepay);
        RepayAmounts memory amounts = RepayAmounts(collateralToWithdraw, params.minCollateralOut, params.recipient);
        _flashLoan(context, common.flashLender, Operation.Repay, common.swap, abi.encode(amounts));

        if (common.pool.debtOf(common.market, msg.sender) != remainingDebt ||
            common.pool.collateralOf(common.market, msg.sender) != collateralBefore - collateralToWithdraw)
            revert UnexpectedPositionAfterRepayment();

        if (remainingDebt != 0) {
            uint256 hfAfter = common.pool.getHealthFactor(common.market, msg.sender);
            uint256 minimum = Math.max(UNIT, common.minHealthFactor);
            if (hfAfter < minimum) revert InsufficientHealthFactor(minimum, hfAfter);
            // The pool rounds the collateral value before dividing by debt.
            uint256 hfDifference = hfAfter > hfBefore ? hfAfter - hfBefore : hfBefore - hfAfter;
            if (hfDifference > 1) revert HealthFactorChanged(hfBefore, hfAfter);
        }
    }

    function onMorphoFlashLoan(uint256 amount, bytes calldata data) external {
        bytes32 expected = _expectedCallback;
        if (expected == bytes32(0) || expected != keccak256(abi.encode(msg.sender, amount, keccak256(data))))
            revert UnexpectedFlashLoanCallback();
        _expectedCallback = bytes32(0);

        (Operation operation, FlashLoanContext memory context, SwapCall memory swap, bytes memory amounts) =
            abi.decode(data, (Operation, FlashLoanContext, SwapCall, bytes));
        _requireBalance(context.asset, address(this), context.assetBefore + amount);

        if (operation == Operation.Leverage) {
            _executeLeverage(context, abi.decode(amounts, (LeverageAmounts)), swap);
        } else {
            _executeRepayment(context, abi.decode(amounts, (RepayAmounts)), swap);
        }

        _requireBalance(context.asset, address(this), context.assetBefore + amount);
        context.asset.forceApprove(msg.sender, amount);
    }

    function _flashLoanContext(ICreditPool pool, uint64 market, uint128 flashAmount)
        private view returns (FlashLoanContext memory)
    {
        IERC20 asset = IERC20(pool.asset());
        IERC20 collateral = IERC20(pool.collateral());
        if (asset == collateral) revert InvalidPositionParams();

        return FlashLoanContext({
            pool: pool,
            market: market,
            flashAmount: flashAmount,
            account: msg.sender,
            asset: asset,
            collateral: collateral,
            assetBefore: asset.balanceOf(address(this)),
            collateralBefore: collateral.balanceOf(address(this))
        });
    }

    function _flashLoan(
        FlashLoanContext memory context,
        IMorphoFlashLender lender,
        Operation operation,
        SwapCall calldata swap,
        bytes memory amounts
    ) private {
        bytes memory data = abi.encode(operation, context, swap, amounts);
        _expectedCallback = keccak256(abi.encode(address(lender), uint256(context.flashAmount), keccak256(data)));
        lender.flashLoan(address(context.asset), context.flashAmount, data);
        if (_expectedCallback != bytes32(0)) revert MissingFlashLoanCallback();

        context.asset.forceApprove(address(lender), 0);
        _requireBalance(context.asset, address(this), context.assetBefore);
        _requireBalance(context.collateral, address(this), context.collateralBefore);
    }

    function _executeLeverage(
        FlashLoanContext memory context, LeverageAmounts memory amounts, SwapCall memory swap
    ) private {
        _requireBalance(context.collateral, address(this), context.collateralBefore + amounts.collateralIn);
        _executeSwap(context.asset, context.collateral, context.flashAmount, swap);
        _requireBalance(context.asset, address(this), context.assetBefore);

        uint256 totalCollateral = context.collateral.balanceOf(address(this)) - context.collateralBefore;
        uint256 collateralOut = totalCollateral - amounts.collateralIn;
        if (collateralOut < amounts.minCollateralOut)
            revert InsufficientCollateralOut(amounts.minCollateralOut, collateralOut);
        _depositCollateral(context, totalCollateral.toUint128());

        context.pool.borrow(context.account, context.market, context.flashAmount, amounts.maxDebt);
        context.pool.withdraw(context.account, address(this), context.flashAmount);
    }

    function _executeRepayment(
        FlashLoanContext memory context, RepayAmounts memory amounts, SwapCall memory swap
    ) private {
        _requireBalance(context.collateral, address(this), context.collateralBefore);
        _repayDebt(context);
        context.pool.withdrawCollateral(context.account, context.market, address(this), amounts.collateralToWithdraw);
        _requireBalance(context.collateral, address(this), context.collateralBefore + amounts.collateralToWithdraw);
        _executeSwap(context.collateral, context.asset, amounts.collateralToWithdraw - amounts.minCollateralOut, swap);

        uint256 remainingCollateral = context.collateral.balanceOf(address(this)) - context.collateralBefore;
        if (amounts.recipient != address(0)) {
            _returnCollateral(context.collateral, amounts.recipient, remainingCollateral, amounts.minCollateralOut);
        } else if (remainingCollateral != 0) {
            _depositCollateral(context, remainingCollateral.toUint128());
        }
    }

    function _repayDebt(FlashLoanContext memory context) private {
        context.asset.forceApprove(address(context.pool), context.flashAmount);
        context.pool.deposit(address(this), context.flashAmount);
        context.pool.repay(address(this), context.account, context.market, context.flashAmount);
        _requireBalance(context.asset, address(this), context.assetBefore);
    }

    function _executeSwap(IERC20 tokenIn, IERC20 tokenOut, uint128 maxAmountIn, SwapCall memory swap) private {
        address executor = address(swapExecutor);
        uint256 inputBefore = tokenIn.balanceOf(executor);
        tokenIn.safeTransfer(executor, maxAmountIn);
        _requireBalance(tokenIn, executor, inputBefore + maxAmountIn);

        swapExecutor.execute(tokenIn, tokenOut, maxAmountIn, inputBefore, swap);
        _requireBalance(tokenIn, executor, inputBefore);
    }

    function _depositCollateral(FlashLoanContext memory context, uint128 amount) private {
        IERC20 collateral = context.collateral;
        collateral.forceApprove(address(context.pool), amount);
        context.pool.depositCollateral(context.account, context.market, amount);
    }

    function _returnCollateral(IERC20 collateral, address recipient, uint256 amount, uint128 minimum) private {
        uint256 balanceBefore = collateral.balanceOf(recipient);
        collateral.safeTransfer(recipient, amount);
        uint256 received = collateral.balanceOf(recipient) - balanceBefore;
        if (received < minimum) revert InsufficientCollateralOut(minimum, received);
    }

    function _validatePool(CommonParams calldata common) private view {
        if (block.timestamp > common.deadline) revert Expired();
        if (!isFactoryAllowed[common.factory]) revert InvalidFactory(address(common.factory));
        if (!common.factory.isPool(address(common.pool))) revert InvalidPool(address(common.pool));
    }

    function _requireHealthFactor(FlashLoanContext memory context, uint256 minimum) private view {
        if (minimum != 0) {
            uint256 healthFactor = context.pool.getHealthFactor(context.market, context.account);
            if (healthFactor < minimum) revert InsufficientHealthFactor(minimum, healthFactor);
        }
    }

    function _requireBalance(IERC20 token, address account, uint256 expected) private view {
        uint256 actual = token.balanceOf(account);
        if (actual != expected) revert BalanceMismatch(address(token), expected, actual);
    }
}

// The extension holds the user's pool permissions. Arbitrary swap calldata runs from this executor.
contract LeverageSwapExecutor {
    using SafeERC20 for IERC20;

    address private immutable _controller = msg.sender;

    error Unauthorized();
    error OutputBalanceMismatch();

    function execute(
        IERC20 tokenIn, IERC20 tokenOut, uint128 maxAmountIn, uint256 inputBefore, SwapCall calldata swap
    ) external {
        if (msg.sender != _controller) revert Unauthorized();

        uint256 outputBefore = tokenOut.balanceOf(address(this));
        if (swap.spender != address(0)) tokenIn.forceApprove(swap.spender, maxAmountIn);
        Address.functionCall(swap.target, swap.data);
        if (swap.spender != address(0)) tokenIn.forceApprove(swap.spender, 0);

        uint256 inputLeft = tokenIn.balanceOf(address(this)) - inputBefore;
        if (inputLeft != 0) tokenIn.safeTransfer(_controller, inputLeft);
        uint256 output = tokenOut.balanceOf(address(this)) - outputBefore;
        if (output != 0) tokenOut.safeTransfer(_controller, output);
        if (tokenOut.balanceOf(address(this)) != outputBefore) revert OutputBalanceMismatch();
    }
}
