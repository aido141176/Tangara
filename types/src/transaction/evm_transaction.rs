use crate::account_address::AccountAddress;
use alloy_consensus::{
    transaction::{Transaction, TxEnvelope},
    Typed2718,
};
use alloy_eips::eip2718::Decodable2718;
use alloy_primitives::Address;
use anyhow::{ensure, Context, Result};

#[derive(Clone, Debug)]
pub struct SignedEvmTransaction {
    pub envelope: TxEnvelope,
    pub signer: Address,
}

impl SignedEvmTransaction {
    pub const WEI_PER_OCTA: u128 = 10_000_000_000;

    pub fn decode(raw_transaction: &[u8]) -> Result<Self> {
        let mut input = raw_transaction;
        let envelope = TxEnvelope::decode_2718(&mut input)
            .context("Failed to decode Ethereum transaction envelope")?;
        ensure!(
            input.is_empty(),
            "Trailing bytes after Ethereum transaction"
        );
        ensure!(
            envelope.is_replay_protected(),
            "Unprotected legacy Ethereum transactions are not supported"
        );
        ensure!(
            envelope.ty() <= 2,
            "Blob and EIP-7702 transactions are not supported"
        );
        let signer = envelope
            .recover_signer()
            .context("Failed to recover Ethereum transaction signer")?;
        Ok(Self { envelope, signer })
    }

    pub fn validate_chain_id(&self, expected_chain_id: u64) -> Result<()> {
        ensure!(
            self.envelope
                .chain_id()
                .is_some_and(|chain_id| chain_id == expected_chain_id),
            "Ethereum transaction chain ID does not match the Aptos chain ID"
        );
        Ok(())
    }

    pub fn nonce(&self) -> u64 {
        self.envelope.nonce()
    }

    pub fn gas_limit(&self) -> u64 {
        self.envelope.gas_limit()
    }

    pub fn max_fee_per_gas(&self) -> u128 {
        self.envelope.max_fee_per_gas()
    }

    pub fn effective_gas_price(&self) -> u128 {
        self.envelope
            .max_priority_fee_per_gas()
            .unwrap_or_else(|| self.envelope.max_fee_per_gas())
            .min(self.envelope.max_fee_per_gas())
    }

    pub fn transaction_hash(&self) -> String {
        format!("{:#x}", self.envelope.tx_hash())
    }

    pub fn signer_bytes(&self) -> [u8; 20] {
        let mut bytes = [0; 20];
        bytes.copy_from_slice(self.signer.as_slice());
        bytes
    }

    pub fn wei_to_octas(wei: u128) -> Result<u64> {
        ensure!(
            wei % Self::WEI_PER_OCTA == 0,
            "Ethereum amount is not an integral number of octas"
        );
        u64::try_from(wei / Self::WEI_PER_OCTA)
            .context("Ethereum amount exceeds the Aptos coin range")
    }

    pub fn aptos_sender(&self) -> AccountAddress {
        Self::aptos_address_from_signer(self.signer)
    }

    pub fn aptos_address_from_signer(signer: Address) -> AccountAddress {
        let mut bytes = [0u8; AccountAddress::LENGTH];
        bytes[AccountAddress::LENGTH - 20..].copy_from_slice(signer.as_slice());
        AccountAddress::new(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wei_conversion_requires_whole_octas() {
        assert_eq!(
            SignedEvmTransaction::wei_to_octas(10_000_000_000).unwrap(),
            1
        );
        assert!(SignedEvmTransaction::wei_to_octas(1).is_err());
        assert!(SignedEvmTransaction::wei_to_octas(
            (u64::MAX as u128 + 1) * SignedEvmTransaction::WEI_PER_OCTA
        )
        .is_err());
    }

    #[test]
    fn evm_address_maps_to_low_20_aptos_bytes() {
        let signer = Address::from([0xABu8; 20]);
        let aptos_address = SignedEvmTransaction::aptos_address_from_signer(signer);
        assert!(aptos_address.as_ref()[..12].iter().all(|byte| *byte == 0));
        assert_eq!(&aptos_address.as_ref()[12..], signer.as_slice());
    }
}
