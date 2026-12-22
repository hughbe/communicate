import AVKit
import Communicate
import SwiftUI

/// Plays the sound in a message.
struct AudioMessageView: View {
    let message: Message
    @State private var playback: AudioPlayback?

    var body: some View {
        Group {
            if let playback, playback.duration > 0 {
                HStack(spacing: 10) {
                    Button(playback.isPlaying ? "Pause" : "Play", systemImage: playback.isPlaying ? "pause.circle.fill" : "play.circle.fill") {
                        playback.isPlaying ? playback.pause() : playback.play()
                    }
                    .labelStyle(.iconOnly)
                    .font(.title)
                    .buttonStyle(.plain)
                    ProgressView(value: min(playback.position, playback.duration), total: playback.duration)
                        .frame(width: 120)
                        .accessibilityHidden(true)
                    Text(Duration.seconds(playback.isPlaying ? playback.position : playback.duration), format: .time(pattern: .minuteSecond))
                        .font(.callout.monospacedDigit())
                }
            } else {
                FileLabel(message: message, systemImage: "waveform")
            }
        }
        .task { if playback == nil { playback = AudioPlayback(message) } }
        .onDisappear { playback?.pause() }
    }
}

/// Shows a picture from the video in a message, and plays it when the user chooses it.
///
/// The player opens on its own. Inside another view it takes a lot of memory for each video, and on
/// an iPhone it removes the title from the navigation bar.
struct VideoMessageView: View {
    let message: Message
    @State private var file: VideoFile?
    @State private var isPlaying = false

    var body: some View {
        Group {
            if let file, let picture = file.picture {
                Button { isPlaying = true } label: {
                    Image(picture, scale: 1, label: Text(message.name ?? "Video"))
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 260, maxHeight: 200)
                        .overlay {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 44))
                                .symbolRenderingMode(.palette)
                                .foregroundStyle(.white, .black.opacity(0.5))
                        }
                        .clipShape(.rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Play \(message.name ?? "Video")")
                .sheet(isPresented: $isPlaying) { VideoPlayerSheet(url: file.url) }
            } else {
                FileLabel(message: message, systemImage: "video")
            }
        }
        .task { if file == nil { file = await VideoFile(message) } }
    }
}

private struct VideoPlayerSheet: View {
    let url: URL
    @State private var player: AVPlayer?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 420)
        #endif
        .onAppear {
            useSpeakerInSilentMode()
            player = AVPlayer(url: url)
            player?.play()
        }
        .onDisappear { player?.pause() }
    }
}

@Observable
@MainActor
final class AudioPlayback {
    private(set) var isPlaying = false
    private(set) var position: TimeInterval = 0
    let duration: TimeInterval
    private let player: AVAudioPlayer

    /// Returns `nil` if the system can't play the content.
    init?(_ message: Message) {
        guard let player = try? AVAudioPlayer(data: message.content, fileTypeHint: message.contentType.identifier) else { return nil }
        self.player = player
        duration = player.duration
    }

    func play() {
        useSpeakerInSilentMode()
        guard player.play() else { return }
        isPlaying = true
        Task {
            while isPlaying, player.isPlaying {
                position = player.currentTime
                try? await Task.sleep(for: .milliseconds(100))
            }
            // It reached the end, unless `pause` set this already.
            if isPlaying { position = 0 }
            isPlaying = false
        }
    }

    func pause() {
        player.pause()
        isPlaying = false
    }
}

/// A video written to a temporary file, because a player can't read one from memory.
@MainActor
final class VideoFile {
    let url: URL
    /// The first picture, or `nil` if the system can't play the video.
    let picture: CGImage?

    init?(_ message: Message) async {
        let url = URL.temporaryDirectory
            .appending(path: UUID().uuidString)
            .appendingPathExtension(for: message.contentType)
        guard await Self.write(message.content, to: url) else { return nil }
        self.url = url
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        // Videos from a phone that was held upright are stored sideways.
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 800, height: 800)
        picture = try? await generator.image(at: .zero).image
    }

    @concurrent private static func write(_ content: Data, to url: URL) async -> Bool {
        (try? content.write(to: url)) != nil
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

/// Lets sound play on an iPhone whose silent mode is on, as it does in other apps when the user
/// presses play.
@MainActor
private func useSpeakerInSilentMode() {
    #if !os(macOS)
    try? AVAudioSession.sharedInstance().setCategory(.playback)
    #endif
}

/// The name and size of a message's content.
struct FileLabel: View {
    let message: Message
    let systemImage: String

    var body: some View {
        Label {
            Text(message.name ?? message.contentType.localizedDescription ?? "Data")
            Text(Int64(message.content.count), format: .byteCount(style: .file))
                .foregroundStyle(.secondary)
        } icon: {
            Image(systemName: systemImage)
        }
    }
}
