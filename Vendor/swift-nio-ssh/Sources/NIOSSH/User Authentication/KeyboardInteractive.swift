import Foundation
import NIOCore

/// One RFC 4256 round. Bound the entire exchange per packet, including echoed
/// fields, before allocating arrays or asking an application to display text.
public struct NIOSSHKeyboardChallenge: Equatable, Sendable {
    public struct Prompt: Equatable, Sendable {
        public let text: String
        public let echo: Bool

        public init(_ text: String, echo: Bool) {
            self.text = text
            self.echo = echo
        }
    }

    public let name: String
    public let instruction: String
    public let language: String
    public let prompts: [Prompt]

    public init(name: String, instruction: String, language: String = "", prompts: [Prompt]) {
        self.name = name
        self.instruction = instruction
        self.language = language
        self.prompts = prompts
    }

    static let maxFields = 8
    static let maxBytes = 2048

    var isValid: Bool {
        prompts.count <= Self.maxFields && [name, instruction, language].allSatisfy { $0.utf8.count <= Self.maxBytes }
            && prompts.allSatisfy { $0.text.utf8.count <= Self.maxBytes }
    }
}

struct KeyboardResponses: Equatable, CustomStringConvertible {
    let values: [String]
    var description: String { "<redacted SSH responses>" }
}

// Protocol errors can include an unexpected packet's description.
extension SSHMessage.UserAuthRequestMessage: CustomStringConvertible {
    var description: String { "<redacted SSH authentication request>" }
}

extension ByteBuffer {
    mutating func readKeyboardText() throws -> String {
        guard let count = readInteger(as: UInt32.self), count <= NIOSSHKeyboardChallenge.maxBytes,
              let data = readSlice(length: Int(count)),
              let text = String(bytes: data.readableBytesView, encoding: .utf8) else {
            throw NIOSSHError.invalidPacketFormat
        }
        return text
    }

    private mutating func readKeyboardCount() throws -> Int {
        guard let count = readInteger(as: UInt32.self), count <= NIOSSHKeyboardChallenge.maxFields else {
            throw NIOSSHError.invalidPacketFormat
        }
        return Int(count)
    }

    mutating func readKeyboardChallenge() throws -> NIOSSHKeyboardChallenge {
        let name = try readKeyboardText()
        let instruction = try readKeyboardText()
        let language = try readKeyboardText()
        let count = try readKeyboardCount()
        var prompts = [NIOSSHKeyboardChallenge.Prompt]()
        for _ in 0..<count {
            let text = try readKeyboardText()
            guard let echo = readSSHBoolean() else { throw NIOSSHError.invalidPacketFormat }
            prompts.append(.init(text, echo: echo))
        }
        return .init(name: name, instruction: instruction, language: language, prompts: prompts)
    }

    mutating func readKeyboardResponses() throws -> KeyboardResponses {
        let count = try readKeyboardCount()
        return try KeyboardResponses(values: (0..<count).map { _ in try readKeyboardText() })
    }

    mutating func writeKeyboardChallenge(_ challenge: NIOSSHKeyboardChallenge) -> Int {
        let start = writerIndex
        writeInteger(UInt8(60))
        writeSSHString(challenge.name.utf8)
        writeSSHString(challenge.instruction.utf8)
        writeSSHString(challenge.language.utf8)
        writeInteger(UInt32(challenge.prompts.count))
        for prompt in challenge.prompts {
            writeSSHString(prompt.text.utf8)
            writeSSHBoolean(prompt.echo)
        }
        return writerIndex - start
    }

    mutating func writeKeyboardResponses(_ responses: KeyboardResponses) -> Int {
        let start = writerIndex
        writeInteger(UInt8(61))
        writeInteger(UInt32(responses.values.count))
        for response in responses.values { writeSSHString(response.utf8) }
        return writerIndex - start
    }
}
