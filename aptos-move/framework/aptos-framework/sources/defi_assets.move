module aptos_framework::defi_assets {
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::coin;
    use aptos_framework::fungible_asset::{Self, Metadata, MintRef};
    use aptos_framework::object::{Self, Object};
    use aptos_framework::primary_fungible_store;
    use aptos_framework::system_addresses;
    use std::option;
    use std::string;

    friend aptos_framework::genesis;
    friend aptos_framework::enshrined_lending;
    friend aptos_framework::enshrined_clob;

    const EALREADY_INITIALIZED: u64 = 1;
    const EAPT_METADATA_MISSING: u64 = 2;
    const EINVALID_ASSET_ID: u64 = 3;

    struct AssetRegistry has key {
        tgr: Object<Metadata>,
        usdc: Object<Metadata>,
        weth: Object<Metadata>,
        usdc_mint_ref: MintRef,
        weth_mint_ref: MintRef,
    }

    public(friend) fun initialize(aptos_framework: &signer) {
        system_addresses::assert_aptos_framework(aptos_framework);
        assert!(!exists<AssetRegistry>(@aptos_framework), EALREADY_INITIALIZED);

        let tgr = coin::paired_metadata<AptosCoin>();
        assert!(tgr.is_some(), EAPT_METADATA_MISSING);
        let tgr = tgr.destroy_some();

        let usdc_constructor = object::create_named_object(aptos_framework, b"USDC");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &usdc_constructor,
            option::none(),
            string::utf8(b"USD Coin"),
            string::utf8(b"USDC"),
            6,
            string::utf8(b""),
            string::utf8(b""),
        );
        let usdc = usdc_constructor.object_from_constructor_ref<Metadata>();
        let usdc_mint_ref = fungible_asset::generate_mint_ref(&usdc_constructor);

        let weth_constructor = object::create_named_object(aptos_framework, b"WETH");
        primary_fungible_store::create_primary_store_enabled_fungible_asset(
            &weth_constructor,
            option::none(),
            string::utf8(b"Wrapped Ether"),
            string::utf8(b"WETH"),
            8,
            string::utf8(b""),
            string::utf8(b""),
        );
        let weth = weth_constructor.object_from_constructor_ref<Metadata>();
        let weth_mint_ref = fungible_asset::generate_mint_ref(&weth_constructor);

        move_to(
            aptos_framework,
            AssetRegistry { tgr, usdc, weth, usdc_mint_ref, weth_mint_ref },
        );
    }

    public fun metadata(asset_id: u8): Object<Metadata> acquires AssetRegistry {
        let registry = borrow_global<AssetRegistry>(@aptos_framework);
        if (asset_id == 0) {
            registry.tgr
        } else if (asset_id == 1) {
            registry.usdc
        } else if (asset_id == 2) {
            registry.weth
        } else {
            abort EINVALID_ASSET_ID
        }
    }

    public fun tgr_metadata(): Object<Metadata> acquires AssetRegistry {
        borrow_global<AssetRegistry>(@aptos_framework).tgr
    }

    public fun usdc_metadata(): Object<Metadata> acquires AssetRegistry {
        borrow_global<AssetRegistry>(@aptos_framework).usdc
    }

    public fun weth_metadata(): Object<Metadata> acquires AssetRegistry {
        borrow_global<AssetRegistry>(@aptos_framework).weth
    }

    #[test_only]
    public fun mint_for_testing(asset_id: u8, recipient: address, amount: u64)
    acquires AssetRegistry {
        let registry = borrow_global<AssetRegistry>(@aptos_framework);
        let fa = if (asset_id == 1) {
            registry.usdc_mint_ref.mint(amount)
        } else if (asset_id == 2) {
            registry.weth_mint_ref.mint(amount)
        } else {
            abort EINVALID_ASSET_ID
        };
        primary_fungible_store::deposit(recipient, fa);
    }
}
