import AppKit
import ImageIO
import SwiftUI
import AgentPetCore

enum CharacterVisualSource {
    case proceduralPixel(AgentTheme)
    case animatedGIF(URL)
    case staticImage(URL)
}

/// Resolves optional user-supplied custom sprites from `~/.config/agentpet/sprites/`.
enum CustomSpriteLoader {
    static var defaultSpritesDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agentpet/sprites", isDirectory: true)
    }

    static func resolveSource(providerId: String, state: AgentState, theme: AgentTheme) -> CharacterVisualSource {
        let root = defaultSpritesDirectory
        let dir = root.appendingPathComponent(providerId, isDirectory: true)
        let fm = FileManager.default
        for url in [dir.appendingPathComponent("\(state.rawValue).gif"), root.appendingPathComponent("\(providerId).gif")] where fm.fileExists(atPath: url.path) {
            return .animatedGIF(url)
        }
        for url in [dir.appendingPathComponent("\(state.rawValue).png"), root.appendingPathComponent("\(providerId).png")] where fm.fileExists(atPath: url.path) {
            return .staticImage(url)
        }
        return .proceduralPixel(theme)
    }
}

@MainActor
final class GIFAnimationCache {
    struct Frame { let image: NSImage; let duration: TimeInterval }
    struct Sequence { let frames: [Frame]; let totalDuration: TimeInterval }

    static let shared = GIFAnimationCache()
    private var cache: [URL: Sequence] = [:]

    func sequence(for url: URL) -> Sequence? {
        if let cached = cache[url] { return cached }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        var frames: [Frame] = []
        var total: TimeInterval = 0
        for index in 0..<count {
            guard let cg = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            let props = (CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let raw = (props?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (props?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            let dur = raw < 0.02 ? 0.1 : raw
            frames.append(Frame(image: NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), duration: dur))
            total += dur
        }
        guard !frames.isEmpty else { return nil }
        let seq = Sequence(frames: frames, totalDuration: max(0.1, total))
        cache[url] = seq
        return seq
    }
}

/// Unified character renderer supporting procedural pixel art, custom animated GIFs, and PNG sprites.
struct AgentCharacterView: View {
    let agent: AgentInstance

    private var fallbackBuddy: some View {
        PixelBuddyView(theme: agent.theme, avatar: agent.avatar, state: agent.state, hasUnread: agent.hasUnread, seed: Int(agent.pid))
    }

    var body: some View {
        switch CustomSpriteLoader.resolveSource(providerId: agent.providerId, state: agent.state, theme: agent.theme) {
        case .proceduralPixel:
            fallbackBuddy
        case .animatedGIF(let url):
            if let seq = GIFAnimationCache.shared.sequence(for: url) {
                AnimatedGIFView(sequence: seq).frame(width: 64, height: 64)
            } else {
                fallbackBuddy
            }
        case .staticImage(let url):
            if let image = NSImage(contentsOf: url) {
                Image(nsImage: image).interpolation(.none).resizable().scaledToFit().frame(width: 64, height: 64)
            } else {
                fallbackBuddy
            }
        }
    }
}

private struct AnimatedGIFView: View {
    let sequence: GIFAnimationCache.Sequence

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { timeline in
            let elapsed = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: sequence.totalDuration)
            let frame = frameAt(time: elapsed)
            Image(nsImage: frame.image).interpolation(.none).resizable().scaledToFit()
        }
    }

    private func frameAt(time: TimeInterval) -> GIFAnimationCache.Frame {
        var acc: TimeInterval = 0
        for f in sequence.frames {
            acc += f.duration
            if time <= acc { return f }
        }
        return sequence.frames.last ?? sequence.frames[0]
    }
}
