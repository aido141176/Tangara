module aptos_framework::enshrined_clob {
    use aptos_framework::defi_assets;
    use aptos_framework::defi_oracle;
    use aptos_framework::object::{Self, ExtendRef};
    use aptos_framework::primary_fungible_store;
    use aptos_framework::system_addresses;
    use aptos_framework::transaction_fee;
    use aptos_std::math64;
    use std::signer;
    use std::vector;

    #[test_only]
    use aptos_framework::account;
    #[test_only]
    use aptos_framework::aptos_coin::{Self, AptosCoin};
    #[test_only]
    use aptos_framework::coin;
    #[test_only]
    use aptos_framework::genesis;
    #[test_only]
    use aptos_framework::fungible_asset;
    #[test_only]
    use std::option;

    friend aptos_framework::genesis;

    const EALREADY_INITIALIZED: u64 = 1;
    const EINVALID_MARKET: u64 = 2;
    const EINVALID_ORDER: u64 = 3;
    const EINVALID_PRICE_TICK: u64 = 4;
    const EINVALID_LOT_SIZE: u64 = 5;
    const EPOST_ONLY_ORDER_WOULD_TAKE: u64 = 6;
    const EORDER_NOT_FOUND: u64 = 7;
    const ENOT_ORDER_OWNER: u64 = 8;
    const EBOOK_FULL: u64 = 9;
    const PRICE_SCALE: u64 = 100_000_000;
    const BPS: u64 = 10_000;
    const MAKER_FEE_BPS: u64 = 0;
    const TAKER_FEE_BPS: u64 = 5;
    const MAX_OPEN_ORDERS: u64 = 1024;
    const NO_ORDER_INDEX: u64 = 0xffffffffffffffff;

    struct Order has copy, drop, store {
        id: u64,
        sequence: u64,
        owner: address,
        is_bid: bool,
        price: u64,
        remaining: u64,
    }

    struct Market has store {
        base_asset_id: u8,
        quote_asset_id: u8,
        tick_size: u64,
        lot_size: u64,
        orders: vector<Order>,
    }

    struct ClobState has key {
        markets: vector<Market>,
        vault_extend_ref: ExtendRef,
        fee_treasury_extend_ref: ExtendRef,
        next_order_id: u64,
    }

    public(friend) fun initialize(aptos_framework: &signer) {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert!(!exists<ClobState>(@aptos_framework), EALREADY_INITIALIZED);

        let vault_constructor = object::create_named_object(aptos_framework, b"EnshrinedClobVault");
        let vault_extend_ref = object::generate_extend_ref(&vault_constructor);
        let vault_address = object::address_from_extend_ref(&vault_extend_ref);

        let fee_treasury_constructor =
            object::create_named_object(aptos_framework, b"ProtocolFeeTreasury");
        let fee_treasury_extend_ref = object::generate_extend_ref(&fee_treasury_constructor);
        let fee_treasury_address = object::address_from_extend_ref(&fee_treasury_extend_ref);

        let tgr = defi_assets::metadata(0);
        let usdc = defi_assets::metadata(1);
        let weth = defi_assets::metadata(2);
        primary_fungible_store::ensure_primary_store_exists(vault_address, tgr);
        primary_fungible_store::ensure_primary_store_exists(vault_address, usdc);
        primary_fungible_store::ensure_primary_store_exists(vault_address, weth);
        primary_fungible_store::ensure_primary_store_exists(fee_treasury_address, tgr);
        primary_fungible_store::ensure_primary_store_exists(fee_treasury_address, usdc);
        primary_fungible_store::ensure_primary_store_exists(fee_treasury_address, weth);

        move_to(
            aptos_framework,
            ClobState {
                markets: vector[
                    Market {
                        base_asset_id: 0,
                        quote_asset_id: 1,
                        tick_size: 10_000,
                        lot_size: 100_000,
                        orders: vector::empty(),
                    },
                    Market {
                        base_asset_id: 2,
                        quote_asset_id: 1,
                        tick_size: 1_000_000,
                        lot_size: 10_000,
                        orders: vector::empty(),
                    },
                ],
                vault_extend_ref,
                fee_treasury_extend_ref,
                next_order_id: 1,
            },
        );
    }

    #[view]
    public fun market_config(market_id: u8): (u8, u8, u64, u64, u64, u64)
    acquires ClobState {
        let state = borrow_global<ClobState>(@aptos_framework);
        assert!((market_id as u64) < vector::length(&state.markets), EINVALID_MARKET);
        let market = vector::borrow(&state.markets, market_id as u64);
        (
            market.base_asset_id,
            market.quote_asset_id,
            market.tick_size,
            market.lot_size,
            reference_price(market.base_asset_id, market.quote_asset_id),
            vector::length(&market.orders),
        )
    }

    #[view]
    public fun fees_bps(): (u64, u64) {
        (MAKER_FEE_BPS, TAKER_FEE_BPS)
    }

    #[view]
    public fun protocol_fee_treasury_address(): address acquires ClobState {
        let state = borrow_global<ClobState>(@aptos_framework);
        object::address_from_extend_ref(&state.fee_treasury_extend_ref)
    }

    #[view]
    public fun order(market_id: u8, order_id: u64): (address, bool, u64, u64)
    acquires ClobState {
        let state = borrow_global<ClobState>(@aptos_framework);
        assert!((market_id as u64) < vector::length(&state.markets), EINVALID_MARKET);
        let market = vector::borrow(&state.markets, market_id as u64);
        let index = find_order_index(&market.orders, order_id);
        assert!(index != NO_ORDER_INDEX, EORDER_NOT_FOUND);
        let order = vector::borrow(&market.orders, index);
        (order.owner, order.is_bid, order.price, order.remaining)
    }

    public entry fun add_liquidity(
        provider: &signer,
        market_id: u8,
        is_bid: bool,
        price: u64,
        size: u64,
    ) acquires ClobState {
        place_order(provider, market_id, is_bid, price, size, true, true);
    }

    public entry fun place_limit_order(
        trader: &signer,
        market_id: u8,
        is_bid: bool,
        price: u64,
        size: u64,
    ) acquires ClobState {
        place_order(trader, market_id, is_bid, price, size, true, false);
    }

    /// `price_bound` is the maximum price for a buy and the minimum price for a sell.
    public entry fun place_market_order(
        trader: &signer,
        market_id: u8,
        is_bid: bool,
        price_bound: u64,
        size: u64,
    ) acquires ClobState {
        place_order(trader, market_id, is_bid, price_bound, size, false, false);
    }

    public entry fun cancel_order(
        owner: &signer,
        market_id: u8,
        order_id: u64,
    ) acquires ClobState {
        let state = borrow_global_mut<ClobState>(@aptos_framework);
        assert!((market_id as u64) < vector::length(&state.markets), EINVALID_MARKET);
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let market = vector::borrow_mut(&mut state.markets, market_id as u64);
        let index = find_order_index(&market.orders, order_id);
        assert!(index != NO_ORDER_INDEX, EORDER_NOT_FOUND);
        let canceled = vector::remove(&mut market.orders, index);
        assert!(canceled.owner == signer::address_of(owner), ENOT_ORDER_OWNER);

        let refund_asset_id = if (canceled.is_bid) {
            market.quote_asset_id
        } else {
            market.base_asset_id
        };
        let refund_amount = if (canceled.is_bid) {
            quote_amount(
                market.base_asset_id,
                market.quote_asset_id,
                canceled.price,
                canceled.remaining,
            )
        } else {
            canceled.remaining
        };
        let fa = primary_fungible_store::withdraw(
            &vault_signer,
            defi_assets::metadata(refund_asset_id),
            refund_amount,
        );
        primary_fungible_store::deposit(signer::address_of(owner), fa);
    }

    public entry fun withdraw_protocol_fees(
        aptos_framework: &signer,
        asset_id: u8,
        amount: u64,
        recipient: address,
    ) acquires ClobState {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert!(asset_id < 3 && amount > 0, EINVALID_ORDER);
        let state = borrow_global<ClobState>(@aptos_framework);
        let treasury_signer = object::generate_signer_for_extending(&state.fee_treasury_extend_ref);
        let fee_fa = primary_fungible_store::withdraw(
            &treasury_signer,
            defi_assets::metadata(asset_id),
            amount,
        );
        primary_fungible_store::deposit(recipient, fee_fa);
    }

    fun place_order(
        trader: &signer,
        market_id: u8,
        is_bid: bool,
        price: u64,
        size: u64,
        post_remainder: bool,
        post_only: bool,
    ) acquires ClobState {
        let state = borrow_global_mut<ClobState>(@aptos_framework);
        assert!((market_id as u64) < vector::length(&state.markets), EINVALID_MARKET);
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fee_treasury_signer =
            object::generate_signer_for_extending(&state.fee_treasury_extend_ref);
        let market = vector::borrow_mut(&mut state.markets, market_id as u64);
        assert!(price > 0 && size > 0, EINVALID_ORDER);
        assert!(price % market.tick_size == 0, EINVALID_PRICE_TICK);
        assert!(size % market.lot_size == 0, EINVALID_LOT_SIZE);

        let crossing_index = find_best_match(market, is_bid, price);
        if (post_only) {
            assert!(crossing_index == NO_ORDER_INDEX, EPOST_ONLY_ORDER_WOULD_TAKE);
        };

        let trader_address = signer::address_of(trader);
        let funded_amount = if (is_bid) {
            quote_amount(market.base_asset_id, market.quote_asset_id, price, size)
        } else {
            size
        };
        let input_asset_id = if (is_bid) {
            market.quote_asset_id
        } else {
            market.base_asset_id
        };
        let input_fa =
            primary_fungible_store::withdraw(trader, defi_assets::metadata(input_asset_id), funded_amount);
        primary_fungible_store::deposit_with_signer(&vault_signer, input_fa);

        let remaining = size;
        let quote_spent = 0;
        let quote_filled = 0;
        while (remaining > 0) {
            let maker_index = find_best_match(market, is_bid, price);
            if (maker_index == NO_ORDER_INDEX) {
                break
            };
            let maker = *vector::borrow(&market.orders, maker_index);
            let fill_size = if (remaining < maker.remaining) { remaining } else { maker.remaining };
            let quote = quote_amount(
                market.base_asset_id,
                market.quote_asset_id,
                maker.price,
                fill_size,
            );
            assert!(quote > 0, EINVALID_ORDER);

            if (is_bid) {
                let quote_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(market.quote_asset_id),
                    quote,
                );
                primary_fungible_store::deposit(maker.owner, quote_fa);
                let base_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(market.base_asset_id),
                    fill_size,
                );
                primary_fungible_store::deposit(trader_address, base_fa);
            } else {
                let base_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(market.base_asset_id),
                    fill_size,
                );
                primary_fungible_store::deposit(maker.owner, base_fa);
                let quote_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(market.quote_asset_id),
                    quote,
                );
                primary_fungible_store::deposit(trader_address, quote_fa);
            };

            remaining = remaining - fill_size;
            quote_filled = quote_filled + quote;
            if (is_bid) {
                quote_spent = quote_spent + quote;
            };
            let maker_order = vector::borrow_mut(&mut market.orders, maker_index);
            maker_order.remaining = maker_order.remaining - fill_size;
            if (maker_order.remaining == 0) {
                vector::remove(&mut market.orders, maker_index);
            };
        };

        route_taker_fee(
            trader,
            market.quote_asset_id,
            quote_filled,
            &fee_treasury_signer,
        );

        if (post_remainder && remaining > 0) {
            assert!(vector::length(&market.orders) < MAX_OPEN_ORDERS, EBOOK_FULL);
            let reserved_quote = if (is_bid) {
                quote_amount(market.base_asset_id, market.quote_asset_id, price, remaining)
            } else {
                0
            };
            let refund = if (is_bid) {
                funded_amount - quote_spent - reserved_quote
            } else {
                0
            };
            if (refund > 0) {
                let refund_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(market.quote_asset_id),
                    refund,
                );
                primary_fungible_store::deposit(trader_address, refund_fa);
            };
            let order_id = state.next_order_id;
            state.next_order_id = state.next_order_id + 1;
            vector::push_back(
                &mut market.orders,
                Order {
                    id: order_id,
                    sequence: order_id,
                    owner: trader_address,
                    is_bid,
                    price,
                    remaining,
                },
            );
        } else {
            let refund = if (is_bid) {
                funded_amount - quote_spent
            } else {
                remaining
            };
            if (refund > 0) {
                let refund_asset_id = if (is_bid) {
                    market.quote_asset_id
                } else {
                    market.base_asset_id
                };
                let refund_fa = primary_fungible_store::withdraw(
                    &vault_signer,
                    defi_assets::metadata(refund_asset_id),
                    refund,
                );
                primary_fungible_store::deposit(trader_address, refund_fa);
            };
        };
    }

    fun find_best_match(market: &Market, is_bid: bool, price_bound: u64): u64 {
        let best_index = NO_ORDER_INDEX;
        let i = 0;
        while (i < vector::length(&market.orders)) {
            let candidate = vector::borrow(&market.orders, i);
            let crosses = if (is_bid) {
                !candidate.is_bid && candidate.price <= price_bound
            } else {
                candidate.is_bid && candidate.price >= price_bound
            };
            if (crosses) {
                if (best_index == NO_ORDER_INDEX) {
                    best_index = i;
                } else {
                    let best = vector::borrow(&market.orders, best_index);
                    let better_price = if (is_bid) {
                        candidate.price < best.price
                    } else {
                        candidate.price > best.price
                    };
                    if (better_price || (candidate.price == best.price && candidate.sequence < best.sequence)) {
                        best_index = i;
                    };
                };
            };
            i = i + 1;
        };
        best_index
    }

    fun find_order_index(orders: &vector<Order>, order_id: u64): u64 {
        let i = 0;
        while (i < vector::length(orders)) {
            if (vector::borrow(orders, i).id == order_id) {
                return i;
            };
            i = i + 1;
        };
        NO_ORDER_INDEX
    }

    fun route_taker_fee(
        trader: &signer,
        quote_asset_id: u8,
        quote_amount: u64,
        treasury_signer: &signer,
    ) {
        let fee = math64::mul_div(quote_amount, TAKER_FEE_BPS, BPS);
        if (fee > 0) {
            if (quote_asset_id == 0) {
                transaction_fee::burn_fee(signer::address_of(trader), fee);
            } else {
                let fee_fa = primary_fungible_store::withdraw(
                    trader,
                    defi_assets::metadata(quote_asset_id),
                    fee,
                );
                primary_fungible_store::deposit_with_signer(treasury_signer, fee_fa);
            };
        };
    }

    fun reference_price(base_asset_id: u8, quote_asset_id: u8): u64 {
        math64::mul_div(
            defi_oracle::price(base_asset_id),
            PRICE_SCALE,
            defi_oracle::price(quote_asset_id),
        )
    }

    fun quote_amount(
        base_asset_id: u8,
        quote_asset_id: u8,
        price: u64,
        base_amount: u64,
    ): u64 {
        let usd_value = math64::mul_div(base_amount, price, pow10(asset_decimals(base_asset_id)));
        math64::mul_div(usd_value, pow10(asset_decimals(quote_asset_id)), PRICE_SCALE)
    }

    fun asset_decimals(asset_id: u8): u64 {
        if (asset_id == 1) {
            6
        } else {
            8
        }
    }

    fun pow10(decimals: u64): u64 {
        let result = 1;
        let i = 0;
        while (i < decimals) {
            result = result * 10;
            i = i + 1;
        };
        result
    }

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

        let alice = account::create_account(@0xa1);
        let bob = account::create_account(@0xa2);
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

        let alice = account::create_account(@0xa1);
        let bob = account::create_account(@0xa2);
        coin::register<AptosCoin>(&alice);
        aptos_coin::mint(aptos_framework, @0xa1, 200_000_000);
        defi_assets::mint_for_testing(1, @0xa2, 2_000_000);

        add_liquidity(&alice, 0, false, PRICE_SCALE, 200_000_000);
        place_market_order(&bob, 0, true, PRICE_SCALE, 100_000_000);
        let (owner, is_bid, price, remaining) = order(0, 1);
        assert!(owner == @0xa1 && !is_bid, 1);
        assert!(price == PRICE_SCALE && remaining == 100_000_000, 2);
    }
}
