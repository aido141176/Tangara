module aptos_framework::enshrined_lending {
    use aptos_framework::defi_assets;
    use aptos_framework::defi_oracle;
    use aptos_framework::object::{Self, ExtendRef};
    use aptos_framework::primary_fungible_store;
    use aptos_framework::system_addresses;
    use aptos_framework::timestamp;
    use aptos_std::math64;
    use aptos_std::table::{Self, Table};
    use std::signer;
    use std::vector;

    #[test_only]
    use aptos_framework::account;
    #[test_only]
    use aptos_framework::genesis;

    friend aptos_framework::genesis;

    const EALREADY_INITIALIZED: u64 = 1;
    const EINVALID_ASSET_ID: u64 = 2;
    const EINVALID_AMOUNT: u64 = 3;
    const ENO_POSITION: u64 = 4;
    const EINSUFFICIENT_COLLATERAL: u64 = 5;
    const EINSUFFICIENT_LIQUIDITY: u64 = 6;
    const EINSUFFICIENT_SHARES: u64 = 7;
    const ENOT_LIQUIDATABLE: u64 = 8;
    const EINVALID_LIQUIDATION: u64 = 9;
    const EROUNDING_TO_ZERO: u64 = 10;

    const BPS: u64 = 10_000;
    const INDEX_SCALE: u64 = 1_000_000_000_000_000_000;
    const YEAR_SECS: u64 = 31_536_000;
    const OPTIMAL_UTILIZATION_BPS: u64 = 8_000;
    const BASE_RATE_BPS: u64 = 100;
    const SLOPE_1_BPS: u64 = 400;
    const SLOPE_2_BPS: u64 = 6_000;
    const RESERVE_FACTOR_BPS: u64 = 1_000;
    const CLOSE_FACTOR_BPS: u64 = 5_000;
    const FULL_CLOSE_HEALTH_FACTOR_BPS: u64 = 9_000;

    struct Market has store {
        asset_id: u8,
        max_ltv_bps: u64,
        liquidation_threshold_bps: u64,
        liquidation_bonus_bps: u64,
        total_assets: u64,
        protocol_reserves: u64,
        total_supply_shares: u64,
        total_borrow_shares: u64,
        borrow_index: u64,
        last_accrual_secs: u64,
    }

    struct Position has store {
        owner: address,
        collateral: vector<u64>,
        supply_shares: vector<u64>,
        borrow_shares: vector<u64>,
    }

    struct LendingState has key {
        markets: vector<Market>,
        positions: Table<address, Position>,
        vault_extend_ref: ExtendRef,
    }

    public(friend) fun initialize(aptos_framework: &signer) {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert!(!exists<LendingState>(@aptos_framework), EALREADY_INITIALIZED);

        let now = timestamp::now_seconds();
        let vault_constructor = object::create_named_object(aptos_framework, b"EnshrinedLendingVault");
        let vault_extend_ref = object::generate_extend_ref(&vault_constructor);
        let vault_address = object::address_from_extend_ref(&vault_extend_ref);
        primary_fungible_store::ensure_primary_store_exists(vault_address, defi_assets::metadata(0));
        primary_fungible_store::ensure_primary_store_exists(vault_address, defi_assets::metadata(1));
        primary_fungible_store::ensure_primary_store_exists(vault_address, defi_assets::metadata(2));

        move_to(
            aptos_framework,
            LendingState {
                markets: vector[
                    Market {
                        asset_id: 0,
                        max_ltv_bps: 5_500,
                        liquidation_threshold_bps: 6_500,
                        liquidation_bonus_bps: 800,
                        total_assets: 0,
                        protocol_reserves: 0,
                        total_supply_shares: 0,
                        total_borrow_shares: 0,
                        borrow_index: INDEX_SCALE,
                        last_accrual_secs: now,
                    },
                    Market {
                        asset_id: 1,
                        max_ltv_bps: 8_000,
                        liquidation_threshold_bps: 8_500,
                        liquidation_bonus_bps: 500,
                        total_assets: 0,
                        protocol_reserves: 0,
                        total_supply_shares: 0,
                        total_borrow_shares: 0,
                        borrow_index: INDEX_SCALE,
                        last_accrual_secs: now,
                    },
                    Market {
                        asset_id: 2,
                        max_ltv_bps: 7_500,
                        liquidation_threshold_bps: 8_000,
                        liquidation_bonus_bps: 600,
                        total_assets: 0,
                        protocol_reserves: 0,
                        total_supply_shares: 0,
                        total_borrow_shares: 0,
                        borrow_index: INDEX_SCALE,
                        last_accrual_secs: now,
                    },
                ],
                positions: table::new(),
                vault_extend_ref,
            },
        );
    }

    /// Supplies are the only funds available for borrowing. Collateral deposits are held separately
    /// in the same vault and are never counted as borrowable liquidity.
    public entry fun supply(
        supplier: &signer,
        asset_id: u8,
        amount: u64,
    ) acquires LendingState {
        assert!(amount > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        let owner = signer::address_of(supplier);
        ensure_position(&mut state.positions, owner);
        let market = vector::borrow_mut(&mut state.markets, asset_id as u64);
        let shares = if (market.total_supply_shares == 0) {
            amount
        } else {
            math64::mul_div(amount, market.total_supply_shares, market.total_assets)
        };
        assert!(shares > 0, EROUNDING_TO_ZERO);

        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(supplier, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit_with_signer(&vault_signer, fa);

        market.total_assets = market.total_assets + amount;
        market.total_supply_shares = market.total_supply_shares + shares;
        let position = state.positions.borrow_mut(owner);
        *vector::borrow_mut(&mut position.supply_shares, asset_id as u64) =
            *vector::borrow(&position.supply_shares, asset_id as u64) + shares;
    }

    public entry fun withdraw_supply(
        supplier: &signer,
        asset_id: u8,
        shares: u64,
    ) acquires LendingState {
        assert!(shares > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        let owner = signer::address_of(supplier);
        assert!(state.positions.contains(owner), ENO_POSITION);
        let market = vector::borrow_mut(&mut state.markets, asset_id as u64);
        let position = state.positions.borrow_mut(owner);
        let owned_shares = *vector::borrow(&position.supply_shares, asset_id as u64);
        assert!(shares <= owned_shares, EINSUFFICIENT_SHARES);
        let amount = math64::mul_div(shares, market.total_assets, market.total_supply_shares);
        let available = available_liquidity(market);
        assert!(amount > 0 && amount <= available, EINSUFFICIENT_LIQUIDITY);

        *vector::borrow_mut(&mut position.supply_shares, asset_id as u64) = owned_shares - shares;
        market.total_supply_shares = market.total_supply_shares - shares;
        market.total_assets = market.total_assets - amount;

        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(&vault_signer, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit(signer::address_of(supplier), fa);
    }

    public entry fun deposit_collateral(
        owner: &signer,
        asset_id: u8,
        amount: u64,
    ) acquires LendingState {
        assert!(amount > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        let owner_address = signer::address_of(owner);
        ensure_position(&mut state.positions, owner_address);
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(owner, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit_with_signer(&vault_signer, fa);

        let position = state.positions.borrow_mut(owner_address);
        *vector::borrow_mut(&mut position.collateral, asset_id as u64) =
            *vector::borrow(&position.collateral, asset_id as u64) + amount;
    }

    public entry fun withdraw_collateral(
        owner: &signer,
        asset_id: u8,
        amount: u64,
    ) acquires LendingState {
        assert!(amount > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        assert_fresh_prices();
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        let owner_address = signer::address_of(owner);
        assert!(state.positions.contains(owner_address), ENO_POSITION);
        let position = state.positions.borrow(owner_address);
        let collateral_balance = *vector::borrow(&position.collateral, asset_id as u64);
        assert!(amount <= collateral_balance, EINSUFFICIENT_COLLATERAL);
        let debt_value = position_debt_value(&state.markets, position);
        let capacity = position_capacity(&state.markets, position, false);
        let removed_capacity = math64::mul_div(
            value_usd(amount, asset_id),
            vector::borrow(&state.markets, asset_id as u64).max_ltv_bps,
            BPS,
        );
        assert!(debt_value <= capacity - removed_capacity, EINSUFFICIENT_COLLATERAL);
        let position = state.positions.borrow_mut(owner_address);
        *vector::borrow_mut(&mut position.collateral, asset_id as u64) =
            collateral_balance - amount;

        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(&vault_signer, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit(owner_address, fa);
    }

    public entry fun borrow(
        borrower: &signer,
        asset_id: u8,
        amount: u64,
    ) acquires LendingState {
        assert!(amount > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        assert_fresh_prices();
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        let owner = signer::address_of(borrower);
        ensure_position(&mut state.positions, owner);
        let position = state.positions.borrow(owner);
        let existing_debt_value = position_debt_value(&state.markets, position);
        let max_debt_value = position_capacity(&state.markets, position, false);
        let market = vector::borrow_mut(&mut state.markets, asset_id as u64);
        assert!(amount <= available_liquidity(market), EINSUFFICIENT_LIQUIDITY);

        let old_shares = *vector::borrow(&position.borrow_shares, asset_id as u64);
        let added_shares = mul_div_ceil(amount, INDEX_SCALE, market.borrow_index);
        let updated_shares = old_shares + added_shares;
        let debt_after = math64::mul_div(updated_shares, market.borrow_index, INDEX_SCALE);
        let debt_before = math64::mul_div(old_shares, market.borrow_index, INDEX_SCALE);
        assert!(
            existing_debt_value + value_usd(debt_after - debt_before, asset_id)
                <= max_debt_value,
            EINSUFFICIENT_COLLATERAL,
        );

        let position = state.positions.borrow_mut(owner);
        *vector::borrow_mut(&mut position.borrow_shares, asset_id as u64) = updated_shares;
        market.total_borrow_shares = market.total_borrow_shares + added_shares;

        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(&vault_signer, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit(owner, fa);
    }

    /// Repay is permissionless so an account can be rescued by a third party.
    public entry fun repay(
        payer: &signer,
        borrower: address,
        asset_id: u8,
        max_amount: u64,
    ) acquires LendingState {
        assert!(max_amount > 0, EINVALID_AMOUNT);
        assert_asset_id(asset_id);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        assert!(state.positions.contains(borrower), ENO_POSITION);
        let market = vector::borrow(&state.markets, asset_id as u64);
        let position = state.positions.borrow(borrower);
        let shares = *vector::borrow(&position.borrow_shares, asset_id as u64);
        let borrow_index = market.borrow_index;
        let debt = math64::mul_div(shares, borrow_index, INDEX_SCALE);
        assert!(shares > 0 && debt > 0, ENO_POSITION);
        let requested = if (max_amount < debt) { max_amount } else { debt };
        let shares_to_remove = if (requested == debt) {
            shares
        } else {
            math64::mul_div(requested, INDEX_SCALE, borrow_index)
        };
        assert!(shares_to_remove > 0, EROUNDING_TO_ZERO);
        let debt_after = math64::mul_div(shares - shares_to_remove, borrow_index, INDEX_SCALE);
        let actual_repayment = debt - debt_after;

        let fa = primary_fungible_store::withdraw(payer, defi_assets::metadata(asset_id), actual_repayment);
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        primary_fungible_store::deposit_with_signer(&vault_signer, fa);

        let position = state.positions.borrow_mut(borrower);
        *vector::borrow_mut(&mut position.borrow_shares, asset_id as u64) =
            shares - shares_to_remove;
        let market = vector::borrow_mut(&mut state.markets, asset_id as u64);
        market.total_borrow_shares = market.total_borrow_shares - shares_to_remove;
    }

    public entry fun liquidate(
        liquidator: &signer,
        borrower: address,
        debt_asset_id: u8,
        collateral_asset_id: u8,
        requested_repayment: u64,
    ) acquires LendingState {
        assert!(requested_repayment > 0, EINVALID_AMOUNT);
        assert_asset_id(debt_asset_id);
        assert_asset_id(collateral_asset_id);
        assert_fresh_prices();
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_all(&mut state.markets);

        assert!(state.positions.contains(borrower), ENO_POSITION);
        let position = state.positions.borrow(borrower);
        let debt_value = position_debt_value(&state.markets, position);
        let liquidation_capacity = position_capacity(&state.markets, position, true);
        assert!(debt_value > liquidation_capacity && debt_value > 0, ENOT_LIQUIDATABLE);

        let health_factor_bps = math64::mul_div(liquidation_capacity, BPS, debt_value);
        let close_factor = if (health_factor_bps < FULL_CLOSE_HEALTH_FACTOR_BPS) {
            BPS
        } else {
            CLOSE_FACTOR_BPS
        };
        let debt_shares = *vector::borrow(&position.borrow_shares, debt_asset_id as u64);
        let debt_market = vector::borrow(&state.markets, debt_asset_id as u64);
        let debt_index = debt_market.borrow_index;
        let debt_amount = math64::mul_div(debt_shares, debt_index, INDEX_SCALE);
        let close_limit_usd = math64::mul_div(debt_value, close_factor, BPS);
        let close_limit_amount = amount_for_usd(close_limit_usd, debt_asset_id);
        let collateral_amount =
            *vector::borrow(&position.collateral, collateral_asset_id as u64);
        let collateral_market = vector::borrow(&state.markets, collateral_asset_id as u64);
        let liquidation_bonus_bps = collateral_market.liquidation_bonus_bps;
        let collateral_value = value_usd(collateral_amount, collateral_asset_id);
        let max_repay_value = math64::mul_div(
            collateral_value,
            BPS,
            BPS + liquidation_bonus_bps,
        );
        let collateral_repay_limit = amount_for_usd(max_repay_value, debt_asset_id);
        let repay_amount = if (requested_repayment > debt_amount) { debt_amount } else { requested_repayment };
        let repay_amount = if (repay_amount > close_limit_amount) { close_limit_amount } else { repay_amount };
        let repay_amount = if (repay_amount > collateral_repay_limit) {
            collateral_repay_limit
        } else {
            repay_amount
        };
        assert!(repay_amount > 0, EROUNDING_TO_ZERO);

        let shares_to_remove = if (repay_amount >= debt_amount) {
            debt_shares
        } else {
            math64::mul_div(repay_amount, INDEX_SCALE, debt_index)
        };
        assert!(shares_to_remove > 0, EROUNDING_TO_ZERO);
        let actual_repayment = debt_amount
            - math64::mul_div(
                debt_shares - shares_to_remove,
                debt_index,
                INDEX_SCALE,
            );
        let actual_repayment_value = value_usd(actual_repayment, debt_asset_id);
        let seized_value = math64::mul_div(
            actual_repayment_value,
            BPS + liquidation_bonus_bps,
            BPS,
        );
        let seized_amount = mul_div_ceil(
            seized_value,
            pow10(asset_decimals(collateral_asset_id)),
            defi_oracle::price(collateral_asset_id),
        );
        assert!(seized_amount <= collateral_amount, EINVALID_LIQUIDATION);

        let payer_fa =
            primary_fungible_store::withdraw(liquidator, defi_assets::metadata(debt_asset_id), actual_repayment);
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        primary_fungible_store::deposit_with_signer(&vault_signer, payer_fa);
        let collateral_fa = primary_fungible_store::withdraw(
            &vault_signer,
            defi_assets::metadata(collateral_asset_id),
            seized_amount,
        );
        primary_fungible_store::deposit(signer::address_of(liquidator), collateral_fa);

        let position = state.positions.borrow_mut(borrower);
        *vector::borrow_mut(&mut position.borrow_shares, debt_asset_id as u64) =
            debt_shares - shares_to_remove;
        *vector::borrow_mut(&mut position.collateral, collateral_asset_id as u64) =
            collateral_amount - seized_amount;
        let debt_market = vector::borrow_mut(&mut state.markets, debt_asset_id as u64);
        debt_market.total_borrow_shares = debt_market.total_borrow_shares - shares_to_remove;
    }

    public entry fun accrue_interest(asset_id: u8) acquires LendingState {
        assert_asset_id(asset_id);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        accrue_market(vector::borrow_mut(&mut state.markets, asset_id as u64));
    }

    public entry fun withdraw_protocol_reserves(
        aptos_framework: &signer,
        asset_id: u8,
        amount: u64,
        recipient: address,
    ) acquires LendingState {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert_asset_id(asset_id);
        assert!(amount > 0, EINVALID_AMOUNT);
        let state = borrow_global_mut<LendingState>(@aptos_framework);
        let market = vector::borrow_mut(&mut state.markets, asset_id as u64);
        assert!(
            amount <= market.protocol_reserves && amount <= available_liquidity(market),
            EINSUFFICIENT_LIQUIDITY,
        );
        market.protocol_reserves = market.protocol_reserves - amount;
        let vault_signer = object::generate_signer_for_extending(&state.vault_extend_ref);
        let fa = primary_fungible_store::withdraw(&vault_signer, defi_assets::metadata(asset_id), amount);
        primary_fungible_store::deposit(recipient, fa);
    }

    #[view]
    public fun market_config(asset_id: u8): (u64, u64, u64, u64, u64, u64, u64)
    acquires LendingState {
        assert_asset_id(asset_id);
        let state = borrow_global<LendingState>(@aptos_framework);
        let market = vector::borrow(&state.markets, asset_id as u64);
        (
            market.max_ltv_bps,
            market.liquidation_threshold_bps,
            market.liquidation_bonus_bps,
            market.total_assets,
            total_borrowed(market),
            available_liquidity(market),
            borrow_rate_bps(market),
        )
    }

    #[view]
    public fun protocol_reserve_balance(asset_id: u8): u64 acquires LendingState {
        assert_asset_id(asset_id);
        let state = borrow_global<LendingState>(@aptos_framework);
        vector::borrow(&state.markets, asset_id as u64).protocol_reserves
    }

    #[view]
    public fun position_balances(owner: address, asset_id: u8): (u64, u64, u64)
    acquires LendingState {
        assert_asset_id(asset_id);
        let state = borrow_global<LendingState>(@aptos_framework);
        if (!state.positions.contains(owner)) {
            return (0, 0, 0);
        };
        let position = state.positions.borrow(owner);
        let market = vector::borrow(&state.markets, asset_id as u64);
        let borrowed = math64::mul_div(
            *vector::borrow(&position.borrow_shares, asset_id as u64),
            market.borrow_index,
            INDEX_SCALE,
        );
        let supply_shares = *vector::borrow(&position.supply_shares, asset_id as u64);
        let supplied = if (supply_shares == 0 || market.total_supply_shares == 0) {
            0
        } else {
            math64::mul_div(supply_shares, market.total_assets, market.total_supply_shares)
        };
        (
            *vector::borrow(&position.collateral, asset_id as u64),
            borrowed,
            supplied,
        )
    }

    fun assert_fresh_prices() {
        defi_oracle::price(0);
        defi_oracle::price(1);
        defi_oracle::price(2);
    }

    fun accrue_all(markets: &mut vector<Market>) {
        let i = 0;
        while (i < vector::length(markets)) {
            accrue_market(vector::borrow_mut(markets, i));
            i = i + 1;
        };
    }

    fun accrue_market(market: &mut Market) {
        let now = timestamp::now_seconds();
        if (now > market.last_accrual_secs) {
            let elapsed = now - market.last_accrual_secs;
            let debt_before = total_borrowed(market);
            let rate = borrow_rate_bps(market);
            let annual_increment = math64::mul_div(market.borrow_index, rate, BPS);
            let index_increase = math64::mul_div(annual_increment, elapsed, YEAR_SECS);
            market.borrow_index = market.borrow_index + index_increase;
            let interest = total_borrowed(market) - debt_before;
            let reserve = math64::mul_div(interest, RESERVE_FACTOR_BPS, BPS);
            market.protocol_reserves = market.protocol_reserves + reserve;
            market.total_assets = market.total_assets + interest - reserve;
            market.last_accrual_secs = now;
        };
    }

    fun borrow_rate_bps(market: &Market): u64 {
        let debt = total_borrowed(market);
        let pool_assets = market.total_assets + market.protocol_reserves;
        let utilization = if (pool_assets == 0) {
            0
        } else {
            let value = math64::mul_div(debt, BPS, pool_assets);
            if (value > BPS) BPS else value
        };
        if (utilization <= OPTIMAL_UTILIZATION_BPS) {
            BASE_RATE_BPS + math64::mul_div(SLOPE_1_BPS, utilization, OPTIMAL_UTILIZATION_BPS)
        } else {
            BASE_RATE_BPS + SLOPE_1_BPS
                + math64::mul_div(
                    SLOPE_2_BPS,
                    utilization - OPTIMAL_UTILIZATION_BPS,
                    BPS - OPTIMAL_UTILIZATION_BPS,
                )
        }
    }

    fun total_borrowed(market: &Market): u64 {
        math64::mul_div(market.total_borrow_shares, market.borrow_index, INDEX_SCALE)
    }

    fun available_liquidity(market: &Market): u64 {
        let assets = market.total_assets + market.protocol_reserves;
        let borrowed = total_borrowed(market);
        if (assets > borrowed) assets - borrowed else 0
    }

    fun position_debt_value(markets: &vector<Market>, position: &Position): u64 {
        let total = 0;
        let i = 0;
        while (i < vector::length(markets)) {
            let market = vector::borrow(markets, i);
            let shares = *vector::borrow(&position.borrow_shares, i);
            let amount = math64::mul_div(shares, market.borrow_index, INDEX_SCALE);
            total = total + value_usd(amount, market.asset_id);
            i = i + 1;
        };
        total
    }

    fun position_capacity(
        markets: &vector<Market>,
        position: &Position,
        use_liquidation_threshold: bool,
    ): u64 {
        let total = 0;
        let i = 0;
        while (i < vector::length(markets)) {
            let market = vector::borrow(markets, i);
            let amount = *vector::borrow(&position.collateral, i);
            let ltv = if (use_liquidation_threshold) {
                market.liquidation_threshold_bps
            } else {
                market.max_ltv_bps
            };
            total = total + math64::mul_div(value_usd(amount, market.asset_id), ltv, BPS);
            i = i + 1;
        };
        total
    }

    fun value_usd(amount: u64, asset_id: u8): u64 {
        math64::mul_div(amount, defi_oracle::price(asset_id), pow10(asset_decimals(asset_id)))
    }

    fun amount_for_usd(value: u64, asset_id: u8): u64 {
        math64::mul_div(value, pow10(asset_decimals(asset_id)), defi_oracle::price(asset_id))
    }

    fun mul_div_ceil(a: u64, b: u64, c: u64): u64 {
        let quotient = math64::mul_div(a, b, c);
        let remainder = ((a as u128) * (b as u128)) % (c as u128);
        if (remainder > 0) quotient + 1 else quotient
    }

    fun ensure_position(positions: &mut Table<address, Position>, owner: address) {
        if (!positions.contains(owner)) {
            positions.add(
                owner,
                Position {
                owner,
                collateral: vector[0, 0, 0],
                supply_shares: vector[0, 0, 0],
                borrow_shares: vector[0, 0, 0],
                },
            );
        };
    }

    fun assert_asset_id(asset_id: u8) {
        assert!(asset_id < 3, EINVALID_ASSET_ID);
    }

    fun asset_decimals(asset_id: u8): u64 {
        if (asset_id == 1) 6 else 8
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

        let supplier = account::create_account(@0xa1);
        let borrower = account::create_account(@0xa2);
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

        let supplier = account::create_account(@0xa1);
        let borrower = account::create_account(@0xa2);
        let liquidator = account::create_account(@0xa3);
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

        let supplier = account::create_account(@0xa1);
        let borrower = account::create_account(@0xa2);
        let liquidator = account::create_account(@0xa3);
        defi_assets::mint_for_testing(1, @0xa1, 5_000_000_000);
        defi_assets::mint_for_testing(1, @0xa3, 5_000_000_000);
        defi_assets::mint_for_testing(2, @0xa2, 300_000_000);

        supply(&supplier, 1, 5_000_000_000);
        deposit_collateral(&borrower, 2, 300_000_000);
        borrow(&borrower, 1, 1_700_000_000);

        defi_oracle::update_price(aptos_framework, 2, 60_100_000_000);
        liquidate(&liquidator, @0xa2, 1, 2, 1_700_000_000);
        let (collateral_after, debt_after, _) = position_balances(@0xa2, 1);
        let (weth_collateral_after, _, _) = position_balances(@0xa2, 2);
        assert!(debt_after == 0, 1);
        assert!(weth_collateral_after > 0 && weth_collateral_after < 300_000_000, 2);
        assert!(primary_fungible_store::balance(@0xa3, defi_assets::metadata(2)) > 0, 3);
        assert!(collateral_after == 0, 4);
    }
}
