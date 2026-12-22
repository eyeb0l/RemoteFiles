import CCryptoBoringSSL
import CCitadelBcrypt
import Foundation
import Crypto

// Because we don't want to bundle our own SHA512 implementation with BCrypt, we're providing it to the C library
enum _SHA512 {
    static let didInit: Bool = {
        citadel_set_crypto_hash_sha512 { output, input, inputLength in
            // RemoteFiles: EVP_Digest leaves its state, which buffers the passphrase, on the stack. A
            // context on the heap is wiped when freed.
            let context = CCryptoBoringSSL_EVP_MD_CTX_new()
            defer { CCryptoBoringSSL_EVP_MD_CTX_free(context) }
            guard CCryptoBoringSSL_EVP_DigestInit_ex(context, CCryptoBoringSSL_EVP_sha512(), nil) == 1,
                  CCryptoBoringSSL_EVP_DigestUpdate(context, input, Int(inputLength)) == 1,
                  CCryptoBoringSSL_EVP_DigestFinal_ex(context, output, nil) == 1 else {
                fatalError("Internal library error")
            }
        }
        return true
    }()
}
