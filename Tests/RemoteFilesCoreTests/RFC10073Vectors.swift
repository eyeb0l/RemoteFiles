import Foundation

/// Published test vectors from RFC 10073, Appendix E ("Test Vectors"), for `id-ML-DSA-44` and
/// `id-MLDSA44-Ed25519-SHA512`: the two the `ssh-mldsa44-ed25519` identity rests on. The `sk` values are
/// the RFC's own published test seeds, public by definition and used for nothing else. Copied unchanged
/// from the RFC text (https://www.rfc-editor.org/rfc/rfc10073.txt), with its line wrapping removed.
enum RFC10073Vectors {
    /// "The quick brown fox jumps over the lazy dog."
    static let message = Data("The quick brown fox jumps over the lazy dog.".utf8)
    /// The context of every `signatureWithContext`.
    static let context = Array("The lethargic, colorless dog sat beneath the energetic, stationary fox.".utf8)

    struct Vector {
        let publicKey: Data
        /// ML-DSA-44: its 32-byte seed. Composite: the ML-DSA-44 seed, then the Ed25519 seed.
        let seed: Data
        /// Over `message` with an empty context.
        let signature: Data
        /// Over `message` with `context`.
        let signatureWithContext: Data
    }

    private static func decode(_ parts: [String]) -> Data { Data(base64Encoded: parts.joined())! }

    /// `id-ML-DSA-44`.
    static let mldsa44 = Vector(
        publicKey: decode([
            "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",
            "XqmfEFAEHq7mbgxMtv+auA=="
        ]),
        seed: decode([
            "HAhWcYP1/1xeu2cmwHGCWrGMgF/TTzR4yppE/s8z6Y4="
        ]),
        signature: decode([
            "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"
        ]),
        signatureWithContext: decode([
            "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"
        ])
    )

    /// `id-MLDSA44-Ed25519-SHA512`.
    static let composite = Vector(
        publicKey: decode([
            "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"
        ]),
        seed: decode([
            "AdjfWRUtikTjmiXmd17xigBEsg5YwsQ0asN8J9FSF2xb6mwkVGF7+0hHnrixO3EamBFrc/fsrDD68d2bT6F9aA=="
        ]),
        signature: decode([
            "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"
        ]),
        signatureWithContext: decode([
            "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"
        ])
    )

}
