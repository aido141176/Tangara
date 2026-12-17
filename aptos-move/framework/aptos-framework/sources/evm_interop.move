module aptos_framework::evm_interop {
    use std::bcs;
    use std::error;
    use std::option::{Self, Option};
    use std::signer;
    use std::vector;

    use aptos_std::table::{Self, Table};
    use aptos_framework::aptos_coin::AptosCoin;
    use aptos_framework::coin;
    use aptos_framework::create_signer;
    use aptos_framework::event;
    use aptos_framework::fungible_asset::{Metadata, TransferRef};
    use aptos_framework::object::Object;
    use aptos_framework::primary_fungible_store;
    use aptos_framework::system_addresses;
    use aptos_framework::util;

    friend aptos_framework::genesis;

    const E_INVALID_H160: u64 = 1;
    const E_INVALID_EVM_VALUE: u64 = 2;
    const E_INVALID_EVM_NONCE: u64 = 3;
    const WEI_PER_OCTA: u128 = 10000000000;

    struct EvmInteropState has key {
        transfer_ref: TransferRef,
    }

    struct EvmAccount has key {
        nonce: u64,
        code: vector<u8>,
        storage: Table<vector<u8>, vector<u8>>,
        storage_keys: vector<vector<u8>>,
    }

    #[event]
    struct EvmLogEvent has drop, store {
        emitter: vector<u8>,
        topics: vector<vector<u8>>,
        data: vector<u8>,
    }

    public(friend) fun initialize(
        aptos_framework: &signer,
        transfer_ref: TransferRef,
    ) {
        system_addresses::assert_aptos_framework(aptos_framework);
        move_to(
            aptos_framework,
            EvmInteropState { transfer_ref },
        );
    }

    public fun evm_address_to_aptos_address(h160: vector<u8>): address {
        assert!(h160.length() == 20, error::invalid_argument(E_INVALID_H160));
        let address_bytes = vector::empty<u8>();
        let i = 0;
        while (i < 12) {
            address_bytes.push_back(0);
            i = i + 1;
        };
        address_bytes.append(h160);
        util::address_from_bytes(address_bytes)
    }

    public fun aptos_address_to_evm_address(owner: address): vector<u8> {
        let bytes = bcs::to_bytes(&owner);
        let i = 0;
        while (i < 12) {
            assert!(*bytes.borrow(i) == 0, error::invalid_argument(E_INVALID_H160));
            i = i + 1;
        };
        let h160 = vector::empty<u8>();
        while (i < 32) {
            h160.push_back(*bytes.borrow(i));
            i = i + 1;
        };
        h160
    }

    public fun wei_to_octas(wei: u128): u64 {
        assert!(wei % WEI_PER_OCTA == 0, error::invalid_argument(E_INVALID_EVM_VALUE));
        let octas = wei / WEI_PER_OCTA;
        assert!(octas <= 18446744073709551615, error::invalid_argument(E_INVALID_EVM_VALUE));
        octas as u64
    }

    public fun octas_to_wei(octas: u64): u128 {
        (octas as u128) * WEI_PER_OCTA
    }

    public fun native_balance(owner: address): u64 {
        primary_fungible_store::balance(owner, apt_metadata())
    }

    public entry fun transfer_native(
        sender: &signer,
        recipient_h160: vector<u8>,
        amount_wei: u128,
    ) {
        let sender_address = signer::address_of(sender);
        let _ = aptos_address_to_evm_address(sender_address);
        primary_fungible_store::transfer(
            sender,
            apt_metadata(),
            evm_address_to_aptos_address(recipient_h160),
            wei_to_octas(amount_wei),
        );
    }

    public(friend) fun gas_conversion(): (u64, u64) {
        (1, 1)
    }

    public(friend) fun read_account(owner: address): (u64, vector<u8>) acquires EvmAccount {
        if (exists<EvmAccount>(owner)) {
            let account = borrow_global<EvmAccount>(owner);
            (account.nonce, account.code)
        } else {
            (0, vector::empty())
        }
    }

    public(friend) fun read_storage(
        owner: address,
        key: vector<u8>,
    ): Option<vector<u8>> acquires EvmAccount {
        assert!(key.length() == 32, error::invalid_argument(E_INVALID_H160));
        if (exists<EvmAccount>(owner)) {
            let storage = &borrow_global<EvmAccount>(owner).storage;
            if (storage.contains(copy key)) {
                option::some(*storage.borrow(key))
            } else {
                option::none()
            }
        } else {
            option::none()
        }
    }

    public(friend) fun write_account(
        owner: address,
        nonce: u64,
        code: vector<u8>,
    ) acquires EvmAccount {
        if (exists<EvmAccount>(owner)) {
            let account = borrow_global_mut<EvmAccount>(owner);
            account.nonce = nonce;
            account.code = code;
        } else {
            let owner_signer = create_signer::create_signer(owner);
            move_to(
                &owner_signer,
                EvmAccount {
                    nonce,
                    code,
                    storage: table::new(),
                    storage_keys: vector::empty(),
                },
            );
        }
    }

    public(friend) fun advance_nonce(owner: address, expected_nonce: u64) acquires EvmAccount {
        if (exists<EvmAccount>(owner)) {
            let account = borrow_global_mut<EvmAccount>(owner);
            assert!(account.nonce == expected_nonce, error::invalid_argument(E_INVALID_EVM_NONCE));
            account.nonce = account.nonce + 1;
        } else {
            assert!(expected_nonce == 0, error::invalid_argument(E_INVALID_EVM_NONCE));
            let owner_signer = create_signer::create_signer(owner);
            move_to(
                &owner_signer,
                EvmAccount {
                    nonce: 1,
                    code: vector::empty(),
                    storage: table::new(),
                    storage_keys: vector::empty(),
                },
            );
        }
    }

    public(friend) fun write_storage(
        owner: address,
        key: vector<u8>,
        value: vector<u8>,
    ) acquires EvmAccount {
        assert!(
            key.length() == 32 && value.length() == 32,
            error::invalid_argument(E_INVALID_H160),
        );
        if (!exists<EvmAccount>(owner)) {
            let owner_signer = create_signer::create_signer(owner);
            move_to(
                &owner_signer,
                EvmAccount {
                    nonce: 0,
                    code: vector::empty(),
                    storage: table::new(),
                    storage_keys: vector::empty(),
                },
            );
        };
        let account = borrow_global_mut<EvmAccount>(owner);
        if (is_zero(&value)) {
            if (account.storage.contains(copy key)) {
                account.storage.remove(copy key);
                let index = find_storage_key(&account.storage_keys, &key);
                account.storage_keys.remove(index);
            };
        } else {
            if (!account.storage.contains(copy key)) {
                account.storage_keys.push_back(copy key);
            };
            account.storage.upsert(key, value);
        }
    }

    public(friend) fun clear_account(owner: address) acquires EvmAccount {
        if (exists<EvmAccount>(owner)) {
            let account = borrow_global_mut<EvmAccount>(owner);
            while (!account.storage_keys.is_empty()) {
                let key = account.storage_keys.pop_back();
                if (account.storage.contains(copy key)) {
                    account.storage.remove(key);
                };
            };
            account.nonce = 0;
            account.code = vector::empty();
        };
    }

    public(friend) fun emit_log(
        emitter: vector<u8>,
        topics: vector<vector<u8>>,
        data: vector<u8>,
    ) {
        assert!(emitter.length() == 20, error::invalid_argument(E_INVALID_H160));
        event::emit(EvmLogEvent { emitter, topics, data });
    }

    public(friend) fun apply_native_transfers(
        senders: vector<address>,
        recipients: vector<address>,
        amounts_octas: vector<u64>,
    ) acquires EvmInteropState {
        assert!(
            senders.length() == recipients.length()
                && senders.length() == amounts_octas.length(),
            error::invalid_argument(E_INVALID_EVM_VALUE),
        );
        let transfer_ref = &borrow_global<EvmInteropState>(@aptos_framework).transfer_ref;
        let i = 0;
        while (i < senders.length()) {
            primary_fungible_store::transfer_with_ref(
                transfer_ref,
                *senders.borrow(i),
                *recipients.borrow(i),
                *amounts_octas.borrow(i),
            );
            i = i + 1;
        };
    }

    fun apt_metadata(): Object<Metadata> {
        let metadata_opt = coin::paired_metadata<AptosCoin>();
        assert!(metadata_opt.is_some(), error::not_found(E_INVALID_EVM_VALUE));
        metadata_opt.extract()
    }

    fun is_zero(value: &vector<u8>): bool {
        let i = 0;
        while (i < value.length()) {
            if (*value.borrow(i) != 0) {
                return false
            };
            i = i + 1;
        };
        true
    }

    fun find_storage_key(keys: &vector<vector<u8>>, target: &vector<u8>): u64 {
        let i = 0;
        while (i < keys.length()) {
            if (*keys.borrow(i) == *target) {
                return i
            };
            i = i + 1;
        };
        abort error::not_found(E_INVALID_H160)
    }

    #[test]
    fun test_h160_address_round_trip() {
        let h160 = vector[
            1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10,
            11, 12, 13, 14, 15, 16, 17, 18, 19, 20,
        ];
        let aptos_address = evm_address_to_aptos_address(copy h160);
        assert!(aptos_address_to_evm_address(aptos_address) == h160, E_INVALID_H160);
    }

    #[test]
    fun test_wei_to_octas_requires_exact_conversion() {
        assert!(wei_to_octas(WEI_PER_OCTA) == 1, E_INVALID_EVM_VALUE);
    }

    #[test]
    fun test_gas_conversion_is_fixed_one_to_one() {
        let (numerator, denominator) = gas_conversion();
        assert!(numerator == 1 && denominator == 1, E_INVALID_EVM_VALUE);
    }

    #[test]
    fun test_nonce_advances_for_failed_or_successful_execution() {
        let owner = @0xcafe;
        advance_nonce(owner, 0);
        let (nonce, _) = read_account(owner);
        assert!(nonce == 1, E_INVALID_EVM_NONCE);
    }

    #[test]
    #[expected_failure]
    fun test_nonce_rejects_replay() {
        let owner = @0xcafe;
        advance_nonce(owner, 0);
        advance_nonce(owner, 0);
    }

    #[test]
    fun test_storage_round_trip() {
        let owner = @0xcafe;
        let key = vector[
            1u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ];
        let value = vector[
            2u8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        ];
        write_storage(owner, copy key, copy value);
        let stored_value = read_storage(owner, key).extract();
        assert!(stored_value == value, E_INVALID_H160);
    }

    #[test]
    #[expected_failure]
    fun test_wei_to_octas_rejects_fractional_octa() {
        let _ = wei_to_octas(1);
    }
}
