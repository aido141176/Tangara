module aptos_framework::agent_account {
    use std::error;
    use std::signer;
    use std::vector;
    use aptos_framework::create_signer;
    use aptos_framework::timestamp;

    friend aptos_framework::transaction_validation;

    const EALREADY_REGISTERED: u64 = 1;
    const EAGENT_NOT_OWNED: u64 = 2;
    const EAGENT_REVOKED: u64 = 3;
    const EUNSUPPORTED_TRANSACTION: u64 = 4;
    const ETARGET_NOT_ALLOWED: u64 = 5;
    const EMAX_SPEND_PER_TX_EXCEEDED: u64 = 6;
    const EDAILY_SPEND_LIMIT_EXCEEDED: u64 = 7;

    const SECONDS_PER_DAY: u64 = 86400;

    /// Spending policy for transactions authorized by the account at this address.
    struct AgentAccount has key {
        owner: address,
        max_spend_per_tx: u64,
        daily_spend_limit: u64,
        spent_today: u64,
        last_reset_timestamp: u64,
        allowed_targets: vector<address>,
        is_revoked: bool,
    }

    /// Index used by the owner to manage AgentAccount resources stored at other addresses.
    struct OwnedAgents has key {
        agents: vector<address>,
    }

    /// Register an agent account. Both the owner and agent address must authorize registration.
    public entry fun register_agent(
        owner: &signer,
        agent: &signer,
        max_spend_per_tx: u64,
        daily_spend_limit: u64,
        allowed_targets: vector<address>,
    ) acquires OwnedAgents {
        let owner_address = signer::address_of(owner);
        let agent_address = signer::address_of(agent);
        assert!(
            !exists<AgentAccount>(agent_address),
            error::already_exists(EALREADY_REGISTERED),
        );

        if (!exists<OwnedAgents>(owner_address)) {
            move_to(owner, OwnedAgents { agents: vector::empty() });
        };
        let agents = &mut borrow_global_mut<OwnedAgents>(owner_address).agents;
        assert!(
            !vector::contains(agents, &agent_address),
            error::already_exists(EALREADY_REGISTERED),
        );
        agents.push_back(agent_address);

        move_to(agent, AgentAccount {
            owner: owner_address,
            max_spend_per_tx,
            daily_spend_limit,
            spent_today: 0,
            last_reset_timestamp: timestamp::now_seconds(),
            allowed_targets,
            is_revoked: false,
        });
    }

    /// Update an agent's limits and module-address allowlist.
    public entry fun update_agent_limits(
        owner: &signer,
        agent_address: address,
        max_spend_per_tx: u64,
        daily_spend_limit: u64,
        allowed_targets: vector<address>,
    ) acquires AgentAccount, OwnedAgents {
        let owner_address = signer::address_of(owner);
        assert_agent_owned_by(owner_address, agent_address);
        let agent_signer = create_signer::create_signer(agent_address);
        let agent = borrow_global_mut<AgentAccount>(signer::address_of(&agent_signer));
        agent.max_spend_per_tx = max_spend_per_tx;
        agent.daily_spend_limit = daily_spend_limit;
        agent.allowed_targets = allowed_targets;
    }

    /// Immediately disable transactions from an agent account. Revocation is permanent.
    public entry fun revoke_agent(owner: &signer, agent_address: address) acquires AgentAccount, OwnedAgents {
        let owner_address = signer::address_of(owner);
        assert_agent_owned_by(owner_address, agent_address);
        let agent_signer = create_signer::create_signer(agent_address);
        borrow_global_mut<AgentAccount>(signer::address_of(&agent_signer)).is_revoked = true;
    }

    fun assert_agent_owned_by(owner_address: address, agent_address: address) acquires AgentAccount, OwnedAgents {
        assert!(
            exists<OwnedAgents>(owner_address)
                && vector::contains(
                    &borrow_global<OwnedAgents>(owner_address).agents,
                    &agent_address,
                )
                && exists<AgentAccount>(agent_address)
                && borrow_global<AgentAccount>(agent_address).owner == owner_address,
            error::permission_denied(EAGENT_NOT_OWNED),
        );
    }

    /// Called by transaction validation for each transaction signer.
    /// Only known direct APT transfer entry functions are accepted for registered agents.
    public(friend) fun validate_agent_transaction(
        agent_address: address,
        is_supported_transfer: bool,
        target_module_address: address,
        transfer_amount: u64,
        gas_unit_price: u64,
        max_gas_units: u64,
    ) acquires AgentAccount {
        if (exists<AgentAccount>(agent_address)) {
            let agent = borrow_global_mut<AgentAccount>(agent_address);
            assert!(!agent.is_revoked, error::permission_denied(EAGENT_REVOKED));
            assert!(is_supported_transfer, error::permission_denied(EUNSUPPORTED_TRANSACTION));
            assert!(
                vector::contains(&agent.allowed_targets, &target_module_address),
                error::permission_denied(ETARGET_NOT_ALLOWED),
            );

            let now = timestamp::now_seconds();
            if (now >= agent.last_reset_timestamp
                && now - agent.last_reset_timestamp >= SECONDS_PER_DAY) {
                agent.spent_today = 0;
                agent.last_reset_timestamp = now;
            };

            let total_spend =
                (gas_unit_price as u128) * (max_gas_units as u128)
                    + (transfer_amount as u128);
            assert!(
                total_spend <= (agent.max_spend_per_tx as u128),
                error::out_of_range(EMAX_SPEND_PER_TX_EXCEEDED),
            );
            assert!(
                (agent.spent_today as u128) + total_spend
                    <= (agent.daily_spend_limit as u128),
                error::out_of_range(EDAILY_SPEND_LIMIT_EXCEEDED),
            );
            agent.spent_today = ((agent.spent_today as u128) + total_spend) as u64;
        };
    }

    #[test(aptos_framework = @aptos_framework, owner = @0x123, agent = @0x456)]
    fun test_register_and_validate(
        aptos_framework: &signer,
        owner: &signer,
        agent: &signer,
    ) acquires AgentAccount, OwnedAgents {
        timestamp::set_time_has_started_for_testing(aptos_framework);
        register_agent(owner, agent, 20, 100, vector[@aptos_framework]);

        let agent_address = signer::address_of(agent);
        validate_agent_transaction(agent_address, true, @aptos_framework, 4, 2, 5);
        assert!(borrow_global<AgentAccount>(agent_address).spent_today == 14, 0);
    }

    #[test(aptos_framework = @aptos_framework, owner = @0x123, agent = @0x456)]
    #[expected_failure]
    fun test_transaction_spend_limit_enforced(
        aptos_framework: &signer,
        owner: &signer,
        agent: &signer,
    ) acquires AgentAccount, OwnedAgents {
        timestamp::set_time_has_started_for_testing(aptos_framework);
        register_agent(owner, agent, 10, 100, vector[@aptos_framework]);
        validate_agent_transaction(signer::address_of(agent), true, @aptos_framework, 1, 2, 5);
    }

    #[test(aptos_framework = @aptos_framework, owner = @0x123, agent = @0x456)]
    #[expected_failure]
    fun test_daily_spend_limit_enforced(
        aptos_framework: &signer,
        owner: &signer,
        agent: &signer,
    ) acquires AgentAccount, OwnedAgents {
        timestamp::set_time_has_started_for_testing(aptos_framework);
        register_agent(owner, agent, 20, 15, vector[@aptos_framework]);
        let agent_address = signer::address_of(agent);
        validate_agent_transaction(agent_address, true, @aptos_framework, 1, 2, 5);
        validate_agent_transaction(agent_address, true, @aptos_framework, 1, 2, 5);
    }

    #[test(aptos_framework = @aptos_framework, owner = @0x123, agent = @0x456)]
    fun test_daily_spend_resets_after_one_day(
        aptos_framework: &signer,
        owner: &signer,
        agent: &signer,
    ) acquires AgentAccount, OwnedAgents {
        timestamp::set_time_has_started_for_testing(aptos_framework);
        register_agent(owner, agent, 20, 15, vector[@aptos_framework]);
        let agent_address = signer::address_of(agent);
        validate_agent_transaction(agent_address, true, @aptos_framework, 1, 2, 5);
        timestamp::update_global_time_for_test_secs(
            timestamp::now_seconds() + SECONDS_PER_DAY
        );
        validate_agent_transaction(agent_address, true, @aptos_framework, 1, 2, 5);
        assert!(borrow_global<AgentAccount>(agent_address).spent_today == 8, 0);
    }

    #[test(aptos_framework = @aptos_framework, owner = @0x123, agent = @0x456)]
    #[expected_failure]
    fun test_owner_revocation_blocks_agent(
        aptos_framework: &signer,
        owner: &signer,
        agent: &signer,
    ) acquires AgentAccount, OwnedAgents {
        timestamp::set_time_has_started_for_testing(aptos_framework);
        register_agent(owner, agent, 20, 100, vector[@aptos_framework]);
        let agent_address = signer::address_of(agent);
        revoke_agent(owner, agent_address);
        validate_agent_transaction(agent_address, true, @aptos_framework, 1, 2, 5);
    }
}
