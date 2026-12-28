import AppKit
import ImageIO
import SwiftUI
import AgentPetCore

/// Extensible visual source allowing users to swap built-in pixel buddies for custom GIFs or sprite sheets.
enum CharacterVisualSource {
    case proceduralPixel(AgentTheme)
    case animatedGIF(URL)
    case staticImage(URL)
}

/// Resolves optional user-supplied custom sprites from `~/.config/agentpet/sprites/`.
/// Lookup order:
///   1. `~/.config/agentpet/sprites/<providerId>/<state>.gif` (or `.png`)
///   2. `~/.config/agentpet/sprites/<providerId>.gif` (or `.png`)
///   3. Fallback to built-in procedural pixel buddy.
enum CustomSpriteLoader {
    static var defaultSpritesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("agentpet", isDirectory: true)
            .appendingPathComponent("sprites", isDirectory: true)
    }

    static func resolveSource(providerId: String, state: AgentState, theme: AgentTheme) -> CharacterVisualSource {
        let root = defaultSpritesDirectory
        let providerDir = root.appendingPathComponent(providerId, isDirectory: true)

        let gifCandidates = [
            providerDir.appendingPathComponent("\(state.rawValue).gif"),
            root.appendingPathComponent("\(providerId).gif")
        ]
        for url in gifCandidates where FileManager.default.fileExists(atPath: url.path) {
            return .animatedGIF(url)
        }

        let pngCandidates = [
            providerDir.appendingPathComponent("\(state.rawValue).png"),
            root.appendingPathComponent("\(providerId).png")
        ]
        for url in pngCandidates where FileManager.default.fileExists(atPath: url.path) {
            return .staticImage(url)
        }

        return .proceduralPixel(theme)
    }
}

/// Decoded GIF frame sequence cached in memory to avoid disk reads during animation playback.
@MainActor
final class GIFAnimationCache {
    struct Frame {
        let image: NSImage
        let duration: TimeInterval
    }

    struct Sequence {
        let frames: [Frame]
        let totalDuration: TimeInterval
    }

    static let shared = GIFAnimationCache()
    private var cache: [URL: Sequence] = [:]

    func sequence(for url: URL) -> Sequence? {
        if let cached = cache[url] {
            return cached
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var frames: [Frame] = []
        var total: TimeInterval = 0

        for index in 0..<count {
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let duration = Self.frameDuration(source: source, index: index)
            let nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            frames.append(Frame(image: nsImage, duration: duration))
            total += duration
        }

        guard !frames.isEmpty else { return nil }
        let sequence = Sequence(frames: frames, totalDuration: max(0.1, total))
        cache[url] = sequence
        return sequence
    }

    private static func frameDuration(source: CGImageSource, index: Int) -> TimeInterval {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
              let gifProps = props[kCGImagePropertyGIFDictionary] as? [CFString: Any] else {
            return 0.1
        }
        let unclamped = gifProps[kCGImagePropertyGIFUnclampedDelayTime] as? Double
        let clamped = gifProps[kCGImagePropertyGIFDelayTime] as? Double
        let raw = unclamped ?? clamped ?? 0.1
        return raw < 0.02 ? 0.1 : raw
    }
}

/// Unified character renderer supporting procedural pixel art, custom animated GIFs, and PNG sprites.
struct AgentCharacterView: View {
    let agent: AgentInstance

    var body: some View {
        let source = CustomSpriteLoader.resolveSource(
            providerId: agent.providerId,
            state: agent.state,
            theme: agent.theme
        )

        switch source {
        case .proceduralPixel(let theme):
            PixelBuddyView(
                theme: theme,
                avatar: agent.avatar,
                state: agent.state,
                hasUnread: agent.hasUnread,
                seed: Int(agent.pid)
            )

        case .animatedGIF(let url):
            if let sequence = GIFAnimationCache.shared.sequence(for: url) {
                AnimatedGIFView(sequence: sequence)
                    .frame(width: 64, height: 64)
            } else {
                PixelBuddyView(
                    theme: agent.theme,
                    avatar: agent.avatar,
                    state: agent.state,
                    hasUnread: agent.hasUnread,
                    seed: Int(agent.pid)
                )
            }

        case .staticImage(let url):
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 64, height: 64)
            } else {
                PixelBuddyView(
                    theme: agent.theme,
                    avatar: agent.avatar,
                    state: agent.state,
                    hasUnread: agent.hasUnread,
                    seed: Int(agent.pid)
                )
            }
        }
    }
}

private struct AnimatedGIFView: View {
    let sequence: GIFAnimationCache.Sequence

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let elapsed = timeline.date.timeIntervalSinceReferenceDate
                .truncatingRemainder(dividingBy: sequence.totalDuration)
            let frame = frameAt(time: elapsed)
            Image(nsImage: frame.image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
        }
    }

    private func frameAt(time: TimeInterval) -> GIFAnimationCache.Frame {
        var acc: TimeInterval = 0
        for frame in sequence.frames {
            acc += frame.duration
            if time <= acc {
                return frame
            }
        }
        return sequence.frames.last ?? sequence.frames[0]
    }
}
