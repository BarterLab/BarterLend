// SPDX-License-Identifier: GPL-2.0-or-later
pragma solidity ^0.8.29;

import { Ownable } from "lib/openzeppelin-contracts/contracts/access/Ownable.sol";
import { IERC20 } from "lib/openzeppelin-contracts/contracts/token/ERC20/IERC20.sol";

import { IMorphoFlashLender, CreditPoolLeverageExtension, SwapCall } from "./CreditPoolLeverageExtension.sol";
import { ICreditPoolExtension } from "src/interfaces/ICreditPoolExtension.sol";
import { ICreditPoolFactory } from "src/interfaces/ICreditPoolFactory.sol";
import { CreditPoolTestSuite, MockCreditPoolFactoryRegistry } from "test/CreditPool/0_base.t.sol";

contract LeverageTestLender is IMorphoFlashLender {
    bool private _alterCallbackData;

    function alterCallbackData() external {
        _alterCallbackData = true;
    }

    function flashLoan(address token, uint256 amount, bytes calldata data) external {
        IERC20(token).transfer(msg.sender, amount);
        bytes memory callbackData = _alterCallbackData ? bytes.concat(data, hex"00") : data;
        CreditPoolLeverageExtension(msg.sender).onMorphoFlashLoan(amount, callbackData);
        IERC20(token).transferFrom(msg.sender, address(this), amount);
    }
}

contract LeverageTestSpender {
    function pull(IERC20 token, address from, address recipient, uint256 amount) external {
        token.transferFrom(from, recipient, amount);
    }
}

contract LeverageTestRouter {
    LeverageTestSpender public immutable spender = new LeverageTestSpender();
    address public lastCaller;

    function swap(IERC20 input, IERC20 output, uint256 amountIn, uint256 amountOut, address recipient) external {
        lastCaller = msg.sender;
        spender.pull(input, msg.sender, address(this), amountIn);
        output.transfer(recipient, amountOut);
    }
}

contract CreditPoolLeverageExtensionTest is CreditPoolTestSuite {
    CreditPoolLeverageExtension private _extension;
    MockCreditPoolFactoryRegistry private _secondFactory;
    LeverageTestLender private _lender;
    LeverageTestRouter private _swapRouter;
    address private _spender;
    address private _user;
    address private _recipient;

    function beforeEach() public override {
        _secondFactory = new MockCreditPoolFactoryRegistry();
        ICreditPoolFactory[] memory factories = new ICreditPoolFactory[](2);
        factories[0] = rolloverFactory;
        factories[1] = _secondFactory;
        _extension = new CreditPoolLeverageExtension(factories);
        _lender = new LeverageTestLender();
        _swapRouter = new LeverageTestRouter();
        _spender = address(_swapRouter.spender());
        _user = makeAddr("leveraged depositor");
        _recipient = makeAddr("collateral recipient");

        _deposit(provider_A, 100e18);
        vm.prank(provider_A); pool.placeProvideOrder(provider_A, markets[0], 10 * APR_PERCENT, 100e18);
        _deposit(_user, 7e18);
        uint256 actions = _extension.requiredActions();
        vm.prank(_user); pool.setDelegate(address(_extension), actions);
        vm.prank(_user); collateral.mint(100e18);
        vm.prank(_user); collateral.approve(address(_extension), 100e18);
        vm.prank(address(_lender)); asset.mint(100e18);
        vm.prank(address(_swapRouter)); collateral.mint(100e18);
    }

    function test_required_actions_and_description() public view {
        ICreditPoolExtension extension = _extension;
        assertEq(extension.requiredActions(), DELEGATE_BORROW | DELEGATE_WITHDRAW | DELEGATE_WITHDRAW_COLLATERAL);
        assertEq(extension.description(), "CreditPool leverage extension");
    }

    function test_owner_can_add_the_first_factory_to_an_empty_allowlist() public {
        CreditPoolLeverageExtension extension = new CreditPoolLeverageExtension(new ICreditPoolFactory[](0));
        assertEq(extension.isFactoryAllowed(rolloverFactory), false);
        extension.addFactory(rolloverFactory);
        assertEq(extension.isFactoryAllowed(rolloverFactory), true);
    }

    function test_owner_can_add_a_factory_after_deployment() public {
        MockCreditPoolFactoryRegistry factory = new MockCreditPoolFactoryRegistry();
        factory.setPool(address(pool), true);
        assertEq(_extension.owner(), address(this));
        assertEq(_extension.isFactoryAllowed(factory), false);

        vm.expectEmit(address(_extension));
        emit CreditPoolLeverageExtension.FactoryAllowed(factory);
        _extension.addFactory(factory);
        assertEq(_extension.isFactoryAllowed(factory), true);

        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.factory = factory;
        vm.prank(_user); _extension.leverage(params);
        assertEq(pool.debtOf(markets[0], _user), 88e18);
    }

    function test_only_owner_can_add_a_factory() public {
        MockCreditPoolFactoryRegistry factory = new MockCreditPoolFactoryRegistry();
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, _user));
        vm.prank(_user); _extension.addFactory(factory);
        assertEq(_extension.isFactoryAllowed(factory), false);
    }

    function test_owner_cannot_add_a_factory_without_code() public {
        address factory = makeAddr("factory without code");
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.InvalidFactory.selector, factory));
        _extension.addFactory(ICreditPoolFactory(factory));
    }

    function test_opens_position_and_repays_loan_from_new_borrow_only() public {
        address executor = address(_extension.swapExecutor());
        vm.prank(_user); _extension.leverage(_params(_swap(80e18, 80e18, executor)));

        assertEq(pool.collateralOf(markets[0], _user), 180e18);
        assertEq(pool.debtOf(markets[0], _user), 88e18);
        assertEq(pool.getHealthFactor(markets[0], _user), 1_022_727_272_727_272_727);
        assertEq(pool.balanceOf(_user), 7e18);
        assertEq(asset.balanceOf(address(_lender)), 100e18);
        assertEq(asset.balanceOf(address(_extension)), 0);
        assertEq(collateral.balanceOf(address(_extension)), 0);
        assertEq(asset.balanceOf(executor), 0);
        assertEq(collateral.balanceOf(executor), 0);
        assertEq(asset.allowance(executor, _spender), 0);
        assertEq(asset.allowance(address(_extension), address(_lender)), 0);
        assertEq(collateral.allowance(address(_extension), address(pool)), 0);
        assertEq(_swapRouter.lastCaller(), executor);
        assertEq(pool.getDelegateActions(_user, executor), 0);
    }

    function test_accepts_a_pool_registered_by_the_second_allowed_factory() public {
        _secondFactory.setPool(address(pool), true);
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.factory = _secondFactory;
        vm.prank(_user); _extension.leverage(params);

        assertEq(pool.collateralOf(markets[0], _user), 180e18);
    }

    function test_rejects_a_pool_from_an_unlisted_factory() public {
        MockCreditPoolFactoryRegistry unlistedFactory = new MockCreditPoolFactoryRegistry();
        unlistedFactory.setPool(address(pool), true);
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.factory = unlistedFactory;
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.InvalidFactory.selector, address(unlistedFactory)));
        vm.prank(_user); _extension.leverage(params);
    }

    function test_rejects_a_pool_missing_from_the_selected_factory_registry() public {
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.factory = _secondFactory;
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.InvalidPool.selector, address(pool)));
        vm.prank(_user); _extension.leverage(params);
    }

    function test_low_swap_output_reverts_even_with_preexisting_collateral() public {
        vm.prank(address(_extension)); collateral.mint(10e18);
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.InsufficientCollateralOut.selector, 80e18, 79e18));
        vm.prank(_user); _extension.leverage(_params(_swap(80e18, 79e18, address(_extension))));

        assertEq(pool.collateralOf(markets[0], _user), 0);
        assertEq(pool.debtOf(markets[0], _user), 0);
        assertEq(collateral.balanceOf(_user), 100e18);
        assertEq(asset.balanceOf(address(_lender)), 100e18);
    }

    function test_swap_must_spend_the_full_flash_loan() public {
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.BalanceMismatch.selector, address(asset), 0, 1e18));
        vm.prank(_user); _extension.leverage(_params(_swap(79e18, 80e18, address(_extension))));
    }

    function test_debt_above_limit_reverts_the_swap_and_deposit() public {
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.maxDebt = 87e18;
        vm.expectRevert(abi.encodeWithSelector(BorrowDebtExceeded.selector, 88e18, 87e18));
        vm.prank(_user); _extension.leverage(params);

        assertEq(collateral.balanceOf(_user), 100e18);
        assertEq(collateral.balanceOf(address(_swapRouter)), 100e18);
        assertEq(pool.collateralOf(markets[0], _user), 0);
    }

    function test_health_factor_below_minimum_reverts_the_position_and_swap() public {
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.minHealthFactor = 1.03e18;
        vm.expectRevert(
            abi.encodeWithSelector(CreditPoolLeverageExtension.InsufficientHealthFactor.selector, 1.03e18, 1_022_727_272_727_272_727)
        );
        vm.prank(_user); _extension.leverage(params);

        assertEq(pool.debtOf(markets[0], _user), 0);
        assertEq(pool.collateralOf(markets[0], _user), 0);
        assertEq(collateral.balanceOf(_user), 100e18);
        assertEq(collateral.balanceOf(address(_swapRouter)), 100e18);
    }

    function test_leverage_accepts_the_requested_flash_amount_for_a_healthy_position() public {
        priceOracle.setPriceFraction(79, 80);
        CreditPoolLeverageExtension.LeverageParams memory params = _params(_swap(80e18, 80e18, address(_extension)));
        params.common.minHealthFactor = UNIT;
        vm.prank(_user); _extension.leverage(params);

        assertEq(pool.collateralOf(markets[0], _user), 180e18);
        assertEq(pool.debtOf(markets[0], _user), 88e18);
    }

    function test_callback_rejects_altered_data_from_selected_lender() public {
        _lender.alterCallbackData();
        vm.expectRevert(CreditPoolLeverageExtension.UnexpectedFlashLoanCallback.selector);
        vm.prank(_user); _extension.leverage(_params(_swap(80e18, 80e18, address(_extension))));
    }

    function test_callback_requires_an_active_flash_loan() public {
        vm.expectRevert(CreditPoolLeverageExtension.UnexpectedFlashLoanCallback.selector);
        vm.prank(address(_lender)); _extension.onMorphoFlashLoan(80e18, "");
    }

    function test_deleverage_reduces_ltv_and_redeposits_unused_collateral() public {
        _openPositionForRepayment();
        address executor = address(_extension.swapExecutor());
        CreditPoolLeverageExtension.DeleverageParams memory params =
            _deleverageParams(55e18, _repaymentSwap(45e18, 44e18, executor));
        params.common.minHealthFactor = 1.5e18;
        vm.prank(_user); _extension.deleverage(params);

        assertEq(pool.debtOf(markets[0], _user), 44e18);
        assertEq(pool.collateralOf(markets[0], _user), 135e18);
        assertEq(pool.getHealthFactor(markets[0], _user), 1_534_090_909_090_909_090);
        assertEq(collateral.balanceOf(_user), 0);
        assertEq(pool.balanceOf(_user), 7e18);
        assertEq(pool.balanceOf(address(_extension)), 0);
        assertEq(asset.balanceOf(address(_lender)), 100e18);
        assertEq(asset.balanceOf(address(_extension)), 0);
        assertEq(collateral.balanceOf(address(_extension)), 0);
        assertEq(asset.balanceOf(executor), 0);
        assertEq(collateral.balanceOf(executor), 0);
        assertEq(asset.allowance(address(_extension), address(pool)), 0);
        assertEq(asset.allowance(address(_extension), address(_lender)), 0);
        assertEq(collateral.allowance(executor, _spender), 0);
    }

    function test_deleverage_reverts_when_the_swap_would_increase_ltv() public {
        _openPositionForRepayment();
        vm.expectRevert(CreditPoolLeverageExtension.LeverageNotReduced.selector);
        vm.prank(_user); _extension.deleverage(_deleverageParams(91e18, _repaymentSwap(91e18, 44e18, address(_extension))));

        assertEq(pool.debtOf(markets[0], _user), 88e18);
        assertEq(pool.collateralOf(markets[0], _user), 180e18);
    }

    function test_repayment_swap_cannot_use_preexisting_extension_assets() public {
        _openPositionForRepayment();
        vm.prank(address(_extension)); asset.mint(1e18);
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.BalanceMismatch.selector, address(asset), 45e18, 44e18));
        vm.prank(_user); _extension.deleverage(_deleverageParams(45e18, _repaymentSwap(44e18, 43e18, address(_extension))));

        assertEq(pool.debtOf(markets[0], _user), 88e18);
        assertEq(asset.balanceOf(address(_extension)), 1e18);
    }

    function test_reduce_position_closes_without_reading_health_factor() public {
        _openPositionForRepayment();
        vm.prank(address(_swapRouter)); asset.mint(8e18);
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(88e18, 88e18, address(_extension)));
        params.debtToRepay = 88e18;
        params.common.minHealthFactor = 2e18;
        vm.expectCall(address(pool), abi.encodeCall(pool.getHealthFactor, (markets[0], _user)), 0);
        vm.expectCall(address(priceOracle), abi.encodeCall(priceOracle.getPrice, ()), 0);
        vm.prank(_user); _extension.reducePosition(params);

        assertEq(pool.debtOf(markets[0], _user), 0);
        assertEq(pool.collateralOf(markets[0], _user), 0);
        assertEq(collateral.balanceOf(_recipient), 92e18);
        assertEq(asset.balanceOf(address(_lender)), 100e18);
    }

    function test_reduce_position_rejects_repayment_above_debt() public {
        _openPositionForRepayment();
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(88e18, 88e18, address(_extension)));
        params.debtToRepay = 88e18 + 1;
        vm.expectRevert(CreditPoolLeverageExtension.InvalidPositionParams.selector);
        vm.prank(_user); _extension.reducePosition(params);
    }

    function test_reduce_position_preserves_ltv_and_returns_excess_collateral() public {
        _openPositionForRepayment();
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(44e18, 44e18, address(_extension)));
        params.common.minHealthFactor = 1_022_727_272_727_272_727;
        vm.prank(_user); _extension.reducePosition(params);

        assertEq(pool.debtOf(markets[0], _user), 44e18);
        assertEq(pool.collateralOf(markets[0], _user), 90e18);
        assertEq(pool.getHealthFactor(markets[0], _user), 1_022_727_272_727_272_727);
        assertEq(collateral.balanceOf(_recipient), 46e18);
        assertEq(collateral.balanceOf(_user), 0);
        assertEq(pool.balanceOf(_user), 7e18);
        assertEq(asset.balanceOf(address(_lender)), 100e18);
        assertEq(asset.balanceOf(address(_extension)), 0);
        assertEq(collateral.balanceOf(address(_extension)), 0);
    }

    function test_reduce_position_rounds_withdrawal_down_and_accepts_one_wei_hf_difference() public {
        _openPositionForRepayment();
        priceOracle.setPriceFraction(50, 1);
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(44e18, 44e18 - 1, address(_extension)));
        params.debtToRepay = 44e18 - 1;
        assertEq(pool.getHealthFactor(markets[0], _user), 51_136_363_636_363_636_363);
        vm.prank(_user); _extension.reducePosition(params);

        assertEq(pool.getHealthFactor(markets[0], _user), 51_136_363_636_363_636_364);
        assertEq(pool.debtOf(markets[0], _user), 44e18 + 1);
        assertEq(pool.collateralOf(markets[0], _user), 90e18 + 3);
        assertEq(collateral.balanceOf(_recipient), 46e18 - 3);
    }

    function test_reduce_position_reverts_if_hf_changes_by_more_than_one_wei() public {
        _openPositionForRepayment();
        priceOracle.setPriceFraction(50, 1);
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(78e18, 78e18, address(_extension)));
        params.debtToRepay = 78e18;
        vm.expectRevert(abi.encodeWithSelector(
            CreditPoolLeverageExtension.HealthFactorChanged.selector, 51_136_363_636_363_636_363, 51_136_363_636_363_636_365
        ));
        vm.prank(_user); _extension.reducePosition(params);

        assertEq(pool.debtOf(markets[0], _user), 88e18);
        assertEq(collateral.balanceOf(_recipient), 0);
    }

    function test_reduce_position_allows_one_wei_hf_decrease_within_user_limit() public {
        _openPositionForRepayment();
        // Quoting the remaining 90% of the collateral rounds its value down by a fraction of a wei.
        priceOracle.setPriceFraction(176e18 + 176, 180e18);
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(8.8e18, 8.8e18, address(_extension)));
        params.debtToRepay = 8.8e18;
        params.minCollateralOut = 9e18;
        params.common.minHealthFactor = UNIT + 1;
        assertEq(pool.getHealthFactor(markets[0], _user), UNIT + 1);
        vm.expectRevert(abi.encodeWithSelector(CreditPoolLeverageExtension.InsufficientHealthFactor.selector, UNIT + 1, UNIT));
        vm.prank(_user); _extension.reducePosition(params);

        params.common.minHealthFactor = UNIT;
        vm.prank(_user); _extension.reducePosition(params);
        assertEq(pool.getHealthFactor(markets[0], _user), UNIT);
        assertEq(collateral.balanceOf(_recipient), 9.2e18);
    }

    function test_reduce_position_requires_a_recipient() public {
        _openPositionForRepayment();
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(44e18, 44e18, address(_extension)));
        params.recipient = address(0);
        vm.expectRevert(CreditPoolLeverageExtension.InvalidPositionParams.selector);
        vm.prank(_user); _extension.reducePosition(params);
    }

    function test_reduce_position_reserves_the_users_minimum_collateral_from_the_swap() public {
        _openPositionForRepayment();
        address executor = address(_extension.swapExecutor());
        CreditPoolLeverageExtension.ReducePositionParams memory params =
            _reduceParams(_repaymentSwap(44e18, 44e18, executor));
        params.minCollateralOut = 47e18;
        vm.expectRevert(abi.encodeWithSelector(ERC20InsufficientAllowance.selector, _spender, 43e18, 44e18));
        vm.prank(_user); _extension.reducePosition(params);

        assertEq(pool.debtOf(markets[0], _user), 88e18);
        assertEq(pool.collateralOf(markets[0], _user), 180e18);
    }

    function _openPositionForRepayment() private {
        vm.prank(_user); _extension.leverage(_params(_swap(80e18, 80e18, address(_extension))));
    }

    function _commonParams(SwapCall memory swap, uint256 minHealthFactor)
        private view returns (CreditPoolLeverageExtension.CommonParams memory)
    {
        return CreditPoolLeverageExtension.CommonParams({
            factory: rolloverFactory,
            pool: pool,
            flashLender: _lender,
            market: markets[0],
            minHealthFactor: minHealthFactor,
            deadline: block.timestamp,
            swap: swap
        });
    }

    function _params(SwapCall memory swap) private view returns (CreditPoolLeverageExtension.LeverageParams memory) {
        return CreditPoolLeverageExtension.LeverageParams({
            common: _commonParams(swap, 1_022_727_272_727_272_727),
            collateralIn: 100e18,
            flashAmount: 80e18,
            minCollateralOut: 80e18,
            maxDebt: 88e18
        });
    }

    function _swap(uint256 amountIn, uint256 amountOut, address recipient) private view returns (SwapCall memory) {
        return SwapCall({
            target: address(_swapRouter),
            spender: _spender,
            data: abi.encodeCall(_swapRouter.swap, (asset, collateral, amountIn, amountOut, recipient))
        });
    }

    function _deleverageParams(uint128 maxCollateralIn, SwapCall memory swap)
        private view returns (CreditPoolLeverageExtension.DeleverageParams memory)
    {
        return CreditPoolLeverageExtension.DeleverageParams({
            common: _commonParams(swap, 0),
            debtToRepay: 44e18,
            maxCollateralIn: maxCollateralIn
        });
    }

    function _reduceParams(SwapCall memory swap)
        private view returns (CreditPoolLeverageExtension.ReducePositionParams memory)
    {
        return CreditPoolLeverageExtension.ReducePositionParams({
            common: _commonParams(swap, 0),
            debtToRepay: 44e18,
            minCollateralOut: 45e18,
            recipient: _recipient
        });
    }

    function _repaymentSwap(uint256 collateralIn, uint256 assetOut, address recipient)
        private view returns (SwapCall memory)
    {
        return SwapCall({
            target: address(_swapRouter),
            spender: _spender,
            data: abi.encodeCall(_swapRouter.swap, (collateral, asset, collateralIn, assetOut, recipient))
        });
    }
}
