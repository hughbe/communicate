import Communicate
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

extension Message {
    /// A message that holds a photo or video that the user picked, in its original format and with
    /// its file name.
    ///
    /// ```swift
    /// PhotosPicker("Send a Photo", selection: $item, matching: .any(of: [.images, .videos]))
    ///     .onChange(of: item) {
    ///         Task { if let item { await session.send(try await .picked(item)) } }
    ///     }
    /// ```
    ///
    /// - Throws: `CocoaError` if the item isn't a photo or video, or the error from loading it, for
    ///   example because it is in iCloud and this device is offline.
    public static func picked(_ item: PhotosPickerItem) async throws -> Message {
        guard let media = try await item.loadTransferable(type: PickedMedia.self) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        return media.message
    }
}

/// Loads a photo or video as a file.
///
/// It asks for the types by name. The photo picker on a Mac doesn't provide items as plain `Data`.
struct PickedMedia: Transferable {
    let message: Message

    init(file: ReceivedTransferredFile) throws {
        // The file is deleted when this returns. A copy that is deleted while it is mapped into
        // memory stays readable, and a long video doesn't have to fit in memory.
        let copy = URL.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appendingPathExtension(file.file.pathExtension)
        try FileManager.default.copyItem(at: file.file, to: copy)
        defer { try? FileManager.default.removeItem(at: copy) }
        let contents = try Message.file(at: copy)
        message = Message(contentType: contents.contentType, content: contents.content, name: file.file.lastPathComponent)
    }

    static var transferRepresentation: some TransferRepresentation {
        // Images come first, so that a Live Photo is sent as a photo.
        FileRepresentation(importedContentType: .image) { try PickedMedia(file: $0) }
        FileRepresentation(importedContentType: .movie) { try PickedMedia(file: $0) }
    }
}
