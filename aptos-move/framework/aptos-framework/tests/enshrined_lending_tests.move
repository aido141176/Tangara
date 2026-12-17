#[test_only]
module aptos_framework::enshrined_lending_tests {
    use aptos_framework::account;
    use aptos_framework::defi_assets;
    use aptos_framework::defi_oracle;
    use aptos_framework::enshrined_lending::{
        accrue_interest,
        borrow,
        deposit_collateral,
        liquidate,
        market_config,
        position_balances,
        protocol_reserve_balance,
        repay,
        supply,
        withdraw_collateral,
    };
    use aptos_framework::genesis;
    use aptos_framework::primary_fungible_store;
    use aptos_framework::timestamp;

    const BASE_RATE_BPS: u64 = 100;
    const YEAR_SECS: u64 = 31_536_000;

    #[test(aptos_framework = @0x1)]
    fun test_genesis_risk_parameters_and_empty_markets(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let (ltv, threshold, bonus, supplied, borrowed, available, rate) = market_config(0);
        assert!(ltv == 5_500 && threshold == 6_500 && bonus == 800, 1);
        assert!(supplied == 0 && borrowed == 0 && available == 0, 2);
        assert!(rate == BASE_RATE_BPS, 3);

        let (usdc_ltv, usdc_threshold, usdc_bonus, _, _, _, _) = market_config(1);
        assert!(usdc_ltv == 8_000 && usdc_threshold == 8_500 && usdc_bonus == 500, 4);
        let (weth_ltv, weth_threshold, weth_bonus, _, _, _, _) = market_config(2);
        assert!(weth_ltv == 7_500 && weth_threshold == 8_000 && weth_bonus == 600, 5);
    }

    #[test(aptos_framework = @0x1)]
    fun test_supply_borrow_and_kinked_interest_accrual(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        defi_assets::mint_for_testing(1, @0xa1, 3_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 100_000_000);

        supply(&supplier, 1, 3_000_000_000);
        deposit_collateral(&borrower, 2, 100_000_000);
        borrow(&borrower, 1, 1_700_000_000);
        let (_, debt_before, _) = position_balances(@0xa2, 1);
        assert!(debt_before == 1_700_000_000, 1);

        timestamp::fast_forward_seconds(YEAR_SECS);
        let (_, _, _, _, _, _, rate_before) = market_config(1);
        assert!(rate_before == 383, 5);
        accrue_interest(1);
        let (_, debt_after, _) = position_balances(@0xa2, 1);
        let (_, _, _, assets_after, _, _, rate) = market_config(1);
        assert!(debt_after > debt_before, 2);
        assert!(assets_after > 3_000_000_000, 3);
        assert!(rate > rate_before && rate < 500, 4);
        assert!(protocol_reserve_balance(1) > 0, 6);
    }

    #[test(aptos_framework = @0x1)]
    fun test_liquidation_uses_fifty_percent_close_factor(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        let liquidator = account::create_account_for_test(@0xa3);
        defi_assets::mint_for_testing(1, @0xa1, 3_000_000_000);
        defi_assets::mint_for_testing(1, @0xa3, 1_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 100_000_000);

        supply(&supplier, 1, 3_000_000_000);
        deposit_collateral(&borrower, 2, 100_000_000);
        borrow(&borrower, 1, 1_700_000_000);
        defi_oracle::update_price(aptos_framework, 2, 200_000_000_000);

        liquidate(&liquidator, @0xa2, 1, 2, 1_700_000_000);
        let (_, debt_after, _) = position_balances(@0xa2, 1);
        assert!(debt_after == 850_000_000, 1);
    }

    #[test(aptos_framework = @0x1)]
    fun test_liquidation_close_factor_and_full_close(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        let liquidator = account::create_account_for_test(@0xa3);
        defi_assets::mint_for_testing(1, @0xa1, 5_000_000_000);
        defi_assets::mint_for_testing(1, @0xa3, 5_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 300_000_000);

        supply(&supplier, 1, 5_000_000_000);
        deposit_collateral(&borrower, 2, 300_000_000);
        borrow(&borrower, 1, 1_700_000_000);

        // 3 WETH at $601 = $1803 of collateral: below the 90% health-factor threshold
        // (full close allowed) but still enough to cover $1700 debt plus the 6% bonus.
        defi_oracle::update_price(aptos_framework, 2, 60_100_000_000);
        liquidate(&liquidator, @0xa2, 1, 2, 1_700_000_000);
        let (collateral_after, debt_after, _) = position_balances(@0xa2, 1);
        let (weth_collateral_after, _, _) = position_balances(@0xa2, 2);
        assert!(debt_after == 0, 1);
        assert!(weth_collateral_after > 0 && weth_collateral_after < 300_000_000, 2);
        assert!(primary_fungible_store::balance(@0xa3, defi_assets::metadata(2)) > 0, 3);
        assert!(collateral_after == 0, 4);
    }

    #[test(aptos_framework = @0x1)]
    #[expected_failure(abort_code = 5, location = aptos_framework::enshrined_lending)]
    fun test_borrow_without_collateral_aborts(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        defi_assets::mint_for_testing(1, @0xa1, 1_000_000_000);

        supply(&supplier, 1, 1_000_000_000);
        borrow(&borrower, 1, 100_000_000);
    }

    #[test(aptos_framework = @0x1)]
    #[expected_failure(abort_code = 5, location = aptos_framework::enshrined_lending)]
    fun test_withdraw_collateral_backing_debt_aborts(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        defi_assets::mint_for_testing(1, @0xa1, 3_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 100_000_000);

        supply(&supplier, 1, 3_000_000_000);
        deposit_collateral(&borrower, 2, 100_000_000);
        borrow(&borrower, 1, 1_700_000_000);
        withdraw_collateral(&borrower, 2, 100_000_000);
    }

    #[test(aptos_framework = @0x1)]
    fun test_permissionless_repay_then_withdraw_collateral(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let supplier = account::create_account_for_test(@0xa1);
        let borrower = account::create_account_for_test(@0xa2);
        let rescuer = account::create_account_for_test(@0xa3);
        defi_assets::mint_for_testing(1, @0xa1, 3_000_000_000);
        defi_assets::mint_for_testing(1, @0xa3, 2_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 100_000_000);

        supply(&supplier, 1, 3_000_000_000);
        deposit_collateral(&borrower, 2, 100_000_000);
        borrow(&borrower, 1, 1_700_000_000);

        // A third party repays the borrower's full debt.
        repay(&rescuer, @0xa2, 1, 2_000_000_000);
        let (_, debt_after, _) = position_balances(@0xa2, 1);
        assert!(debt_after == 0, 1);
        assert!(
            primary_fungible_store::balance(@0xa3, defi_assets::metadata(1)) == 300_000_000,
            2,
        );

        // With the debt cleared, all collateral can be withdrawn.
        withdraw_collateral(&borrower, 2, 100_000_000);
        let (collateral_after, _, _) = position_balances(@0xa2, 2);
        assert!(collateral_after == 0, 3);
        assert!(
            primary_fungible_store::balance(@0xa2, defi_assets::metadata(2)) == 100_000_000,
            4,
        );
    }
}
