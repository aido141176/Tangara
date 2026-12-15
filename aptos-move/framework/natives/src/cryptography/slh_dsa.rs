// Copyright (c) Aptos Foundation
// Licensed pursuant to the Innovation-Enabling Source Code License, available at https://github.com/aptos-labs/aptos-core/blob/main/LICENSE

#[cfg(feature = "testing")]
use aptos_crypto::test_utils::KeyPair;
#[cfg(feature = "testing")]
use aptos_crypto::traits::{SigningKey as _, Uniform as _};
use aptos_crypto::{slh_dsa_sha2_128s, traits::Signature as _};
use aptos_gas_schedule::gas_params::natives::aptos_framework::*;
#[cfg(feature = "testing")]
use aptos_native_interface::SafeNativeError;
use aptos_native_interface::{
    safely_pop_arg, RawSafeNative, SafeNativeBuilder, SafeNativeContext, SafeNativeResult,
};
use move_core_types::gas_algebra::{
    InternalGas, InternalGasPerArg, InternalGasPerByte, NumArgs, NumBytes,
};
use move_vm_runtime::native_functions::NativeFunction;
use move_vm_types::{loaded_data::runtime_types::Type, values::Value};
#[cfg(feature = "testing")]
use rand::rngs::OsRng;
use smallvec::{smallvec, SmallVec};
use std::{collections::VecDeque, convert::TryFrom};

fn native_signature_verify_strict(
    context: &mut SafeNativeContext,
    _ty_args: &[Type],
    mut arguments: VecDeque<Value>,
) -> SafeNativeResult<SmallVec<[Value; 1]>> {
    debug_assert!(_ty_args.is_empty());
    debug_assert!(arguments.len() == 3);

    let message = safely_pop_arg!(arguments, Vec<u8>);
    let public_key_bytes = safely_pop_arg!(arguments, Vec<u8>);
    let signature_bytes = safely_pop_arg!(arguments, Vec<u8>);

    context.charge(SLH_DSA_VERIFY_BASE)?;

    context.charge(SLH_DSA_VERIFY_PER_PUBKEY_DESERIALIZE * NumArgs::one())?;
    let public_key = match slh_dsa_sha2_128s::PublicKey::try_from(public_key_bytes.as_slice()) {
        Ok(public_key) => public_key,
        Err(_) => return Ok(smallvec![Value::bool(false)]),
    };

    context
        .charge(SLH_DSA_VERIFY_PER_SIG_DESERIALIZE * NumBytes::new(signature_bytes.len() as u64))?;
    let signature = match slh_dsa_sha2_128s::Signature::try_from(signature_bytes.as_slice()) {
        Ok(signature) => signature,
        Err(_) => return Ok(smallvec![Value::bool(false)]),
    };
    context.charge(
        SLH_DSA_VERIFY_PER_SIG * NumArgs::one()
            + SLH_DSA_VERIFY_PER_MSG_BYTE * NumBytes::new(message.len() as u64),
    )?;

    Ok(smallvec![Value::bool(
        signature
            .verify_arbitrary_msg(message.as_slice(), &public_key)
            .is_ok(),
    )])
}

#[derive(Debug, Clone)]
pub struct GasParameters {
    pub base: InternalGas,
    pub per_pubkey_deserialize: InternalGasPerArg,
    pub per_sig_deserialize: InternalGasPerByte,
    pub per_sig: InternalGasPerArg,
    pub per_msg_byte: InternalGasPerByte,
}

pub fn make_all(
    builder: &SafeNativeBuilder,
) -> impl Iterator<Item = (String, NativeFunction)> + '_ {
    let natives = vec![(
        "signature_verify_strict_internal",
        native_signature_verify_strict as RawSafeNative,
    )];

    #[cfg(feature = "testing")]
    let natives = {
        let mut natives = natives;
        natives.extend([
            (
                "generate_keys_internal",
                native_test_only_generate_keys_internal as RawSafeNative,
            ),
            ("sign_internal", native_test_only_sign_internal),
        ]);
        natives
    };

    builder.make_named_natives(natives)
}

#[cfg(feature = "testing")]
fn native_test_only_generate_keys_internal(
    _context: &mut SafeNativeContext,
    _ty_args: &[Type],
    _arguments: VecDeque<Value>,
) -> SafeNativeResult<SmallVec<[Value; 1]>> {
    let key_pair = KeyPair::<slh_dsa_sha2_128s::PrivateKey, slh_dsa_sha2_128s::PublicKey>::generate(
        &mut OsRng,
    );
    Ok(smallvec![
        Value::vector_u8(key_pair.private_key.to_bytes()),
        Value::vector_u8(key_pair.public_key.to_bytes())
    ])
}

#[cfg(feature = "testing")]
fn native_test_only_sign_internal(
    _context: &mut SafeNativeContext,
    _ty_args: &[Type],
    mut arguments: VecDeque<Value>,
) -> SafeNativeResult<SmallVec<[Value; 1]>> {
    let message = safely_pop_arg!(arguments, Vec<u8>);
    let secret_key_bytes = safely_pop_arg!(arguments, Vec<u8>);
    let secret_key =
        slh_dsa_sha2_128s::PrivateKey::try_from(secret_key_bytes.as_slice()).map_err(|_| {
            SafeNativeError::abort_with_message(0x0A_0001, "SLH-DSA sign computation failed")
        })?;
    let signature = secret_key.sign_arbitrary_message(message.as_slice());
    Ok(smallvec![Value::vector_u8(signature.to_bytes())])
}
