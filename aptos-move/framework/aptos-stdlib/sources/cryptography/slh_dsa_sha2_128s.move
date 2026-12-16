/// This module implements public keys and signature verification for the SLH-DSA-SHA2-128s
/// post-quantum signature scheme (FIPS 205).

module aptos_std::slh_dsa_sha2_128s {
    use aptos_std::type_info::{Self, TypeInfo};
    use std::bcs;

    /// An error occurred while deserializing, for example due to wrong input size.
    const E_DESERIALIZE: u64 = 1;

    /// The size of a serialized SLH-DSA-SHA2-128s public key, in bytes.
    const PUBLIC_KEY_NUM_BYTES: u64 = 32;

    /// The size of a serialized SLH-DSA-SHA2-128s signature, in bytes.
    const SIGNATURE_NUM_BYTES: u64 = 7856;

    /// An SLH-DSA-SHA2-128s public key. There is no validation beyond the length check: any 32 bytes are a valid
    /// public key.
    struct PublicKey has copy, drop, store {
        bytes: vector<u8>
    }

    /// An SLH-DSA signature.
    struct Signature has copy, drop, store {
        bytes: vector<u8>
    }

    /// A BCS-serializable message used for typed signature verification.
    struct SignedMessage<MessageType> has drop {
        type_info: TypeInfo,
        inner: MessageType,
    }

    /// Parses the input 32 bytes as an SLH-DSA-SHA2-128s public key.
    public fun new_public_key_from_bytes(bytes: vector<u8>): PublicKey {
        assert!(bytes.length() == PUBLIC_KEY_NUM_BYTES, std::error::invalid_argument(E_DESERIALIZE));
        PublicKey { bytes }
    }

    /// Serializes a PublicKey struct to 32 bytes.
    public fun public_key_to_bytes(pk: &PublicKey): vector<u8> {
        pk.bytes
    }

    /// Parses bytes as an SLH-DSA-SHA2-128s signature.
    public fun new_signature_from_bytes(bytes: vector<u8>): Signature {
        assert!(bytes.length() == SIGNATURE_NUM_BYTES, std::error::invalid_argument(E_DESERIALIZE));
        Signature { bytes }
    }

    /// Serializes a signature to bytes.
    public fun signature_to_bytes(signature: &Signature): vector<u8> {
        signature.bytes
    }

    /// Verifies an SLH-DSA signature over an arbitrary byte message.
    public fun signature_verify_strict(
        signature: &Signature,
        public_key: &PublicKey,
        message: vector<u8>,
    ): bool {
        signature_verify_strict_internal(signature.bytes, public_key.bytes, message)
    }

    /// Verifies a signature over the typed, BCS-encoded message.
    public fun signature_verify_strict_t<T: drop>(
        signature: &Signature,
        public_key: &PublicKey,
        data: T,
    ): bool {
        let encoded = SignedMessage {
            type_info: type_info::type_of<T>(),
            inner: data,
        };
        signature_verify_strict_internal(signature.bytes, public_key.bytes, bcs::to_bytes(&encoded))
    }

    native fun signature_verify_strict_internal(
        signature: vector<u8>,
        public_key: vector<u8>,
        message: vector<u8>,
    ): bool;

    #[test_only]
    public fun generate_keys(): (vector<u8>, PublicKey) {
        let (secret_key, public_key) = generate_keys_internal();
        (secret_key, PublicKey { bytes: public_key })
    }

    #[test_only]
    public fun sign_struct<T: drop>(secret_key: &vector<u8>, data: T): Signature {
        let encoded = SignedMessage {
            type_info: type_info::type_of<T>(),
            inner: data,
        };
        Signature {
            bytes: sign_internal(*secret_key, bcs::to_bytes(&encoded)),
        }
    }

    #[test_only]
    native fun generate_keys_internal(): (vector<u8>, vector<u8>);

    #[test_only]
    native fun sign_internal(secret_key: vector<u8>, message: vector<u8>): vector<u8>;

    #[test_only]
    struct TestMessage has copy, drop {
        value: u64,
    }

    #[test]
    fun test_signature_verification() {
        let (secret_key, public_key) = generate_keys();
        let message = TestMessage { value: 7 };
        let signature = sign_struct(&secret_key, copy message);
        assert!(signature_verify_strict_t(&signature, &public_key, copy message), 0);
        assert!(!signature_verify_strict_t(
            &signature,
            &public_key,
            TestMessage { value: 8 },
        ), 1);
    }
}
