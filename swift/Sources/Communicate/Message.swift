import CoreTransferable
import Foundation
import UniformTypeIdentifiers

/// A piece of content sent between two communicators.
///
/// Every message carries a ``contentType`` so the receiver knows what ``content`` holds, an
/// optional ``name`` such as a file name, and free-form ``metadata``.
public struct Message: Sendable, Hashable {
    /// What kind of data ``content`` holds.
    public var contentType: UTType
    /// The message's bytes.
    public var content: Data
    /// A name for the content, such as the file name of a file. A device can send any text as the
    /// name, so use ``fileName`` to save a file.
    public var name: String?
    /// Extra key-value pairs for the app to use.
    public var metadata: [String: String]

    /// Creates a message. The static helpers, such as ``text(_:)`` and ``file(at:)``, set the
    /// content type for you.
    public init(contentType: UTType, content: Data, name: String? = nil, metadata: [String: String] = [:]) {
        self.contentType = contentType
        self.content = content
        self.name = name
        self.metadata = metadata
    }
}

// MARK: - Creating messages

extension Message {
    /// A message that holds UTF-8 text.
    public static func text(_ string: String) -> Message {
        Message(contentType: .utf8PlainText, content: Data(string.utf8))
    }

    /// A message that holds a value encoded as JSON.
    public static func json<Value: Encodable>(_ value: Value, encoder: JSONEncoder = JSONEncoder()) throws -> Message {
        Message(contentType: .json, content: try encoder.encode(value))
    }

    /// A message that holds encoded image data.
    ///
    /// - Parameters:
    ///   - data: The encoded image, such as the bytes of a PNG file.
    ///   - contentType: The image format of `data`. Defaults to PNG.
    ///   - name: A name for the image, such as its file name.
    public static func image(_ data: Data, contentType: UTType = .png, name: String? = nil) -> Message {
        Message(contentType: contentType, content: data, name: name)
    }

    /// A message that holds the contents of a file. The content type comes from the file
    /// extension, and the name from the last path component.
    public static func file(at url: URL) throws -> Message {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let type = UTType(filenameExtension: url.pathExtension) ?? .data
        return Message(contentType: type, content: data, name: url.lastPathComponent)
    }

    /// A message that holds bytes of no particular type.
    public static func data(_ data: Data, name: String? = nil) -> Message {
        Message(contentType: .data, content: data, name: name)
    }

    /// A message that holds any `Transferable` value, exported as `contentType`.
    public static func transferable<Value: Transferable>(
        _ value: Value,
        as contentType: UTType,
        name: String? = nil
    ) async throws -> Message {
        Message(contentType: contentType, content: try await value.exported(as: contentType), name: name)
    }
}

// MARK: - Reading messages

extension Message {
    /// The content as text, or `nil` if the content type is not text or the bytes are not UTF-8.
    ///
    /// Types that conform to `public.text` include plain text, JSON, HTML and source code. Text files
    /// count as text too, so check ``name`` first if your app treats files differently.
    public var text: String? {
        guard contentType.conforms(to: .text) else { return nil }
        return String(data: content, encoding: .utf8)
    }

    /// ``name`` without folders or characters that file names can't have, or `nil` if nothing is left.
    ///
    /// It can't lead out of the folder you save to, but a file with the same name may be there already.
    public var fileName: String? {
        // Scalars and not characters, because "\r\n" is one character, and so is "/" with an accent.
        let last = (name ?? "").unicodeScalars.split(omittingEmptySubsequences: false) { $0 == "/" || $0 == "\\" }.last ?? []
        var allowed = String.UnicodeScalarView()
        for scalar in last {
            let isForbidden = scalar.properties.generalCategory == .control || "<>:\"|?*".unicodeScalars.contains(scalar)
            allowed.append(isForbidden ? "-" : scalar)
        }
        var result = String(allowed).trimmingCharacters(in: .whitespacesAndNewlines)
        while result.last == "." || result.last == " " { result.removeLast() }
        guard !result.isEmpty else { return nil }
        // Windows opens a device instead of a file for these names, whatever their extension.
        let isReserved = result.wholeMatch(of: /(?i)(con|prn|aux|nul|com[0-9]|lpt[0-9])(\..*)?/) != nil
        return isReserved ? "_\(result)" : result
    }

    /// Whether the content is an image.
    public var isImage: Bool {
        contentType.conforms(to: .image)
    }

    /// Whether the content is sound without a picture.
    public var isAudio: Bool {
        contentType.conforms(to: .audio)
    }

    /// Whether the content is a video.
    public var isVideo: Bool {
        contentType.conforms(to: .movie)
    }

    /// Decodes the content as JSON.
    public func decode<Value: Decodable>(_ type: Value.Type = Value.self, decoder: JSONDecoder = JSONDecoder()) throws -> Value {
        try decoder.decode(type, from: content)
    }

    /// Imports the content as any `Transferable` value that accepts the content type.
    public func value<Value: Transferable>(as type: Value.Type = Value.self) async throws -> Value {
        try await Value(importing: content, contentType: contentType)
    }
}

extension Message: CustomStringConvertible {
    /// The content type, size, name and metadata, for logging.
    public var description: String {
        var parts = [contentType.identifier, "\(content.count) bytes"]
        if let name { parts.append("name: \(name)") }
        return "Message(\(parts.joined(separator: ", ")))"
    }
}
