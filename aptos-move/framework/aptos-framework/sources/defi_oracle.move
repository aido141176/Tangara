module aptos_framework::defi_oracle {
    use aptos_framework::system_addresses;
    use aptos_framework::timestamp;
    use std::signer;
    use std::vector;

    friend aptos_framework::genesis;

    const EALREADY_INITIALIZED: u64 = 1;
    const EINVALID_ASSET_ID: u64 = 2;
    const EINVALID_PRICE: u64 = 3;
    const ENOT_AUTHORIZED_ORACLE: u64 = 4;
    const ESTALE_PRICE: u64 = 5;

    const PRICE_SCALE: u64 = 100_000_000;
    const MAX_PRICE_AGE_SECS: u64 = 300;

    struct PriceFeed has store, copy, drop {
        price: u64,
        updated_at_secs: u64,
    }

    struct OracleConfig has key {
        authorized_oracle: address,
        max_price_age_secs: u64,
        feeds: vector<PriceFeed>,
    }

    public(friend) fun initialize(aptos_framework: &signer) {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert!(!exists<OracleConfig>(@aptos_framework), EALREADY_INITIALIZED);

        let now = timestamp::now_seconds();
        move_to(
            aptos_framework,
            OracleConfig {
                authorized_oracle: @aptos_framework,
                max_price_age_secs: MAX_PRICE_AGE_SECS,
                feeds: vector[
                    PriceFeed { price: PRICE_SCALE, updated_at_secs: now },
                    PriceFeed { price: PRICE_SCALE, updated_at_secs: now },
                    PriceFeed { price: 300_000_000_000, updated_at_secs: now },
                ],
            },
        );
    }

    public entry fun update_price(
        oracle: &signer,
        asset_id: u8,
        price: u64,
    ) acquires OracleConfig {
        let config = borrow_global_mut<OracleConfig>(@aptos_framework);
        assert!(signer::address_of(oracle) == config.authorized_oracle, ENOT_AUTHORIZED_ORACLE);
        assert!((asset_id as u64) < vector::length(&config.feeds), EINVALID_ASSET_ID);
        assert!(price > 0, EINVALID_PRICE);
        let feed = vector::borrow_mut(&mut config.feeds, asset_id as u64);
        feed.price = price;
        feed.updated_at_secs = timestamp::now_seconds();
    }

    public entry fun set_authorized_oracle(
        aptos_framework: &signer,
        authorized_oracle: address,
    ) acquires OracleConfig {
        system_addresses::assert_aptos_framework(aptos_framework);
        borrow_global_mut<OracleConfig>(@aptos_framework).authorized_oracle = authorized_oracle;
    }

    #[view]
    public fun price(asset_id: u8): u64 acquires OracleConfig {
        let config = borrow_global<OracleConfig>(@aptos_framework);
        assert!((asset_id as u64) < vector::length(&config.feeds), EINVALID_ASSET_ID);
        let feed = vector::borrow(&config.feeds, asset_id as u64);
        let now = timestamp::now_seconds();
        assert!(
            now >= feed.updated_at_secs
                && now - feed.updated_at_secs <= config.max_price_age_secs,
            ESTALE_PRICE,
        );
        feed.price
    }

    #[view]
    public fun price_updated_at(asset_id: u8): u64 acquires OracleConfig {
        let config = borrow_global<OracleConfig>(@aptos_framework);
        assert!((asset_id as u64) < vector::length(&config.feeds), EINVALID_ASSET_ID);
        vector::borrow(&config.feeds, asset_id as u64).updated_at_secs
    }

    #[view]
    public fun authorized_oracle(): address acquires OracleConfig {
        borrow_global<OracleConfig>(@aptos_framework).authorized_oracle
    }

    #[view]
    public fun max_price_age_secs(): u64 acquires OracleConfig {
        borrow_global<OracleConfig>(@aptos_framework).max_price_age_secs
    }
}
