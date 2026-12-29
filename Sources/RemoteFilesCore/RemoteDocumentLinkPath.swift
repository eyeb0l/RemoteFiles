import Foundation

/// User-initiated document navigation has a wider boundary than automatic image resources.
/// All inputs except the reference are server-canonical paths. The transport must canonicalize
/// and recheck the resolved target before returning an entry or opening bytes.
public enum RemoteDocumentLinkPath {
    public static func resolve(_ reference: String, relativeTo documentPath: String,
                               connectionRoot: String) throws -> String {
        guard canonicalAbsolute(connectionRoot), canonicalAbsolute(documentPath),
              documentPath != connectionRoot,
              RemoteResourcePath.contains(documentPath, in: connectionRoot) else {
            throw RemoteDocumentLinkError.outsideConnection
        }
        guard let components = URLComponents(string: reference), components.scheme == nil,
              components.host == nil, components.user == nil, components.password == nil,
              components.fragment == nil, // Readers take a heading off first and go to it themselves.
              !RemotePath.startsWithDoubledSeparator(reference),
              let decoded = components.percentEncodedPath.removingPercentEncoding,
              !RemotePath.isAbsolute(decoded), !RemotePath.hasBackslash(decoded),
              !RemotePath.hasControlCharacter(decoded) else {
            throw RemoteDocumentLinkError.invalidReference
        }
        guard components.query == nil else { throw RemoteDocumentLinkError.queryUnsupported }
        guard !decoded.isEmpty, !RemotePath.endsWithSeparator(decoded) else { throw RemoteDocumentLinkError.invalidReference }
        // Names are split by bytes, so no ".." hides beside a combining mark and goes to the server unresolved.
        let rootParts = RemotePath.components(of: connectionRoot)
        var parts = RemotePath.components(of: documentPath).dropLast().map(String.init)
        for component in RemotePath.components(of: decoded) {
            if RemotePath.isCurrentName(component) { continue }
            if RemotePath.isParentName(component) {
                guard parts.count > rootParts.count else { throw RemoteDocumentLinkError.outsideConnection }
                parts.removeLast()
            } else { parts.append(String(component)) }
        }
        let target = "/" + parts.joined(separator: "/")
        guard !target.utf8.elementsEqual(connectionRoot.utf8), RemoteResourcePath.contains(target, in: connectionRoot) else {
            throw RemoteDocumentLinkError.outsideConnection
        }
        guard DocumentPolicy.kind(filename: RemotePath.name(of: target)) != .unsupported else {
            throw RemoteDocumentLinkError.unsupportedFile
        }
        return target
    }

    /// The server's own paths, where a backslash is a byte of a name. The reference, written by whoever wrote
    /// the document, still may not hold one: a server that takes it as a separator would see names the
    /// resolution above never checked.
    private static func canonicalAbsolute(_ path: String) -> Bool {
        guard RemotePath.isAbsolute(path), !RemotePath.startsWithDoubledSeparator(path),
              !RemotePath.hasControlCharacter(path) else { return false }
        return !RemotePath.components(of: path).contains(where: RemotePath.isDotName)
    }
}

/// What a relative link in a document points to.
public enum DocumentLinkTarget: Equatable, Sendable {
    /// A heading in the same document.
    case heading(String)
    case file(reference: String, fragment: String?)

    /// Nil for a link that isn't relative, which other rules handle.
    public init?(_ url: URL) throws {
        guard var components = URLComponents(string: url.absoluteString), components.scheme == nil, components.host == nil else { return nil }
        guard components.query == nil else { throw RemoteDocumentLinkError.queryUnsupported }
        let fragment = components.fragment
        if components.percentEncodedPath.isEmpty, let fragment { self = .heading(fragment); return }
        components.fragment = nil
        guard let reference = components.string else { return nil }
        self = .file(reference: reference, fragment: fragment)
    }
}

public enum RemoteDocumentLinkError: LocalizedError, Equatable, Sendable {
    case outsideConnection, invalidReference, queryUnsupported, unsupportedFile, headingNeedsMarkdown
    public var errorDescription: String? {
        switch self {
        case .outsideConnection:
            return "This link leaves the connection’s starting folder. Open the file from its folder instead."
        case .invalidReference:
            return "This link isn’t a relative file path. Open the file from its folder instead."
        case .queryUnsupported:
            return "File links with a query aren’t supported. Use a relative file path without the ? query."
        case .unsupportedFile:
            return "This link isn’t a supported document, image, or PDF. Open its folder to inspect the file."
        case .headingNeedsMarkdown:
            return "Heading links require a Markdown document. Open the file using a link without the # heading fragment."
        }
    }
}
