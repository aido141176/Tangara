#[test_only]
module aptos_framework::enshrined_clob_tests {
    use aptos_framework::account;
    use aptos_framework::aptos_coin::{Self, AptosCoin};
    use aptos_framework::coin;
    use aptos_framework::defi_assets;
    use aptos_framework::enshrined_clob::{
        add_liquidity,
        cancel_order,
        fees_bps,
        market_config,
        order,
        place_limit_order,
        place_market_order,
        protocol_fee_treasury_address,
    };
    use aptos_framework::fungible_asset;
    use aptos_framework::genesis;
    use aptos_framework::primary_fungible_store;
    use std::option;

    const PRICE_SCALE: u64 = 100_000_000;

    #[test(aptos_framework = @0x1)]
    fun test_genesis_pairs_and_fee_routing(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let (base, quote, tick, lot, reference, open_orders) = market_config(0);
        assert!(base == 0 && quote == 1, 1);
        assert!(tick == 10_000 && lot == 100_000, 2);
        assert!(reference == PRICE_SCALE && open_orders == 0, 3);
        let (_, quote_2, tick_2, lot_2, reference_2, orders_2) = market_config(1);
        assert!(quote_2 == 1 && tick_2 == 1_000_000 && lot_2 == 10_000, 7);
        assert!(reference_2 == 300_000_000_000 && orders_2 == 0, 8);
        let usdc_supply = fungible_asset::supply(defi_assets::metadata(1));
        let weth_supply = fungible_asset::supply(defi_assets::metadata(2));
        assert!(option::is_some(&usdc_supply) && *option::borrow(&usdc_supply) == 0, 9);
        assert!(option::is_some(&weth_supply) && *option::borrow(&weth_supply) == 0, 10);
        assert!(fungible_asset::decimals(defi_assets::metadata(1)) == 6, 11);
        assert!(fungible_asset::decimals(defi_assets::metadata(2)) == 8, 12);
        let (maker_fee, taker_fee) = fees_bps();
        assert!(maker_fee == 0 && taker_fee == 5, 13);

        let alice = account::create_account_for_test(@0xa1);
        let bob = account::create_account_for_test(@0xa2);
        coin::register<AptosCoin>(&alice);
        aptos_coin::mint(aptos_framework, @0xa1, 100_000_000);
        defi_assets::mint_for_testing(1, @0xa2, 2_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 100_000_000);
        place_market_order(&bob, 0, true, PRICE_SCALE, 100_000_000);

        assert!(
            primary_fungible_store::balance(@0xa2, defi_assets::metadata(0)) == 100_000_000,
            4,
        );
        assert!(
            primary_fungible_store::balance(@0xa1, defi_assets::metadata(1)) == 1_000_000,
            5,
        );
        assert!(
            primary_fungible_store::balance(
                protocol_fee_treasury_address(),
                defi_assets::metadata(1),
            ) == 500,
            6,
        );
    }

    #[test(aptos_framework = @0x1)]
    fun test_partial_fill_keeps_maker_remainder(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let alice = account::create_account_for_test(@0xa1);
        let bob = account::create_account_for_test(@0xa2);
        coin::register<AptosCoin>(&alice);
        aptos_coin::mint(aptos_framework, @0xa1, 200_000_000);
        defi_assets::mint_for_testing(1, @0xa2, 2_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 200_000_000);
        place_market_order(&bob, 0, true, PRICE_SCALE, 100_000_000);
        let (owner, is_bid, price, remaining) = order(0, 1);
        assert!(owner == @0xa1 && !is_bid, 1);
        assert!(price == PRICE_SCALE && remaining == 100_000_000, 2);
    }

    #[test(aptos_framework = @0x1)]
    fun test_cancel_order_refunds_escrow(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let alice = account::create_account_for_test(@0xa1);
        coin::register<AptosCoin>(&alice);
        aptos_coin::mint(aptos_framework, @0xa1, 200_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 200_000_000);
        assert!(primary_fungible_store::balance(@0xa1, defi_assets::metadata(0)) == 0, 1);
        cancel_order(&alice, 0, 1);
        assert!(
            primary_fungible_store::balance(@0xa1, defi_assets::metadata(0)) == 200_000_000,
            2,
        );
    }

    #[test(aptos_framework = @0x1)]
    fun test_limit_bid_escrow_and_refund(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let bob = account::create_account_for_test(@0xa2);
        defi_assets::mint_for_testing(1, @0xa2, 600_000);

        place_limit_order(&bob, 0, true, PRICE_SCALE, 50_000_000);
        assert!(primary_fungible_store::balance(@0xa2, defi_assets::metadata(1)) == 100_000, 1);
        let (owner, is_bid, price, remaining) = order(0, 1);
        assert!(owner == @0xa2 && is_bid, 2);
        assert!(price == PRICE_SCALE && remaining == 50_000_000, 3);

        cancel_order(&bob, 0, 1);
        assert!(primary_fungible_store::balance(@0xa2, defi_assets::metadata(1)) == 600_000, 4);
    }

    #[test(aptos_framework = @0x1)]
    fun test_price_time_priority_fills_older_order_first(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let alice = account::create_account_for_test(@0xa1);
        let carol = account::create_account_for_test(@0xa4);
        let bob = account::create_account_for_test(@0xa2);
        coin::register<AptosCoin>(&alice);
        coin::register<AptosCoin>(&carol);
        aptos_coin::mint(aptos_framework, @0xa1, 100_000_000);
        aptos_coin::mint(aptos_framework, @0xa4, 100_000_000);
        defi_assets::mint_for_testing(1, @0xa2, 2_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 100_000_000);
        add_liquidity(&carol, 0, false, PRICE_SCALE, 100_000_000);
        place_market_order(&bob, 0, true, PRICE_SCALE, 150_000_000);

        // Alice's earlier order is fully filled; Carol's remainder rests on the book.
        let (owner, is_bid, _, remaining) = order(0, 2);
        assert!(owner == @0xa4 && !is_bid && remaining == 50_000_000, 1);
        assert!(
            primary_fungible_store::balance(@0xa1, defi_assets::metadata(1)) == 1_000_000,
            2,
        );
        assert!(
            primary_fungible_store::balance(@0xa4, defi_assets::metadata(1)) == 500_000,
            3,
        );
        assert!(
            primary_fungible_store::balance(@0xa2, defi_assets::metadata(0)) == 150_000_000,
            4,
        );
    }

    #[test(aptos_framework = @0x1)]
    #[expected_failure(abort_code = 6, location = aptos_framework::enshrined_clob)]
    fun test_post_only_rejects_crossing_order(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);

        let alice = account::create_account_for_test(@0xa1);
        let bob = account::create_account_for_test(@0xa2);
        coin::register<AptosCoin>(&alice);
        aptos_coin::mint(aptos_framework, @0xa1, 100_000_000);
        defi_assets::mint_for_testing(1, @0xa2, 2_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 100_000_000);
        add_liquidity(&bob, 0, true, PRICE_SCALE, 100_000_000);
    }
}
