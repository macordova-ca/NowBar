import AppKit
import SwiftUI

// Integration with Spotifast (https://github.com/crmne/spotifast), a native Spotify client.
// It is driven through its documented command line, which talks to the running instance.

// MARK: - Model

enum RepeatMode: String {
    case off, context, track

    var next: RepeatMode {
        switch self {
        case .off: return .context
        case .context: return .track
        case .track: return .off
        }
    }
}

struct SpotifastDevice: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    let kind: String
    let active: Bool

    var displayName: String { Self.displayName(name) }

    var icon: String {
        switch kind.lowercased() {
        case "computer": return "laptopcomputer"
        case "smartphone": return "iphone"
        case "tablet": return "ipad"
        case "tv", "castvideo": return "tv"
        default: return "hifispeaker"
        }
    }

    // Spotifast tags its own player with a build hash, e.g. "Spotifast Soloist (7dc9f072)".
    static func displayName(_ raw: String) -> String {
        raw.replacingOccurrences(of: #" \([0-9a-f]{8}\)$"#, with: "", options: .regularExpression)
    }
}

enum SpotifastCommand {
    case playPause, next, previous
    case seek(Double)
    case volume(Int)
    case shuffle(Bool)
    case repeatMode(RepeatMode)
    case toggleLike(SpotifyTrack)
    case transfer(SpotifastDevice)

    var arguments: [String] {
        switch self {
        case .playPause: return ["play-pause"]
        case .next: return ["next"]
        case .previous: return ["previous"]
        case .seek(let seconds): return ["seek-to", String(Int(max(0, seconds)))]
        case .volume(let percent): return ["volume", String(max(0, min(100, percent)))]
        case .shuffle(let on): return ["shuffle", on ? "on" : "off"]
        case .repeatMode(let mode): return ["repeat", mode.rawValue]
        case .toggleLike: return ["like"]
        case .transfer(let device): return ["transfer", device.id]
        }
    }

    // What the track should look like once the command lands, shown until the next poll confirms it.
    func applyOptimistically(to track: inout SpotifyTrack) {
        switch self {
        case .playPause: track.isPlaying.toggle()
        case .next, .previous: break
        case .seek(let seconds): track.position = seconds
        case .volume(let percent): track.volume = percent
        case .shuffle(let on): track.shuffling = on
        case .repeatMode(let mode):
            track.repeatMode = mode
            track.repeating = mode != .off
        case .toggleLike: track.saved = track.saved.map { !$0 }
        case .transfer(let device): track.device = device.name
        }
    }
}

// MARK: - Command line bridge

enum SpotifastAPI {
    static let bundleID = "rocks.spotifast.Spotifast"
    private static let timeout: TimeInterval = 3
    private static let queue = DispatchQueue(label: "NowBar.Spotifast", qos: .userInitiated)

    static var runningApp: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    static func fetchTrack(_ completion: @escaping (SpotifyTrack?) -> Void) {
        queue.async {
            let track = currentTrack()
            DispatchQueue.main.async { completion(track) }
        }
    }

    static func fetchDevices(_ completion: @escaping ([SpotifastDevice]) -> Void) {
        queue.async {
            let devices = run(["devices", "--raw"])
                .flatMap { try? JSONDecoder().decode([SpotifastDevice].self, from: Data($0.utf8)) } ?? []
            DispatchQueue.main.async { completion(devices) }
        }
    }

    static func send(_ command: SpotifastCommand, completion: @escaping () -> Void) {
        queue.async {
            if canSend(command) { _ = run(command.arguments) }
            DispatchQueue.main.async(execute: completion)
        }
    }

    static func show() {
        runningApp?.activate()
        queue.async { _ = run(["show"]) }
    }

    // `like` toggles whatever is playing right now, so make sure it is still the track
    // (and the saved state) the user saw; otherwise it could unsave a different song.
    private static func canSend(_ command: SpotifastCommand) -> Bool {
        guard case .toggleLike(let seen) = command else { return true }
        guard let now = currentTrack() else { return false }
        return now.name == seen.name && now.artist == seen.artist
            && now.saved != nil && now.saved == seen.saved
    }

    private static func currentTrack() -> SpotifyTrack? {
        run(["now-playing", "--raw"]).flatMap(parse)
    }

    // Fields: state, title, artists, album, position_ms, duration_ms, volume, shuffle, repeat,
    // art_url, saved, device. New ones are appended, so extra fields are ignored.
    static func parse(_ raw: String) -> SpotifyTrack? {
        let f = raw.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
        guard f.count >= 12, f[0] == "playing" || f[0] == "paused" else { return nil }
        let mode = RepeatMode(rawValue: f[8]) ?? .off
        return SpotifyTrack(
            name: f[1], artist: f[2], album: f[3], artUrl: f[9], artworkData: nil,
            isPlaying: f[0] == "playing",
            shuffling: f[7] == "on", repeating: mode != .off,
            volume: Int(f[6]) ?? 50,
            position: (Double(f[4]) ?? 0) / 1000, duration: (Double(f[5]) ?? 0) / 1000,
            isOff: false,
            kind: .spotify, appName: "Spotifast", bundleID: bundleID,
            repeatMode: mode,
            saved: f[10] == "yes" ? true : (f[10] == "no" ? false : nil),
            device: f[11]
        )
    }

    // Uses the executable of the running copy, and only while there is one: never launches the app.
    private static func run(_ arguments: [String]) -> String? {
        guard let executable = runningApp?.executableURL else { return nil }
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        do { try proc.run() } catch { return nil }
        let watchdog = DispatchWorkItem { if proc.isRunning { proc.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        watchdog.cancel()
        guard proc.terminationStatus == 0 else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

// MARK: - Like button

struct LikeButton: View {
    // nil while Spotifast doesn't know yet; liking then could remove a saved song.
    let saved: Bool?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            Image(systemName: saved == true ? "heart.fill" : "heart")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(saved == true ? Color.green : Color.primary.opacity(hover ? 1 : 0.6))
                .scaleEffect(hover ? 1.12 : 1)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(saved == nil)
        .opacity(saved == nil ? 0.4 : 1)
        .onHover { hover = $0 }
        .animation(.easeOut(duration: 0.12), value: hover)
    }
}

// MARK: - Device picker

final class DevicePickerModel: ObservableObject {
    @Published private(set) var expanded = false
    @Published private(set) var loading = false
    @Published private(set) var devices: [SpotifastDevice] = []

    // Spotifast answers with its last known list and refreshes it in the background,
    // so a second read picks up devices that were missing from the first.
    private static let secondReadDelay: TimeInterval = 1.2

    func close() { expanded = false }

    func toggle() {
        expanded.toggle()
        guard expanded else { return }
        loading = true
        SpotifastAPI.fetchDevices { [weak self] first in
            self?.devices = first
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.secondReadDelay) {
                SpotifastAPI.fetchDevices { second in
                    guard let self else { return }
                    if !second.isEmpty { self.devices = second }
                    self.loading = false
                }
            }
        }
    }
}

struct DeviceButton: View {
    @ObservedObject var picker: DevicePickerModel
    let device: String
    let lang: String
    @State private var hover = false

    var body: some View {
        Button(action: picker.toggle) {
            HStack(spacing: 4) {
                Image(systemName: "hifispeaker.fill").font(.system(size: 8))
                Text(name).lineLimit(1)
                Image(systemName: picker.expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(hover || picker.expanded ? Color.primary : Color.secondary)
            .frame(maxWidth: 200)
            .fixedSize(horizontal: true, vertical: false)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(tr("change_device", lang))
    }

    private var name: String {
        let name = SpotifastDevice.displayName(device)
        return name.isEmpty ? tr("change_device", lang) : name
    }
}

struct DeviceList: View {
    @ObservedObject var picker: DevicePickerModel
    @ObservedObject var state: SpotifyState
    let lang: String

    var body: some View {
        VStack(spacing: 1) {
            if picker.devices.isEmpty {
                Text(tr(picker.loading ? "devices_loading" : "devices_empty", lang))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 5)
            }
            ForEach(picker.devices) { device in
                DeviceRow(device: device) {
                    picker.close()
                    if !device.active { state.sendToSpotifast(.transfer(device)) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(4)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
    }
}

private struct DeviceRow: View {
    let device: SpotifastDevice
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: device.icon).frame(width: 16)
                Text(device.displayName).lineLimit(1)
                Spacer(minLength: 4)
                if device.active { Image(systemName: "checkmark") }
            }
            .font(.system(size: 11, weight: device.active ? .semibold : .regular))
            .foregroundStyle(device.active ? Color.green : Color.primary)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(hover ? Color.primary.opacity(0.08) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}
