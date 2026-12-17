#[test_only]
module aptos_framework::defi_oracle_tests {
    use aptos_framework::defi_oracle::{
        authorized_oracle,
        max_price_age_secs,
        price,
        update_price,
    };
    use aptos_framework::genesis;
    use aptos_framework::timestamp;

    const PRICE_SCALE: u64 = 100_000_000;
    const MAX_PRICE_AGE_SECS: u64 = 300;
    const ESTALE_PRICE: u64 = 5;
    const ENOT_AUTHORIZED_ORACLE: u64 = 4;

    #[test(aptos_framework = @0x1)]
    fun test_governance_oracle_update(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);
        assert!(authorized_oracle() == @aptos_framework, 1);
        assert!(max_price_age_secs() == MAX_PRICE_AGE_SECS, 2);
        update_price(aptos_framework, 2, 250_000_000_000);
        assert!(price(2) == 250_000_000_000, 3);
    }

    #[test(aptos_framework = @0x1)]
    #[expected_failure(abort_code = ESTALE_PRICE, location = aptos_framework::defi_oracle)]
    fun test_stale_price_is_rejected(aptos_framework: &signer) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);
        timestamp::fast_forward_seconds(MAX_PRICE_AGE_SECS + 1);
        price(0);
    }

    #[test(aptos_framework = @0x1, outsider = @0xa9)]
    #[expected_failure(abort_code = ENOT_AUTHORIZED_ORACLE, location = aptos_framework::defi_oracle)]
    fun test_only_configured_oracle_can_update(
        aptos_framework: &signer,
        outsider: &signer,
    ) {
        genesis::setup();
        genesis::initialize_aptos_coin_for_testing(aptos_framework);
        update_price(outsider, 0, PRICE_SCALE * 2);
    }
}
