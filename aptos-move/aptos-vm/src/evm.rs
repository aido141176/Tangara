use crate::{
    move_vm_ext::{AptosMoveResolver, SessionExt},
    transaction_metadata::TransactionMetadata,
};
use alloy_consensus::transaction::Transaction;
use alloy_primitives::{Address, Bytes, U256};
use aptos_gas_meter::{AptosGasMeter, GasAlgebra};
use aptos_types::{
    account_address::AccountAddress,
    account_config::constants::CORE_CODE_ADDRESS,
    transaction::{evm_transaction::SignedEvmTransaction, ReplayProtector},
};
use move_binary_format::errors::Location;
use move_core_types::{
    gas_algebra::InternalGas,
    identifier::Identifier,
    language_storage::ModuleId,
    value::{serialize_values, MoveValue},
    vm_status::{AbortLocation, StatusCode, VMStatus},
};
use move_vm_runtime::{module_traversal::TraversalContext, ModuleStorage};
use move_vm_types::gas::UnmeteredGasMeter;
use revm::{
    primitives::{AccessListItem, AccountInfo, Bytecode, SpecId, TransactTo, B256},
    Database, Evm,
};
use std::collections::HashMap;

const WEI_PER_OCTA: u128 = SignedEvmTransaction::WEI_PER_OCTA;

pub(crate) fn advance_nonce(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
    txn_data: &TransactionMetadata,
    executable: &aptos_types::transaction::TransactionExecutableRef,
) -> Result<(), VMStatus> {
    let aptos_types::transaction::TransactionExecutableRef::EvmTransaction(raw_transaction) =
        executable
    else {
        return Ok(());
    };
    let signed = SignedEvmTransaction::decode(raw_transaction).map_err(|error| {
        VMStatus::error(
            StatusCode::FAILED_TO_DESERIALIZE_ARGUMENT,
            Some(error.to_string()),
        )
    })?;
    signed
        .validate_chain_id(txn_data.chain_id().id() as u64)
        .map_err(|error| VMStatus::error(StatusCode::INVALID_SIGNATURE, Some(error.to_string())))?;
    let ReplayProtector::SequenceNumber(sequence_number) = txn_data.replay_protector() else {
        return Err(VMStatus::error(
            StatusCode::FEATURE_UNDER_GATING,
            Some("Orderless EVM transactions are not supported".to_string()),
        ));
    };
    if signed.nonce() != sequence_number || signed.aptos_sender() != txn_data.sender() {
        return Err(VMStatus::error(
            StatusCode::INVALID_SIGNATURE,
            Some("EVM sender or nonce does not match the Aptos transaction".to_string()),
        ));
    }

    call_move(
        session,
        module_storage,
        traversal_context,
        "evm_interop",
        "advance_nonce",
        vec![
            MoveValue::Address(txn_data.sender()),
            MoveValue::U64(signed.nonce()),
        ],
    )?;
    Ok(())
}

pub(crate) fn execute(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
    txn_data: &TransactionMetadata,
    raw_transaction: &[u8],
    gas_meter: &mut impl AptosGasMeter,
) -> Result<(), VMStatus> {
    let signed = SignedEvmTransaction::decode(raw_transaction).map_err(|error| {
        VMStatus::error(
            StatusCode::FAILED_TO_DESERIALIZE_ARGUMENT,
            Some(error.to_string()),
        )
    })?;
    signed
        .validate_chain_id(txn_data.chain_id().id() as u64)
        .map_err(|error| VMStatus::error(StatusCode::INVALID_SIGNATURE, Some(error.to_string())))?;

    let configured_gas_price = SignedEvmTransaction::wei_to_octas(signed.effective_gas_price())
        .map_err(|error| {
            VMStatus::error(StatusCode::INVALID_GAS_SPECIFIER, Some(error.to_string()))
        })?;
    if configured_gas_price != u64::from(txn_data.gas_unit_price()) {
        return Err(VMStatus::error(
            StatusCode::INVALID_GAS_SPECIFIER,
            Some("Aptos gas unit price must equal the EVM max fee per gas in octas".to_string()),
        ));
    }

    let (gas_numerator, gas_denominator) =
        read_gas_conversion(session, module_storage, traversal_context)?;
    let aptos_gas_limit = convert_gas(signed.gas_limit(), gas_numerator, gas_denominator)?;
    if aptos_gas_limit > u64::from(txn_data.max_gas_amount()) {
        return Err(VMStatus::error(
            StatusCode::MAX_GAS_UNITS_EXCEEDS_MAX_GAS_UNITS_BOUND,
            Some("Converted EVM gas limit exceeds the Aptos gas limit".to_string()),
        ));
    }

    let sender = signed.aptos_sender();
    let sender_nonce = match txn_data.replay_protector() {
        ReplayProtector::SequenceNumber(nonce) => nonce,
        ReplayProtector::Nonce(_) => {
            return Err(VMStatus::error(
                StatusCode::FEATURE_UNDER_GATING,
                Some("Orderless EVM transactions are not supported".to_string()),
            ));
        },
    };
    if sender_nonce != signed.nonce() {
        return Err(VMStatus::error(
            StatusCode::SEQUENCE_NUMBER_TOO_OLD,
            Some("EVM nonce does not match the Aptos account sequence number".to_string()),
        ));
    }

    let block_timestamp = read_block_timestamp(session, module_storage, traversal_context)?;
    let block_number = read_block_number(session, module_storage, traversal_context)?;
    let logs = {
        let database = EvmDatabase::new(
            session,
            module_storage,
            traversal_context,
            sender,
            signed.nonce(),
        );

        let mut evm = Evm::builder()
            .with_db(database)
            .with_spec_id(SpecId::CANCUN)
            .modify_cfg_env(|cfg| {
                cfg.chain_id = txn_data.chain_id().id() as u64;
                cfg.disable_beneficiary_reward = true;
            })
            .modify_block_env(|block| {
                block.timestamp = U256::from(block_timestamp);
                block.number = U256::from(block_number);
                block.gas_limit = U256::from(signed.gas_limit());
                block.basefee = U256::ZERO;
            })
            .modify_tx_env(|tx| {
                tx.caller = signed.signer;
                tx.gas_limit = signed.gas_limit();
                tx.gas_price = U256::from(signed.max_fee_per_gas());
                tx.gas_priority_fee = signed.envelope.max_priority_fee_per_gas().map(U256::from);
                tx.access_list = signed
                    .envelope
                    .access_list()
                    .map(|access_list| {
                        access_list
                            .iter()
                            .map(|item| AccessListItem {
                                address: item.address,
                                storage_keys: item.storage_keys.clone(),
                            })
                            .collect()
                    })
                    .unwrap_or_default();
                tx.transact_to = match signed.envelope.to() {
                    Some(address) => TransactTo::Call(address),
                    None => TransactTo::Create,
                };
                tx.value = signed.envelope.value();
                tx.data = signed.envelope.input().clone();
                tx.nonce = Some(signed.nonce());
                tx.chain_id = Some(txn_data.chain_id().id() as u64);
            })
            .build();

        let result_and_state = evm.transact().map_err(|error| {
            VMStatus::error(StatusCode::INVALID_GAS_SPECIFIER, Some(error.to_string()))
        })?;
        let gas_used = convert_gas(
            result_and_state.result.gas_used(),
            gas_numerator,
            gas_denominator,
        )?;
        gas_meter
            .algebra_mut()
            .charge_execution(InternalGas::new(gas_used))
            .map_err(|error| error.finish(Location::Undefined).into_vm_status())?;

        if !result_and_state.result.is_success() {
            return Err(evm_execution_abort(
                "EVM execution reverted or halted".to_string(),
            ));
        }

        let logs = result_and_state.result.logs().to_vec();
        let database = evm.context.evm.inner.db;
        database
            .apply_state(
                result_and_state.state,
                result_and_state.result.gas_used(),
                signed.effective_gas_price(),
            )
            .map_err(|error| {
                VMStatus::error(StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR, Some(error))
            })?;
        logs
    };
    for log in logs {
        let topics = log
            .data
            .topics()
            .iter()
            .map(|topic| MoveValue::vector_u8(topic.as_slice().to_vec()))
            .collect();
        call_move(
            session,
            module_storage,
            traversal_context,
            "evm_interop",
            "emit_log",
            vec![
                MoveValue::vector_u8(log.address.as_slice().to_vec()),
                MoveValue::Vector(topics),
                MoveValue::vector_u8(log.data.data.to_vec()),
            ],
        )?;
    }
    Ok(())
}

fn evm_execution_abort(message: String) -> VMStatus {
    VMStatus::MoveAbort {
        location: AbortLocation::Module(ModuleId::new(
            CORE_CODE_ADDRESS,
            Identifier::new("evm_interop").expect("valid Move module identifier"),
        )),
        code: 5,
        message: Some(message),
    }
}

fn convert_gas(gas: u64, numerator: u64, denominator: u64) -> Result<u64, VMStatus> {
    if denominator == 0 {
        return Err(VMStatus::error(
            StatusCode::INVALID_GAS_SPECIFIER,
            Some("EVM gas conversion denominator must be nonzero".to_string()),
        ));
    }
    let scaled_gas = gas.checked_mul(numerator).ok_or_else(|| {
        VMStatus::error(
            StatusCode::INVALID_GAS_SPECIFIER,
            Some("Converted EVM gas amount overflows".to_string()),
        )
    })?;
    (scaled_gas / denominator)
        .checked_add(u64::from(scaled_gas % denominator != 0))
        .ok_or_else(|| {
            VMStatus::error(
                StatusCode::INVALID_GAS_SPECIFIER,
                Some("Converted EVM gas amount overflows".to_string()),
            )
        })
}

fn read_gas_conversion(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
) -> Result<(u64, u64), VMStatus> {
    let values = call_move(
        session,
        module_storage,
        traversal_context,
        "evm_interop",
        "gas_conversion",
        vec![],
    )?;
    let numerator = decode_return::<u64>(&values, 0)?;
    let denominator = decode_return::<u64>(&values, 1)?;
    if numerator == 0 || denominator == 0 {
        return Err(VMStatus::error(
            StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR,
            Some("EVM gas conversion must be nonzero".to_string()),
        ));
    }
    Ok((numerator, denominator))
}

fn read_block_timestamp(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
) -> Result<u64, VMStatus> {
    let values = call_move(
        session,
        module_storage,
        traversal_context,
        "timestamp",
        "now_seconds",
        vec![],
    )?;
    decode_return::<u64>(&values, 0)
}

fn read_block_number(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
) -> Result<u64, VMStatus> {
    let values = call_move(
        session,
        module_storage,
        traversal_context,
        "block",
        "get_current_block_height",
        vec![],
    )?;
    decode_return::<u64>(&values, 0)
}

fn call_move(
    session: &mut SessionExt<impl AptosMoveResolver>,
    module_storage: &impl ModuleStorage,
    traversal_context: &mut TraversalContext,
    module_name: &str,
    function_name: &str,
    args: Vec<MoveValue>,
) -> Result<Vec<Vec<u8>>, VMStatus> {
    let module_id = ModuleId::new(
        CORE_CODE_ADDRESS,
        Identifier::new(module_name).map_err(|error| {
            VMStatus::error(
                StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR,
                Some(error.to_string()),
            )
        })?,
    );
    let function_name = Identifier::new(function_name).map_err(|error| {
        VMStatus::error(
            StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR,
            Some(error.to_string()),
        )
    })?;
    let returns = session
        .execute_function_bypass_visibility(
            &module_id,
            &function_name,
            vec![],
            serialize_values(&args),
            &mut UnmeteredGasMeter,
            traversal_context,
            module_storage,
        )
        .map_err(|error| error.into_vm_status())?;
    Ok(returns
        .return_values
        .into_iter()
        .map(|(bytes, _layout)| bytes)
        .collect())
}

fn decode_return<T: serde::de::DeserializeOwned>(
    returns: &[Vec<u8>],
    index: usize,
) -> Result<T, VMStatus> {
    let bytes = returns.get(index).ok_or_else(|| {
        VMStatus::error(
            StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR,
            Some("EVM Move helper returned too few values".to_string()),
        )
    })?;
    bcs::from_bytes(bytes).map_err(|error| {
        VMStatus::error(
            StatusCode::UNKNOWN_INVARIANT_VIOLATION_ERROR,
            Some(error.to_string()),
        )
    })
}

struct EvmDatabase<'a, 'r, 't, R, M> {
    session: &'a mut SessionExt<'r, R>,
    module_storage: &'a M,
    traversal_context: &'a mut TraversalContext<'t>,
    sender: AccountAddress,
    sender_nonce: u64,
    code_cache: HashMap<B256, Bytecode>,
    code_by_address: HashMap<Address, Vec<u8>>,
    original_balances: HashMap<Address, U256>,
}

impl<'a, 'r, 't, R, M> EvmDatabase<'a, 'r, 't, R, M>
where
    R: AptosMoveResolver,
    M: ModuleStorage,
{
    fn new(
        session: &'a mut SessionExt<'r, R>,
        module_storage: &'a M,
        traversal_context: &'a mut TraversalContext<'t>,
        sender: AccountAddress,
        sender_nonce: u64,
    ) -> Self {
        Self {
            session,
            module_storage,
            traversal_context,
            sender,
            sender_nonce,
            code_cache: HashMap::new(),
            code_by_address: HashMap::new(),
            original_balances: HashMap::new(),
        }
    }

    fn move_call(
        &mut self,
        function_name: &str,
        args: Vec<MoveValue>,
    ) -> Result<Vec<Vec<u8>>, String> {
        call_move(
            self.session,
            self.module_storage,
            self.traversal_context,
            "evm_interop",
            function_name,
            args,
        )
        .map_err(|error| error.to_string())
    }

    fn apply_state(
        mut self,
        state: revm::primitives::EvmState,
        gas_used: u64,
        gas_price: u128,
    ) -> Result<(), String> {
        let sender_address = address_from_account(self.sender);
        let gas_fee = U256::from(gas_used) * U256::from(gas_price);
        let mut debits = Vec::new();
        let mut credits = Vec::new();

        for (address, account) in state {
            if !account.is_touched() {
                continue;
            }
            if account.is_selfdestructed() {
                self.move_call("clear_account", vec![MoveValue::Address(account_address(
                    address,
                ))])?;
            } else {
                let owner = account_address(address);
                let cached_code = self
                    .code_by_address
                    .get(&address)
                    .cloned()
                    .unwrap_or_default();
                let code = account
                    .info
                    .code
                    .as_ref()
                    .map(|bytecode| bytecode.original_bytes().to_vec())
                    .unwrap_or(cached_code);
                self.move_call("write_account", vec![
                    MoveValue::Address(owner),
                    MoveValue::U64(account.info.nonce),
                    MoveValue::vector_u8(code),
                ])?;

                for (key, slot) in account.storage {
                    if slot.is_changed() {
                        self.move_call("write_storage", vec![
                            MoveValue::Address(owner),
                            MoveValue::vector_u8(key.to_be_bytes::<32>().to_vec()),
                            MoveValue::vector_u8(slot.present_value().to_be_bytes::<32>().to_vec()),
                        ])?;
                    }
                }
            }

            let original_balance = self
                .original_balances
                .get(&address)
                .copied()
                .unwrap_or(U256::ZERO);
            let mut final_balance = account.info.balance;
            if address == sender_address {
                final_balance += gas_fee;
            }
            if final_balance > original_balance {
                credits.push((account_address(address), final_balance - original_balance));
            } else if original_balance > final_balance {
                debits.push((account_address(address), original_balance - final_balance));
            }
        }

        let mut senders = Vec::new();
        let mut recipients = Vec::new();
        let mut amounts = Vec::new();
        let mut credit_index = 0;
        let mut credit_remaining = credits
            .first()
            .map(|(_, amount)| *amount)
            .unwrap_or(U256::ZERO);
        for (debit_address, debit_amount) in debits {
            let mut remaining = debit_amount;
            while remaining > U256::ZERO {
                let (credit_address, _) = credits.get(credit_index).ok_or_else(|| {
                    "EVM state balance changes do not conserve native-token supply".to_string()
                })?;
                let amount = remaining.min(credit_remaining);
                if amount.is_zero() {
                    return Err(
                        "EVM state balance changes do not conserve native-token supply".to_string(),
                    );
                }
                let amount_octas = wei_to_octas(amount)?;
                senders.push(debit_address);
                recipients.push(*credit_address);
                amounts.push(amount_octas);
                remaining -= amount;
                credit_remaining -= amount;
                if credit_remaining.is_zero() {
                    credit_index += 1;
                    credit_remaining = credits
                        .get(credit_index)
                        .map(|(_, amount)| *amount)
                        .unwrap_or(U256::ZERO);
                }
            }
        }
        if credit_index < credits.len() && !credit_remaining.is_zero() {
            return Err(
                "EVM state balance changes do not conserve native-token supply".to_string(),
            );
        }
        self.move_call("apply_native_transfers", vec![
            MoveValue::vector_address(senders),
            MoveValue::vector_address(recipients),
            MoveValue::Vector(amounts.into_iter().map(MoveValue::U64).collect()),
        ])?;
        Ok(())
    }
}

impl<R, M> Database for EvmDatabase<'_, '_, '_, R, M>
where
    R: AptosMoveResolver,
    M: ModuleStorage,
{
    type Error = String;

    fn basic(&mut self, address: Address) -> Result<Option<AccountInfo>, Self::Error> {
        let owner = account_address(address);
        let values = self.move_call("read_account", vec![MoveValue::Address(owner)])?;
        let nonce = decode_return::<u64>(&values, 0).map_err(|error| error.to_string())?;
        let code = decode_return::<Vec<u8>>(&values, 1).map_err(|error| error.to_string())?;
        let values = self.move_call("native_balance", vec![MoveValue::Address(owner)])?;
        let balance_octas = decode_return::<u64>(&values, 0).map_err(|error| error.to_string())?;
        let balance = U256::from(balance_octas) * U256::from(WEI_PER_OCTA);
        self.original_balances.insert(address, balance);
        self.code_by_address.insert(address, code.clone());

        let nonce = if owner == self.sender {
            self.sender_nonce
        } else {
            nonce
        };
        if nonce == 0 && balance.is_zero() && code.is_empty() {
            return Ok(None);
        }

        let bytecode = Bytecode::new_raw(Bytes::from(code));
        let code_hash = bytecode.hash_slow();
        self.code_cache.insert(code_hash, bytecode.clone());
        Ok(Some(AccountInfo {
            balance,
            nonce,
            code_hash,
            code: Some(bytecode),
        }))
    }

    fn code_by_hash(&mut self, code_hash: B256) -> Result<Bytecode, Self::Error> {
        Ok(self
            .code_cache
            .get(&code_hash)
            .cloned()
            .unwrap_or_else(|| Bytecode::new_raw(Bytes::new())))
    }

    fn storage(&mut self, address: Address, index: U256) -> Result<U256, Self::Error> {
        let values = self.move_call("read_storage", vec![
            MoveValue::Address(account_address(address)),
            MoveValue::vector_u8(index.to_be_bytes::<32>().to_vec()),
        ])?;
        let value = decode_return::<Option<Vec<u8>>>(&values, 0)
            .map_err(|error| error.to_string())?
            .unwrap_or_else(|| vec![0; 32]);
        let array: [u8; 32] = value
            .try_into()
            .map_err(|_| "EVM storage value must contain 32 bytes".to_string())?;
        Ok(U256::from_be_bytes(array))
    }

    fn block_hash(&mut self, _number: u64) -> Result<B256, Self::Error> {
        Ok(B256::ZERO)
    }
}

fn account_address(address: Address) -> AccountAddress {
    let mut bytes = [0; AccountAddress::LENGTH];
    bytes[AccountAddress::LENGTH - 20..].copy_from_slice(address.as_slice());
    AccountAddress::new(bytes)
}

fn address_from_account(address: AccountAddress) -> Address {
    Address::from_slice(&address.as_ref()[AccountAddress::LENGTH - 20..])
}

fn wei_to_octas(wei: U256) -> Result<u64, String> {
    let divisor = U256::from(WEI_PER_OCTA);
    if wei % divisor != U256::ZERO {
        return Err("EVM balance change is not an integral number of octas".to_string());
    }
    (wei / divisor)
        .try_into()
        .map_err(|_| "EVM balance exceeds the native token range".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gas_conversion_rounds_up_and_rejects_overflow() {
        assert_eq!(convert_gas(5, 1, 2).unwrap(), 3);
        assert!(convert_gas(1, 1, 0).is_err());
        assert!(convert_gas(u64::MAX, 2, 1).is_err());
    }
}
