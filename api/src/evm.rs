use crate::context::Context;
use aptos_types::transaction::{
    evm_transaction::SignedEvmTransaction, RawTransaction, SignedTransaction, TransactionPayload,
};
use poem::{
    handler,
    web::{Data, Json},
};
use serde_json::{json, Value};

#[handler]
pub async fn json_rpc(context: Data<&Context>, Json(request): Json<Value>) -> Json<Value> {
    let id = request.get("id").cloned().unwrap_or(Value::Null);
    let Some(method) = request.get("method").and_then(Value::as_str) else {
        return error_response(id, -32600, "Invalid JSON-RPC request");
    };

    match method {
        "eth_chainId" => Json(json!({
            "jsonrpc": "2.0",
            "id": id,
            "result": format!("0x{:x}", context.0.chain_id().id()),
        })),
        "eth_sendRawTransaction" => match submit_raw_transaction(context.0, &request).await {
            Ok(transaction_hash) => Json(json!({
                "jsonrpc": "2.0",
                "id": id,
                "result": transaction_hash,
            })),
            Err(error) => error_response(id, -32000, &error.to_string()),
        },
        _ => error_response(id, -32601, "Method not found"),
    }
}

async fn submit_raw_transaction(context: &Context, request: &Value) -> anyhow::Result<String> {
    let raw_hex = request
        .get("params")
        .and_then(Value::as_array)
        .and_then(|params| params.first())
        .and_then(Value::as_str)
        .ok_or_else(|| anyhow::anyhow!("eth_sendRawTransaction requires a hex transaction"))?;
    let raw_bytes = hex::decode(raw_hex.strip_prefix("0x").unwrap_or(raw_hex))?;
    let evm_transaction = SignedEvmTransaction::decode(&raw_bytes)?;
    let chain_id = context.chain_id();
    evm_transaction.validate_chain_id(chain_id.id() as u64)?;
    anyhow::ensure!(
        evm_transaction.gas_limit() > 0,
        "Ethereum transaction gas limit must be positive"
    );

    let aptos_gas_limit = evm_transaction.gas_limit();
    let aptos_gas_price =
        SignedEvmTransaction::wei_to_octas(evm_transaction.effective_gas_price())?;
    let latest_ledger_info = context.get_latest_ledger_info_wrapped()?;
    let expiration_timestamp_secs = latest_ledger_info
        .timestamp_usecs()
        .checked_div(1_000_000)
        .and_then(|timestamp| timestamp.checked_add(60))
        .ok_or_else(|| anyhow::anyhow!("Transaction expiration timestamp overflow"))?;

    let transaction_hash = evm_transaction.transaction_hash();
    let raw_transaction = RawTransaction::new(
        evm_transaction.aptos_sender(),
        evm_transaction.nonce(),
        TransactionPayload::EvmTransaction(raw_bytes),
        aptos_gas_limit,
        aptos_gas_price,
        expiration_timestamp_secs,
        chain_id,
    );
    let signed_transaction =
        SignedTransaction::new_evm_transaction(raw_transaction, evm_transaction.signer_bytes());
    context.submit_transaction(signed_transaction).await?;

    Ok(transaction_hash)
}

fn error_response(id: Value, code: i64, message: &str) -> Json<Value> {
    Json(json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {
            "code": code,
            "message": message,
        },
    }))
}
