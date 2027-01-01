import AppKit
import SwiftUI
import AVFoundation
import ColorSync
import CoreAudio
import CoreMediaIO
import CryptoKit
import ServiceManagement

// MARK: - Now Playing

struct Track: Equatable {
    var app: String      // player name, e.g. "Spotify" or "Google Chrome"
    var title: String
    var artist: String
    var playing: Bool
    var system = false   // read from macOS Now Playing (covers browsers)
    var bundle = ""      // the player's bundle id, e.g. "com.google.Chrome"

    var artKey: String { title + "|" + artist }
}

struct Progress: Equatable {
    var duration: Double
    var start: Double    // position when it was read
    var read: Date
    var rate: Double     // 0 when paused

    func position(at date: Date) -> Double {
        min(duration, max(0, start + date.timeIntervalSince(read) * rate))
    }
}

/// macOS only shares Now Playing with Apple-signed programs, so this goes through osascript.
enum NowPlaying {
    private static let load = """
    ObjC.import('Foundation');
    $.NSBundle.bundleWithPath('/System/Library/PrivateFrameworks/MediaRemote.framework/').load;
    """

    private static let readScript = load + """

    function run() {
      try {
        const R = $.NSClassFromString('MRNowPlayingRequest');
        const item = R.localNowPlayingItem;
        if (item.isNil()) return '{}';
        const info = item.nowPlayingInfo;
        const get = k => ObjC.unwrap(info.valueForKey('kMRMediaRemoteNowPlayingInfo' + k));
        let app = '';
        try { app = ObjC.unwrap(R.localNowPlayingPlayerPath.client.displayName) || ''; } catch (e) {}
        // Safari plays through a helper process, so its parent is the app to go back to.
        let bundle = '', parent = '';
        try { bundle = ObjC.unwrap(R.localNowPlayingPlayerPath.client.bundleIdentifier) || ''; } catch (e) {}
        try { parent = ObjC.unwrap(R.localNowPlayingPlayerPath.client.parentApplicationBundleIdentifier) || ''; } catch (e) {}
        const rate = get('PlaybackRate') || 0;
        const stamp = info.valueForKey('kMRMediaRemoteNowPlayingInfoTimestamp');
        let position = get('ElapsedTime') || 0;
        // The elapsed time is a snapshot, so add what has played since it was taken.
        if (rate > 0 && !stamp.isNil()) position += (Date.now() / 1000 - stamp.timeIntervalSince1970) * rate;
        return JSON.stringify({
          duration: get('Duration') || 0, position: position, rate: rate,
          bundle: parent || bundle, app: app, title: get('Title') || '', artist: get('Artist') || '',
          playing: rate > 0
        });
      } catch (e) { return '{}'; }
    }
    """

    static func read() -> (track: Track, progress: Progress?)? {
        guard let data = osascript(readScript),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let title = json["title"] as? String, !title.isEmpty
        else { return nil }
        let app = json["app"] as? String ?? ""
        let artist = json["artist"] as? String ?? ""
        let track = Track(app: app, title: title, artist: artist.isEmpty ? app : artist,
                          playing: json["playing"] as? Bool ?? false, system: true,
                          bundle: json["bundle"] as? String ?? "")
        // Live streams have no usable length, so they get no bar.
        var progress: Progress?
        if let duration = json["duration"] as? Double, duration > 1, duration < 360_000 {
            progress = Progress(duration: duration, start: json["position"] as? Double ?? 0,
                                read: Date(), rate: json["rate"] as? Double ?? 0)
        }
        return (track, progress)
    }

    static func artwork(title: String) -> Data? {
        text(osascript(load + """

        function run(argv) {
          try {
            const item = $.NSClassFromString('MRNowPlayingRequest').localNowPlayingItem;
            if (item.isNil()) return '';
            const get = k => item.nowPlayingInfo.valueForKey('kMRMediaRemoteNowPlayingInfo' + k);
            if (ObjC.unwrap(get('Title')) !== argv[0]) return '';
            const art = get('ArtworkData');
            return art.isNil() ? '' : ObjC.unwrap(art.base64EncodedStringWithOptions(0));
          } catch (e) { return ''; }
        }
        """, [title])).flatMap { Data(base64Encoded: $0) }
    }

    /// Asks Spotify, Music or the browser directly. macOS asks the user to allow this once per app.
    static func artworkFromPlayer(_ track: Track) async -> Data? {
        switch track.app {
        case "Spotify":
            return await download(text(osascript("""
            function run() { return Application('Spotify').currentTrack.artworkUrl(); }
            """, timeout: 60)))
        case "Music":
            // Prints «data XXXXffd8...», so keep only the hex after the four-letter type.
            let source = "tell application \"Music\" to get raw data of artwork 1 of current track"
            guard let out = text(osascript(source, timeout: 60, language: "AppleScript")),
                  let start = out.range(of: "data ") else { return nil }
            return hex(out[start.upperBound...].dropFirst(4).prefix { $0.isHexDigit })
        case "Safari", "Google Chrome", "Brave Browser", "Microsoft Edge", "Arc":
            guard let id = text(osascript(tabs + """

            function run(argv) {
              for (const w of Application(argv[0]).windows()) {
                let tabs = [];
                try { tabs = w.tabs(); } catch (e) { continue; }
                for (const t of tabs) {
                  const m = /youtube\\.com\\/(?:watch\\?(?:.*&)?v=|shorts\\/)([\\w-]{11})/.exec(t.url() || '');
                  const name = argv[0] === 'Safari' ? t.name() : t.title();
                  if (m && same(name, argv[1])) return m[1];
                }
              }
              return '';
            }
            """, [track.app, track.title], timeout: 60)) else { return nil }
            return await download("https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
        default:
            return nil
        }
    }

    private static func text(_ data: Data?) -> String? {
        guard let data, let s = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        return s
    }

    private static func hex(_ digits: Substring) -> Data? {
        let d = Array(digits.utf8)
        guard d.count >= 2 else { return nil }
        func value(_ c: UInt8) -> UInt8 { c < 58 ? c - 48 : (c | 32) - 87 }
        return Data(stride(from: 0, to: d.count - 1, by: 2).map { value(d[$0]) << 4 | value(d[$0 + 1]) })
    }

    private static func download(_ address: String?) async -> Data? {
        guard let address, let url = URL(string: address), url.scheme == "https",
              let (data, response) = try? await URLSession.shared.data(from: url),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }

    static func send(_ command: Int) {
        _ = osascript(load + """

        ObjC.bindFunction('MRMediaRemoteSendCommand', ['bool', ['int', 'id']]);
        function run() { $.MRMediaRemoteSendCommand(\(command), $()); delay(0.2); }
        """)
    }

    static func seek(to seconds: Double) {
        _ = osascript(load + """

        ObjC.bindFunction('MRMediaRemoteSetElapsedTime', ['void', ['double']]);
        function run(argv) { $.MRMediaRemoteSetElapsedTime(parseFloat(argv[0])); delay(0.2); }
        """, [String(seconds)])
    }

    static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.brave.Browser",
        "com.microsoft.edgemac", "com.vivaldi.Vivaldi", "company.thebrowser.Browser",
    ]

    /// Browsers don't say which tab is playing, so tabs are matched by title.
    /// Spacing is ignored, because tab titles collapse double spaces and Now Playing doesn't.
    private static let tabs = """
    const plain = s => (s || '').normalize('NFKC').replace(/[\\s\\u200b-\\u200f\\ufeff]+/g, ' ').trim().toLowerCase();
    const same = (tab, title) => plain(title) !== '' && plain(tab).includes(plain(title));
    const nameOf = (id, tab) => id === 'com.apple.Safari' ? tab.name() : tab.title();
    """

    /// True when the tab in front of the browser's front window is the one playing.
    static func isPlayingTabInFront(_ track: Track) -> Bool {
        text(osascript(tabs + """

        function run(argv) {
          const w = Application(argv[0]).windows[0];
          const tab = argv[0] === 'com.apple.Safari' ? w.currentTab : w.activeTab;
          return same(nameOf(argv[0], tab), argv[1]) ? 'yes' : 'no';
        }
        """, [track.bundle, track.title], timeout: 60)) == "yes"
    }

    /// Brings the playing tab to the front. False if no tab matches or access was refused.
    static func showPlayingTab(_ track: Track) -> Bool {
        text(osascript(tabs + """

        function run(argv) {
          const id = argv[0], app = Application(id);
          for (const w of app.windows()) {
            let list = [];
            try { list = w.tabs(); } catch (e) { continue; }
            for (let i = 0; i < list.length; i++) {
              if (!same(nameOf(id, list[i]), argv[1])) continue;
              if (id === 'com.apple.Safari') w.currentTab = list[i];
              else if (id === 'company.thebrowser.Browser') list[i].select();
              else w.activeTabIndex = i + 1;
              try { if (w.minimized()) w.minimized = false; } catch (e) {}
              try { if (w.miniaturized()) w.miniaturized = false; } catch (e) {}
              try { w.index = 1; } catch (e) {}
              app.activate();
              return 'yes';
            }
          }
          return 'no';
        }
        """, [track.bundle, track.title], timeout: 60)) == "yes"
    }

    /// Blocks until the script ends, so call it off the main thread.
    private static func osascript(_ script: String, _ arguments: [String] = [],
                                  timeout: Double = 3, language: String = "JavaScript") -> Data? {
        let p = Process()
        let out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-l", language, "-e", script] + arguments
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
            if p.isRunning { p.terminate() }
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data
    }
}

// MARK: - Microphone and camera use

enum Sound {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    // Per-process audio properties, written as their four-letter codes.
    private static let processList: AudioObjectPropertySelector = 0x70727323   // 'prs#'
    private static let processInput: AudioObjectPropertySelector = 0x70697269  // 'piri'
    private static let processBundle: AudioObjectPropertySelector = 0x70626964 // 'pbid'

    static func address(_ selector: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    private static func read<T>(_ id: AudioObjectID, _ where_: AudioObjectPropertyAddress, _ initial: T) -> T? {
        var addr = where_
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        guard AudioObjectHasProperty(id, &addr) else { return nil }
        let status = withUnsafeMutablePointer(to: &value) {
            AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0)
        }
        return status == noErr ? value : nil
    }

    /// True when any app is recording. Siri's always-on listener doesn't count.
    static func microphoneInUse() -> Bool {
        var addr = address(processList)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &addr, 0, nil, &size, &ids) == noErr else { return false }
        return ids.contains { id in
            guard id != 0, read(id, address(processInput), UInt32(0)) == 1 else { return false }
            let none: Unmanaged<CFString>? = nil
            let bundle = (read(id, address(processBundle), none) ?? nil)?.takeRetainedValue() as String? ?? ""
            return !bundle.lowercased().contains("corespeech")
        }
    }
}

enum Cameras {
    /// True when any app is using any camera, this one included.
    static func inUse() -> Bool {
        var addr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size: UInt32 = 0
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &addr, 0, nil, &size) == 0, size > 0 else { return false }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        guard CMIOObjectGetPropertyData(system, &addr, 0, nil, size, &used, &ids) == 0 else { return false }

        addr.mSelector = CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere)
        addr.mScope = CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard)
        addr.mElement = CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard)
        for id in ids where id != 0 {
            var running: UInt32 = 0
            let status = CMIOObjectGetPropertyData(id, &addr, 0, nil,
                                                   UInt32(MemoryLayout<UInt32>.size), &used, &running)
            if status == 0, running != 0 { return true }
        }
        return false
    }
}

// MARK: - Installing and updating

struct Update: Equatable {
    var version: String
    var zip: URL
    var sha256: String
}

enum Installer {
    static let bundleID = "local.notchisland"
    static let releasesPage = "https://github.com/nikkkhilshinde/NotchIsland/releases/latest"
    private static let api = "https://api.github.com/repos/nikkkhilshinde/NotchIsland/releases/latest"

    struct Problem: LocalizedError {
        let errorDescription: String?
        init(_ text: String) { errorDescription = text }
    }

    /// macOS runs a freshly downloaded app from a temporary copy until it is moved.
    static var isMisplaced: Bool {
        let path = Bundle.main.bundlePath
        return path.contains("/AppTranslocation/") || path.hasPrefix(NSHomeDirectory() + "/Downloads/")
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        a.compare(b, options: .numeric) == .orderedDescending
    }

    static func latest() async throws -> Update {
        var request = URLRequest(url: URL(string: api)!)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String,
              let asset = (json["assets"] as? [[String: Any]])?.first(where: { $0["name"] as? String == "NotchIsland.zip" }),
              let link = asset["browser_download_url"] as? String,
              let zip = URL(string: link), zip.scheme == "https", zip.host == "github.com",
              let digest = asset["digest"] as? String, digest.hasPrefix("sha256:")
        else { throw Problem("GitHub didn't return a usable release.") }
        return Update(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                      zip: zip, sha256: String(digest.dropFirst(7)))
    }

    /// Downloads and unpacks an update, and refuses it unless it is exactly what GitHub listed.
    static func download(_ update: Update) async throws -> URL {
        let (data, response) = try await URLSession.shared.data(from: update.zip)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Problem("The download failed.") }
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        guard hash == update.sha256 else { throw Problem("The download was damaged.") }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("NotchIsland-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let zip = folder.appendingPathComponent("NotchIsland.zip")
        try data.write(to: zip)
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, folder.path])
        let app = folder.appendingPathComponent("NotchIsland.app")
        let info = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
        guard info?["CFBundleIdentifier"] as? String == bundleID,
              info?["CFBundleShortVersionString"] as? String == update.version
        else { throw Problem("The download isn't the expected app.") }
        return app
    }

    /// Puts a copy of `source` at `destination`. The old app goes back if anything fails.
    static func replace(_ destination: URL, with source: URL) throws {
        let files = FileManager.default
        let folder = destination.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let fresh = folder.appendingPathComponent(".NotchIsland-new-\(UUID().uuidString).app")
        let old = folder.appendingPathComponent(".NotchIsland-old-\(UUID().uuidString).app")
        defer { try? files.removeItem(at: fresh) }
        try files.copyItem(at: source, to: fresh)
        // The user has already allowed this app, or asked it to update, so don't ask again.
        try? run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", fresh.path])
        try run("/usr/bin/codesign", ["--verify", "--strict", fresh.path])

        let replacing = files.fileExists(atPath: destination.path)
        if replacing { try files.moveItem(at: destination, to: old) }
        do {
            try files.moveItem(at: fresh, to: destination)
        } catch {
            if replacing { try? files.moveItem(at: old, to: destination) }
            throw error
        }
        try? files.removeItem(at: old)
    }

    /// Moves this copy to Applications, and any other copy to the Trash so only one is left.
    static func moveToApplications() throws -> URL {
        let files = FileManager.default
        let shared = URL(fileURLWithPath: "/Applications/NotchIsland.app")
        let personal = URL(fileURLWithPath: NSHomeDirectory() + "/Applications/NotchIsland.app")
        let target = files.isWritableFile(atPath: "/Applications") ? shared : personal
        try replace(target, with: Bundle.main.bundleURL)
        for copy in [shared, personal] where copy != target && files.fileExists(atPath: copy.path) {
            try? files.trashItem(at: copy, resultingItemURL: nil)
        }
        return target
    }

    /// Opens the app at `url` as soon as this one has quit.
    @MainActor static func relaunch(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"",
                       "sh", String(ProcessInfo.processInfo.processIdentifier), url.path]
        do { try p.run() } catch { return }
        NSApp.terminate(nil)
    }

    /// Two copies would draw two islands, so the newest one to open wins.
    @MainActor static func quitOtherCopies() {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        where app.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            app.terminate()
        }
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = arguments
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw Problem("The new copy couldn't be checked.") }
    }
}

// MARK: - Camera mirror

final class MirrorCamera: @unchecked Sendable {
    static let shared = MirrorCamera()
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "mirror.camera")   // all session work happens here

    func start(_ completion: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            if session.inputs.isEmpty,
               let device = AVCaptureDevice.default(for: .video),
               let input = try? AVCaptureDeviceInput(device: device),
               session.canAddInput(input) {
                session.addInput(input)
            }
            if !session.inputs.isEmpty { session.startRunning() }
            completion(session.isRunning)
        }
    }

    func stop() {
        queue.async { [self] in session.stopRunning() }
    }
}

// MARK: - State

enum Phase {
    case focus, shortBreak, longBreak

    // Change the lengths here.
    var minutes: Int {
        switch self {
        case .focus: return 25
        case .shortBreak: return 5
        case .longBreak: return 15
        }
    }
    var name: String {
        switch self {
        case .focus: return "Focus"
        case .shortBreak: return "Break"
        case .longBreak: return "Long break"
        }
    }
    var icon: String { self == .focus ? "timer" : "cup.and.saucer.fill" }
    var color: Color { self == .focus ? .orange : .mint }
    var seconds: TimeInterval { Double(minutes) * 60 }
}

/// What the island says when it opens by itself, so people can see that it is running.
struct Welcome: Equatable {
    enum Action { case none, login, move, update, download }
    enum Reason { case installed, updated, alreadyRunning }

    var title: String
    var detail: String
    var action: Action

    init(_ title: String, _ detail: String, action: Action = .none) {
        self.title = title
        self.detail = detail
        self.action = action
    }

    init(_ reason: Reason, hasNotch: Bool) {
        let title: String
        switch reason {
        case .installed: title = "NotchIsland is ready"
        case .updated: title = "NotchIsland is now version \(Welcome.version)"
        case .alreadyRunning: title = "NotchIsland is running"
        }
        if Installer.isMisplaced {
            self.init(title, "One last step: it's still in your Downloads folder. Move it to Applications to keep it.",
                      action: .move)
        } else {
            let place = hasNotch ? "It lives in your notch." : "It lives up here."
            self.init(title, "\(place) Move your pointer here any time for your music, a focus timer and a mirror.",
                      action: .login)
        }
    }

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}

enum MirrorState { case off, starting, on, denied, failed }

enum Layout {
    static let expandedWidth: CGFloat = 420
    static let expandedBody: CGFloat = 116   // height below the notch
    static let progressHeight: CGFloat = 26  // extra height while there is a progress bar
    static let mirrorHeight: CGFloat = 226   // extra height while the mirror is open
    static let maxFlare: CGFloat = 14        // outward curve at the top corners, when expanded
    static let wing: CGFloat = 58            // width each side when something is live
    static let sessionsPerCycle = 4          // a long break follows this many focus sessions
}

@MainActor
final class Model: ObservableObject {
    static let shared = Model()

    @Published var expanded = false
    @Published var welcome: Welcome?
    @Published var update: Update?
    @Published var installing = false
    @Published var notch = CGSize(width: 190, height: 32)
    @Published var track: Track? {
        didSet {
            if oldValue?.artKey != track?.artKey { loadArtwork() }
            if oldValue != track {
                // Assume the best until the tab is checked, so the island doesn't flash up.
                viewingSource = sourceIsFrontApp
                checkSource()
            }
        }
    }
    @Published var artwork: NSImage?
    @Published var viewingSource = false    // the tab or app that is playing is in front
    @Published var progress: Progress?
    @Published var scrub: Double?           // position in seconds while the bar is dragged
    @Published var micInUse = false
    @Published var cameraInUse = false      // by another app
    @Published var pauseMusicOnBreaks = UserDefaults.standard.object(forKey: "pauseMusicOnBreaks") as? Bool ?? true {
        didSet { UserDefaults.standard.set(pauseMusicOnBreaks, forKey: "pauseMusicOnBreaks") }
    }
    @Published var mirror = MirrorState.off
    @Published var now = Date()

    // Pomodoro
    @Published var phase = Phase.focus
    @Published var phaseEnd: Date?              // set while running
    @Published var pausedLeft: TimeInterval?    // set while paused
    @Published var cycleDone = 0                // focus sessions finished in this cycle
    @Published var alert: String?               // shown for a few seconds when a phase ends
    @Published private var streakDays = UserDefaults.standard.integer(forKey: "streakDays")
    @Published private var todayCount = UserDefaults.standard.integer(forKey: "todayCount")
    @Published private var lastFocusDay = UserDefaults.standard.object(forKey: "lastFocusDay") as? Date

    private var ticker: Timer?
    private var mediaTimer: Timer?
    private var readingMedia = false
    private var sourceTimer: Timer?
    private var checkingSource = false
    private var artTask: Task<Void, Never>?
    private var privacyTimer: Timer?
    private var lastSeek = Date.distantPast
    private var mirrorClosed = Date.distantPast
    private var musicPausedForBreak = false

    var pomodoroActive: Bool { phaseEnd != nil || pausedLeft != nil }

    /// Music only needs the island when you can't already see what is playing.
    var showsMusic: Bool { track?.playing == true && !viewingSource }

    var hasActivity: Bool {
        pomodoroActive || alert != nil || showsMusic || micInUse || cameraInUse
    }

    var bodyHeight: CGFloat {
        Layout.expandedBody + (progress == nil && welcome == nil ? 0 : Layout.progressHeight)
    }

    var size: CGSize {
        if expanded {
            let extra = mirror == .off ? 0 : Layout.mirrorHeight
            return CGSize(width: Layout.expandedWidth,
                          height: notch.height + bodyHeight + extra)
        }
        let wings = hasActivity ? Layout.wing * 2 : 0
        return CGSize(width: notch.width + wings, height: notch.height)
    }

    /// How far the top corners curve outward. None when idle, so only the real notch shows.
    var flare: CGFloat {
        expanded ? Layout.maxFlare : (hasActivity ? 8 : 0)
    }

    // MARK: Pomodoro

    var remaining: String {
        let left = phaseEnd?.timeIntervalSince(now) ?? pausedLeft ?? phase.seconds
        let s = max(0, Int(left.rounded(.up)))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Days in a row with at least one finished focus session. Still alive if the last was yesterday.
    var streak: Int {
        guard let day = lastFocusDay else { return 0 }
        let cal = Calendar.current
        return cal.isDate(day, inSameDayAs: now) || isYesterday(day) ? streakDays : 0
    }

    var focusToday: Int {
        guard let day = lastFocusDay, Calendar.current.isDate(day, inSameDayAs: now) else { return 0 }
        return todayCount
    }

    private func isYesterday(_ day: Date) -> Bool {
        guard let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) else { return false }
        return Calendar.current.isDate(day, inSameDayAs: yesterday)
    }

    func playPausePomodoro() {
        now = Date()
        if let end = phaseEnd {
            pausedLeft = max(0, end.timeIntervalSince(now))
            phaseEnd = nil
            stopTicker()
        } else {
            run(for: pausedLeft ?? phase.seconds)
        }
    }

    func skipPhase() {
        stopPhase()
        phase = phase == .focus ? .shortBreak : .focus
    }

    func resetPomodoro() {
        stopPhase()
        phase = .focus
        cycleDone = 0
        musicPausedForBreak = false
    }

    private func run(for seconds: TimeInterval) {
        alert = nil
        now = Date()
        if pausedLeft == nil { matchMusicToPhase() }   // a new phase, not a resumed one
        pausedLeft = nil
        phaseEnd = now.addingTimeInterval(seconds)
        stopTicker()
        let t = Timer(timeInterval: 0.5, repeats: true) { _ in
            Task { @MainActor in Model.shared.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    /// Pauses the music for a break and resumes it with focus, only if the break is what paused it.
    private func matchMusicToPhase() {
        guard pauseMusicOnBreaks else { return }
        if phase != .focus {
            guard track?.playing == true else { return }
            music("pause")
            musicPausedForBreak = true
        } else if musicPausedForBreak {
            musicPausedForBreak = false
            if track?.playing == false { music("play") }
        }
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func stopPhase() {
        stopTicker()
        phaseEnd = nil
        pausedLeft = nil
    }

    private func tick() {
        now = Date()
        guard let end = phaseEnd, now >= end else { return }
        stopPhase()
        NSSound(named: "Glass")?.play()
        if phase == .focus {
            recordFocus()
            cycleDone += 1
            phase = cycleDone >= Layout.sessionsPerCycle ? .longBreak : .shortBreak
            run(for: phase.seconds)     // breaks start by themselves
            showAlert("Break")
        } else {
            if phase == .longBreak { cycleDone = 0 }
            phase = .focus              // the next focus waits for you
            showAlert("Ready")
        }
    }

    private func recordFocus() {
        let today = focusToday
        if today == 0 { streakDays = streak + 1 }
        todayCount = today + 1
        lastFocusDay = now
        let store = UserDefaults.standard
        store.set(streakDays, forKey: "streakDays")
        store.set(todayCount, forKey: "todayCount")
        store.set(lastFocusDay, forKey: "lastFocusDay")
    }

    private func showAlert(_ text: String) {
        alert = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            if Model.shared.alert == text { Model.shared.alert = nil }
        }
    }

    // MARK: Mirror

    func toggleMirror() {
        guard mirror == .off else {
            closeMirror()
            return
        }
        mirror = .starting
        AVCaptureDevice.requestAccess(for: .video) { granted in
            Task { @MainActor in Model.shared.cameraAnswered(granted) }
        }
    }

    func closeMirror() {
        guard mirror != .off else { return }
        mirror = .off
        mirrorClosed = Date()
        MirrorCamera.shared.stop()
    }

    private func cameraAnswered(_ granted: Bool) {
        guard mirror == .starting else { return }   // closed while waiting
        guard granted else {
            mirror = .denied
            return
        }
        MirrorCamera.shared.start { running in
            Task { @MainActor in
                guard Model.shared.mirror == .starting else { return }
                Model.shared.mirror = running ? .on : .failed
            }
        }
    }

    // MARK: Updates

    /// Looks at launch and once a day. `asked` is true when the user chose Check for updates.
    func checkForUpdate(asked: Bool = false, thenInstall: Bool = false) {
        Task { @MainActor in
            do {
                let found = try await Installer.latest()
                guard Installer.isNewer(found.version, than: Welcome.version) else {
                    update = nil
                    if asked { Main.delegate.show(Welcome("You're up to date", "Version \(Welcome.version) is the newest one.")) }
                    return
                }
                update = found
                if thenInstall {
                    installUpdate()
                } else if asked || UserDefaults.standard.string(forKey: "announcedVersion") != found.version {
                    // Mention each new version only once. After that the arrow in the island is enough.
                    UserDefaults.standard.set(found.version, forKey: "announcedVersion")
                    Main.delegate.show(Welcome("NotchIsland \(found.version) is out",
                                               "It takes a few seconds. The island closes and comes back by itself.",
                                               action: .update))
                }
            } catch {
                if asked { Main.delegate.show(Welcome("Couldn't check for updates", error.localizedDescription)) }
            }
        }
    }

    func installUpdate() {
        guard let wanted = update, !installing else { return }
        install {
            let app = try await Installer.download(wanted)
            // Update in place, wherever the app lives, unless it still runs from Downloads.
            let here = Bundle.main.bundleURL
            let target = Installer.isMisplaced ? try Installer.moveToApplications() : here
            try Installer.replace(target, with: app)
            return target
        }
    }

    func moveToApplications() {
        guard !installing else { return }
        install { try Installer.moveToApplications() }
    }

    private func install(_ work: @escaping @Sendable () async throws -> URL) {
        installing = true
        Task { @MainActor in
            do {
                let url = try await Task.detached(operation: work).value
                Installer.relaunch(url)
            } catch {
                installing = false
                Main.delegate.show(Welcome("That didn't work", error.localizedDescription, action: .download))
            }
        }
    }

    // MARK: Microphone and camera

    func watchMicAndCamera() {
        privacyTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            DispatchQueue.global(qos: .utility).async {
                let mic = Sound.microphoneInUse()
                let camera = Cameras.inUse()
                Task { @MainActor in Model.shared.privacyRead(mic: mic, camera: camera) }
            }
        }
    }

    private func privacyRead(mic: Bool, camera: Bool) {
        if micInUse != mic { micInUse = mic }
        // Our own mirror doesn't count, including the moment it takes to switch off.
        let ours = mirror != .off || Date().timeIntervalSince(mirrorClosed) < 3
        let others = camera && !ours
        if cameraInUse != others { cameraInUse = others }
    }

    // MARK: Media

    // Now Playing covers browsers and most players and is checked every 2 seconds.
    // Spotify and Music also broadcast changes, which works even if Now Playing is unavailable.
    func listenForMusic() {
        refreshMedia()
        mediaTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            Task { @MainActor in Model.shared.refreshMedia() }
        }
        let sources = [
            ("com.spotify.client.PlaybackStateChanged", "Spotify"),
            ("com.apple.Music.playerInfo", "Music"),
        ]
        for (name, app) in sources {
            DistributedNotificationCenter.default().addObserver(
                forName: Notification.Name(name), object: nil, queue: .main
            ) { note in
                let state = note.userInfo?["Player State"] as? String ?? ""
                let title = note.userInfo?["Name"] as? String ?? ""
                let artist = note.userInfo?["Artist"] as? String ?? ""
                Task { @MainActor in
                    Model.shared.musicChanged(app: app, state: state, title: title, artist: artist)
                }
            }
        }
    }

    // MARK: Going back to what is playing

    private var sourceIsFrontApp: Bool {
        guard let id = track?.bundle, !id.isEmpty else { return false }
        return NSWorkspace.shared.frontmostApplication?.bundleIdentifier == id
    }

    func watchSource() {
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in Model.shared.checkSource() }
        }
        // Switching tabs sends no notification, so look once a second.
        sourceTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            Task { @MainActor in Model.shared.checkSource() }
        }
    }

    /// Only asks the browser while it is in front and playing, so it costs nothing otherwise.
    func checkSource() {
        guard let current = track, current.playing, sourceIsFrontApp else {
            setViewing(false)
            return
        }
        guard NowPlaying.browsers.contains(current.bundle) else {
            // Firefox can't be asked about its tabs, so keep showing the island there.
            setViewing(current.bundle != "org.mozilla.firefox")
            return
        }
        guard !checkingSource else { return }
        checkingSource = true
        DispatchQueue.global(qos: .userInitiated).async {
            let inFront = NowPlaying.isPlayingTabInFront(current)
            Task { @MainActor in
                let model = Model.shared
                model.checkingSource = false
                // Ignore the answer if the song or the front app changed meanwhile.
                guard model.track == current, model.sourceIsFrontApp else { return }
                model.setViewing(inFront)
            }
        }
    }

    private func setViewing(_ value: Bool) {
        if viewingSource != value { viewingSource = value }
    }

    func openSource() {
        guard let current = track, !current.bundle.isEmpty else { return }
        Main.delegate.dismiss()
        DispatchQueue.global(qos: .userInitiated).async {
            if NowPlaying.browsers.contains(current.bundle), NowPlaying.showPlayingTab(current) { return }
            Task { @MainActor in
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: current.bundle)
                else { return }
                let options = NSWorkspace.OpenConfiguration()
                options.activates = true
                NSWorkspace.shared.openApplication(at: url, configuration: options, completionHandler: nil)
            }
        }
    }

    func refreshMedia() {
        guard !readingMedia else { return }
        readingMedia = true
        DispatchQueue.global(qos: .utility).async {
            let found = NowPlaying.read()
            Task { @MainActor in Model.shared.mediaRead(found) }
        }
    }

    private func mediaRead(_ found: (track: Track, progress: Progress?)?) {
        readingMedia = false
        if let found {
            if track != found.track { track = found.track }
            update(found.progress)
        } else if track?.system == true {
            track = nil
            progress = nil
        }
    }

    /// Skips tiny differences, so the bar moves smoothly instead of being reset every 2 seconds.
    private func update(_ new: Progress?) {
        guard Date().timeIntervalSince(lastSeek) > 1.5 else { return }   // the player is still catching up
        if let new, let old = progress, new.duration == old.duration, new.rate == old.rate,
           abs(new.start - old.position(at: new.read)) < 1 { return }
        if progress != new { progress = new }
    }

    func seek(to seconds: Double) {
        scrub = nil
        guard let current = progress else { return }
        lastSeek = Date()
        progress = Progress(duration: current.duration, start: seconds, read: lastSeek, rate: current.rate)
        DispatchQueue.global(qos: .userInitiated).async { NowPlaying.seek(to: seconds) }
    }

    private func musicChanged(app: String, state: String, title: String, artist: String) {
        if track?.system == true {
            refreshMedia()
            return
        }
        let playing = state == "Playing"
        // A pause in one player must not hide a song playing in the other.
        if !playing, let current = track, current.app != app { return }
        track = (state == "Stopped" || title.isEmpty)
            ? nil
            : Track(app: app, title: title, artist: artist, playing: playing,
                    bundle: app == "Spotify" ? "com.spotify.client" : "com.apple.Music")
    }

    /// Tries macOS first, a few times because covers often arrive late, then asks the player itself.
    private func loadArtwork() {
        artTask?.cancel()
        artwork = nil
        lastSeek = .distantPast
        scrub = nil
        guard let wanted = track else { return }
        artTask = Task.detached(priority: .utility) {
            var data: Data?
            for _ in 0..<3 {
                data = NowPlaying.artwork(title: wanted.title)
                if data != nil || Task.isCancelled { break }
                try? await Task.sleep(nanoseconds: 1_200_000_000)
            }
            if data == nil, !Task.isCancelled {
                data = await NowPlaying.artworkFromPlayer(wanted)
            }
            guard let found = data, !Task.isCancelled else { return }
            await MainActor.run {
                if Model.shared.track?.artKey == wanted.artKey {
                    Model.shared.artwork = NSImage(data: found)
                }
            }
        }
    }

    func music(_ command: String) {
        guard let current = track else { return }
        if current.system {
            let code = ["play": 0, "pause": 1, "playpause": 2, "next track": 4, "previous track": 5][command] ?? 2
            DispatchQueue.global(qos: .userInitiated).async {
                NowPlaying.send(code)
                Task { @MainActor in Model.shared.refreshMedia() }
            }
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"\(current.app)\" to \(command)"]
        try? p.run()
    }
}

// MARK: - Views

/// Top corners curve outward into the screen edge, bottom corners are rounded as usual.
struct NotchShape: Shape {
    var flare: CGFloat
    var radius: CGFloat

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(flare, radius) }
        set {
            flare = newValue.first
            radius = newValue.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let left = rect.minX + flare
        let right = rect.maxX - flare
        var p = Path()
        p.move(to: CGPoint(x: rect.minX, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: left, y: rect.minY + flare),
                       control: CGPoint(x: left, y: rect.minY))
        p.addLine(to: CGPoint(x: left, y: rect.maxY - radius))
        p.addQuadCurve(to: CGPoint(x: left + radius, y: rect.maxY),
                       control: CGPoint(x: left, y: rect.maxY))
        p.addLine(to: CGPoint(x: right - radius, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: right, y: rect.maxY - radius),
                       control: CGPoint(x: right, y: rect.maxY))
        p.addLine(to: CGPoint(x: right, y: rect.minY + flare))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY),
                       control: CGPoint(x: right, y: rect.minY))
        p.closeSubpath()
        return p
    }
}

struct IslandView: View {
    @ObservedObject var model: Model

    var body: some View {
        ZStack(alignment: .top) {
            Color.black
            if model.expanded, let welcome = model.welcome {
                WelcomeView(model: model, welcome: welcome).transition(.opacity)
            } else if model.expanded {
                ExpandedView(model: model).transition(.opacity)
            } else if model.hasActivity {
                CompactView(model: model).transition(.opacity)
            }
        }
        .frame(width: model.size.width + model.flare * 2, height: model.size.height)
        .clipShape(NotchShape(flare: model.flare, radius: model.expanded ? 24 : 10))
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .ignoresSafeArea()
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.expanded)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.hasActivity)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.mirror)
        .animation(.spring(response: 0.35, dampingFraction: 0.8), value: model.progress == nil)
    }
}

struct ArtworkView: View {
    let image: NSImage?
    let side: CGFloat

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color.white.opacity(0.12)
                    Image(systemName: "music.note")
                        .font(.system(size: side * 0.45))
                        .foregroundStyle(.pink)
                }
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: side * 0.2, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct CompactView: View {
    @ObservedObject var model: Model

    var body: some View {
        HStack(spacing: 0) {
            left.frame(width: Layout.wing)
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                right
                dots
            }
            .frame(width: Layout.wing)
        }
        .font(.system(size: 12, weight: .semibold).monospacedDigit())
        .frame(width: model.size.width, height: model.notch.height)
    }

    @ViewBuilder private var dots: some View {
        if model.micInUse || model.cameraInUse {
            VStack(spacing: 3) {
                if model.cameraInUse { Circle().fill(.green).frame(width: 6, height: 6) }
                if model.micInUse { Circle().fill(.orange).frame(width: 6, height: 6) }
            }
            .accessibilityLabel(model.cameraInUse ? "Camera in use" : "Microphone in use")
        }
    }

    @ViewBuilder private var left: some View {
        if model.alert != nil {
            Image(systemName: "bell.fill").foregroundStyle(model.phase.color)
        } else if model.pomodoroActive {
            Image(systemName: model.pausedLeft != nil ? "pause.fill" : model.phase.icon)
                .foregroundStyle(model.phase.color)
        } else if model.showsMusic {
            ArtworkView(image: model.artwork, side: 22)
        } else if model.cameraInUse {
            Image(systemName: "video.fill").foregroundStyle(.green)
        } else {
            Image(systemName: "mic.fill").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private var right: some View {
        if let alert = model.alert {
            Text(alert).foregroundStyle(model.phase.color)
        } else if model.pomodoroActive {
            Text(model.remaining).foregroundStyle(model.phase.color)
        } else if model.showsMusic {
            Image(systemName: "waveform")
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(.pink)
        }
    }
}

struct WelcomeView: View {
    @ObservedObject var model: Model
    let welcome: Welcome

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: welcome.action == .download ? "exclamationmark.circle.fill"
                      : welcome.action == .update ? "arrow.down.circle.fill" : "checkmark.circle.fill")
                    .foregroundStyle(welcome.action == .download ? Color.orange
                                     : welcome.action == .update ? Color.blue : Color.green)
                Text(welcome.title).font(.system(size: 15, weight: .semibold))
            }
            Text(welcome.detail)
                .font(.system(size: 12))
                .foregroundStyle(.white.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                switch welcome.action {
                case .none:
                    EmptyView()
                case .login:
                    if SMAppService.mainApp.status != .enabled {
                        pill("Open at login") {
                            try? SMAppService.mainApp.register()
                            Main.delegate.endWelcome()
                        }
                    }
                case .move:
                    pill(model.installing ? "Moving..." : "Move to Applications") { model.moveToApplications() }
                case .update:
                    pill(model.installing ? "Updating..." : "Update now") { model.installUpdate() }
                case .download:
                    pill("Open download page") {
                        NSWorkspace.shared.open(URL(string: Installer.releasesPage)!)
                        Main.delegate.endWelcome()
                    }
                }
                pill(welcome.action == .update || welcome.action == .move ? "Later" : "Got it") { Main.delegate.endWelcome() }
            }
        }
        .padding(.top, model.notch.height)
        .padding(.horizontal, 24)
        .frame(width: Layout.expandedWidth, height: model.size.height, alignment: .leading)
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.white.opacity(0.16), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct ExpandedView: View {
    @ObservedObject var model: Model

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: model.notch.height)
            VStack(spacing: 14) {
                musicRow
                if let progress = model.progress {
                    ProgressRow(model: model, progress: progress)
                        .padding(.vertical, -1)
                }
                pomodoroRow
                    .contentShape(Rectangle())
                    .onTapGesture {}    // a near miss on a timer button shouldn't switch apps
            }
            .frame(height: model.bodyHeight)
            if model.mirror != .off {
                mirror
                    .frame(width: Layout.expandedWidth - 40, height: Layout.mirrorHeight - 16)
                    .background(.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.bottom, 16)
                    .onTapGesture {}
            }
        }
        .padding(.horizontal, 20)
        .frame(width: Layout.expandedWidth)
        .contentShape(Rectangle())
        .onTapGesture { model.openSource() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            TimelineView(.everyMinute) { context in
                Text(context.date, format: .dateTime.hour().minute())
            }
            if model.cameraInUse {
                Image(systemName: "video.fill").foregroundStyle(.green).help("Camera in use")
            }
            if model.micInUse {
                Image(systemName: "mic.fill").foregroundStyle(.orange).help("Microphone in use")
            }
            Spacer()
            HStack(spacing: 3) {
                Image(systemName: "flame.fill")
                    .foregroundStyle(model.streak > 0 ? Color.orange : Color.white.opacity(0.4))
                Text("\(model.streak)")
            }
            .help("\(model.streak)-day streak, \(model.focusToday) focus sessions today")
            if model.installing {
                ProgressView().controlSize(.mini)
            } else if let update = model.update {
                Button { model.installUpdate() } label: {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(.blue)
                }
                .buttonStyle(.plain)
                .help("Update to \(update.version)")
                .accessibilityLabel("Update to \(update.version)")
            }
            Menu {
                Text("\(model.streak)-day streak, \(model.focusToday) today")
                Divider()
                Toggle("Pause music on breaks", isOn: $model.pauseMusicOnBreaks)
                Button(SMAppService.mainApp.status == .enabled
                       ? "Don't open at login" : "Open at login") { toggleLogin() }
                if let update = model.update {
                    Button("Update to \(update.version)") { model.installUpdate() }
                } else {
                    Button("Check for updates") { model.checkForUpdate(asked: true) }
                }
                Button("Quit NotchIsland") { NSApp.terminate(nil) }
            } label: {
                Image(systemName: "gearshape.fill")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .font(.system(size: 12, weight: .medium).monospacedDigit())
    }

    private var musicRow: some View {
        HStack(spacing: 12) {
            Button { model.openSource() } label: {
                HStack(spacing: 12) {
                    ArtworkView(image: model.artwork, side: 46)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(model.track?.title ?? "Nothing playing")
                            .font(.system(size: 13, weight: .semibold))
                        Text(model.track?.artist ?? "Play a song or video")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .lineLimit(1)
                    Spacer(minLength: 8)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.track == nil)
            .help(model.track.map { "Go to \($0.app)" } ?? "")
            if let track = model.track {
                IconButton(icon: "backward.fill", label: "Previous") { model.music("previous track") }
                IconButton(icon: track.playing ? "pause.fill" : "play.fill",
                           label: track.playing ? "Pause" : "Play") { model.music("playpause") }
                IconButton(icon: "forward.fill", label: "Next") { model.music("next track") }
            }
        }
    }

    private var pomodoroRow: some View {
        HStack(spacing: 8) {
            Image(systemName: model.phase.icon)
                .foregroundStyle(model.phase.color)
                .frame(width: 20)
            Text(model.remaining)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .foregroundStyle(model.phase.color)
            Text(model.phase.name)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.65))
            HStack(spacing: 4) {
                ForEach(0..<Layout.sessionsPerCycle, id: \.self) { i in
                    Circle()
                        .fill(i < model.cycleDone ? Color.orange : Color.white.opacity(0.25))
                        .frame(width: 5, height: 5)
                }
            }
            .accessibilityLabel("\(model.cycleDone) of \(Layout.sessionsPerCycle) sessions done")
            Spacer(minLength: 4)
            IconButton(icon: model.phaseEnd != nil ? "pause.fill" : "play.fill",
                       label: model.phaseEnd != nil ? "Pause timer" : "Start timer") {
                model.playPausePomodoro()
            }
            IconButton(icon: "forward.end.fill",
                       label: model.phase == .focus ? "Skip to break" : "Skip break") {
                model.skipPhase()
            }
            if model.pomodoroActive || model.cycleDone > 0 {
                IconButton(icon: "arrow.counterclockwise", label: "Reset") { model.resetPomodoro() }
            }
            IconButton(icon: model.mirror == .off ? "camera.fill" : "xmark",
                       label: model.mirror == .off ? "Open mirror" : "Close mirror") {
                model.toggleMirror()
            }
        }
    }

    @ViewBuilder private var mirror: some View {
        switch model.mirror {
        case .on:
            MirrorPreview()
        case .denied:
            message("Allow the camera in System Settings > Privacy & Security > Camera")
        case .failed:
            message("Couldn't open the camera")
        case .starting, .off:
            ProgressView().controlSize(.small)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .multilineTextAlignment(.center)
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func toggleLogin() {
        if SMAppService.mainApp.status == .enabled {
            try? SMAppService.mainApp.unregister()
        } else {
            try? SMAppService.mainApp.register()
        }
    }
}

/// Created only once the camera is running, so its connection exists and can be flipped.
struct MirrorPreview: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let preview = AVCaptureVideoPreviewLayer(session: MirrorCamera.shared.session)
        preview.videoGravity = .resizeAspectFill
        if let connection = preview.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        let view = NSView()
        view.layer = preview
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}

struct ProgressRow: View {
    @ObservedObject var model: Model
    let progress: Progress

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { context in
            let position: Double = model.scrub ?? progress.position(at: context.date)
            HStack(spacing: 8) {
                Text(clock(position)).frame(width: 46, alignment: .leading)
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(.white)
                            .frame(width: geo.size.width * position / progress.duration)
                    }
                    .frame(height: model.scrub == nil ? 4 : 7)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .onChanged { model.scrub = fraction($0.location.x, geo.size.width) * progress.duration }
                        .onEnded {
                            model.seek(to: fraction($0.location.x, geo.size.width) * progress.duration)
                        })
                }
                Text(clock(progress.duration)).frame(width: 46, alignment: .trailing)
            }
        }
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.65))
        .frame(height: 14)
        .accessibilityLabel("Playback position")
    }

    private func fraction(_ x: CGFloat, _ width: CGFloat) -> Double {
        width > 0 ? min(1, max(0, Double(x / width))) : 0
    }

    private func clock(_ seconds: Double) -> String {
        let s = Int(seconds)
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }
}

struct IconButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .frame(width: 26, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
    }
}

// MARK: - Window

/// Asks macOS which kind of space a screen is showing. There is no public call for this.
/// If Apple ever removes it, the island just stays visible in full screen.
enum Spaces {
    private typealias Connection = @convention(c) () -> Int32
    private typealias CopySpaces = @convention(c) (Int32) -> Unmanaged<CFArray>?

    private static let calls: (connection: Connection, copySpaces: CopySpaces)? = {
        let path = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        guard let lib = dlopen(path, RTLD_LAZY),
              let connection = dlsym(lib, "SLSMainConnectionID"),
              let copySpaces = dlsym(lib, "SLSCopyManagedDisplaySpaces") else { return nil }
        return (unsafeBitCast(connection, to: Connection.self),
                unsafeBitCast(copySpaces, to: CopySpaces.self))
    }()

    static func isFullScreen(on screen: NSScreen) -> Bool {
        guard let calls,
              let displays = calls.copySpaces(calls.connection())?.takeRetainedValue() as? [[String: Any]]
        else { return false }
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        var uuid = ""
        if let id = screen.deviceDescription[key] as? CGDirectDisplayID,
           let value = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() {
            uuid = CFUUIDCreateString(nil, value) as String
        }
        // With "Displays have separate Spaces" off, there is one shared entry called "Main".
        let display = displays.first { $0["Display Identifier"] as? String == uuid } ?? displays.first
        let space = display?["Current Space"] as? [String: Any]
        return space?["type"] as? Int == 4   // 0 is a normal desktop, 4 is full screen or Split View
    }
}

final class IslandPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    // AppKit would otherwise push the window below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

final class IslandHostingView: NSHostingView<IslandView> {
    // Makes the first click work even though the panel never takes focus.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: IslandPanel!
    private var mouseMonitor: Any?
    private var leaveTimer: Timer?
    private var welcomeTimer: Timer?
    private var updateTimer: Timer?
    private var dismissed = false   // closed by a click; stays closed until the pointer leaves

    func applicationDidFinishLaunching(_ notification: Notification) {
        Installer.quitOtherCopies()
        panel = IslandPanel(contentRect: .zero,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]

        let host = IslandHostingView(rootView: IslandView(model: Model.shared))
        host.sizingOptions = []
        host.safeAreaRegions = []
        panel.contentView = host

        place()
        updateVisibility()

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                Main.delegate.place()
                Main.delegate.updateVisibility()
            }
        }
        // Entering, leaving and swiping to or from a full-screen app all change the active space.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                Main.delegate.updateVisibility()
                try? await Task.sleep(nanoseconds: 600_000_000)   // again once the animation is over
                Main.delegate.updateVisibility()
            }
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: .mouseMoved) { _ in
            Task { @MainActor in Main.delegate.checkMouse() }
        }

        Model.shared.listenForMusic()
        Model.shared.watchSource()
        Model.shared.watchMicAndCamera()

        // Say hello on the first launch, and once after each update.
        let store = UserDefaults.standard
        let last = store.string(forKey: "welcomedVersion")
        if last != Welcome.version {
            store.set(Welcome.version, forKey: "welcomedVersion")
            welcome(last == nil ? .installed : .updated)
        }

        // The build on GitHub uses these two options to test moving and updating.
        if CommandLine.arguments.contains("--move-now") {
            Model.shared.moveToApplications()
            return
        }
        let updateNow = CommandLine.arguments.contains("--update-now")
        // A new copy has enough to say already, so leave updates for the daily check.
        if updateNow || last == Welcome.version { Model.shared.checkForUpdate(thenInstall: updateNow) }
        updateTimer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            Task { @MainActor in Model.shared.checkForUpdate() }
        }
    }

    /// Opening the app again while it runs would otherwise look as if nothing happened.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        welcome(.alreadyRunning)
        return false
    }

    private func welcome(_ reason: Welcome.Reason) {
        show(Welcome(reason, hasNotch: (islandScreen?.safeAreaInsets.top ?? 0) > 0))
    }

    func show(_ message: Welcome) {
        Model.shared.closeMirror()
        Model.shared.welcome = message
        presentWelcome()
    }

    /// Does nothing in full screen. The message then appears once the island is back.
    private func presentWelcome() {
        guard Model.shared.welcome != nil, panel.isVisible else { return }
        leaveTimer?.invalidate()
        leaveTimer = nil
        Model.shared.expanded = true
        panel.ignoresMouseEvents = false
        welcomeTimer?.invalidate()
        welcomeTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: false) { _ in
            Task { @MainActor in
                // Don't close on someone who is waiting for the move or update to finish.
                if !Model.shared.installing { Main.delegate.endWelcome() }
            }
        }
    }

    func endWelcome() {
        welcomeTimer?.invalidate()
        welcomeTimer = nil
        guard Model.shared.welcome != nil else { return }
        dismiss()
        Model.shared.welcome = nil
    }

    /// The screen with a notch, or the main one if none has.
    private var islandScreen: NSScreen? {
        NSScreen.screens.first { $0.safeAreaInsets.top > 0 } ?? NSScreen.screens.first
    }

    /// Hides the island while its screen shows a full-screen app. Music and timers carry on.
    func updateVisibility() {
        guard let screen = islandScreen else { return }
        if Spaces.isFullScreen(on: screen) {
            guard panel.isVisible else { return }
            welcomeTimer?.invalidate()
            collapse()
            panel.orderOut(nil)
        } else if !panel.isVisible {
            panel.orderFrontRegardless()
            presentWelcome()
        }
    }

    func dismiss() {
        dismissed = true
        collapse()
    }

    private func collapse() {
        leaveTimer?.invalidate()
        leaveTimer = nil
        Model.shared.expanded = false
        Model.shared.scrub = nil
        Model.shared.closeMirror()       // never leave the camera on unseen
        panel.ignoresMouseEvents = true  // clicks pass through while collapsed
    }

    /// Puts the panel over the notch, or at the top centre of a screen without one.
    func place() {
        guard let screen = islandScreen else { return }
        if screen.safeAreaInsets.top > 0,
           let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
            Model.shared.notch = CGSize(width: screen.frame.width - left.width - right.width,
                                        height: screen.safeAreaInsets.top)
        } else {
            Model.shared.notch = CGSize(width: 190, height: 28)
        }
        let size = CGSize(width: Layout.expandedWidth + Layout.maxFlare * 2,
                          height: Model.shared.notch.height + Layout.expandedBody
                              + Layout.progressHeight + Layout.mirrorHeight)
        panel.setFrame(NSRect(x: screen.frame.midX - size.width / 2,
                              y: screen.frame.maxY - size.height,
                              width: size.width, height: size.height), display: true)
    }

    func checkMouse() {
        guard panel.isVisible, Model.shared.welcome == nil else { return }
        let size = Model.shared.size
        // The extra margin counts the very top row of pixels as inside.
        let island = NSRect(x: panel.frame.midX - size.width / 2,
                            y: panel.frame.maxY - size.height,
                            width: size.width, height: size.height).insetBy(dx: -2, dy: -2)
        let inside = island.contains(NSEvent.mouseLocation)
        if !inside { dismissed = false }
        guard !dismissed, inside != Model.shared.expanded else { return }
        // Stay open while the button is held, so dragging the progress bar can't close the island.
        if !inside, NSEvent.pressedMouseButtons != 0 { return }

        guard inside else {
            collapse()
            return
        }
        Model.shared.now = Date()        // keeps the streak right after midnight
        Model.shared.expanded = true
        panel.ignoresMouseEvents = false
        // Global events stop while the pointer is over our own panel, so poll until it leaves.
        leaveTimer?.invalidate()
        leaveTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            Task { @MainActor in Main.delegate.checkMouse() }
        }
    }
}

@main
enum Main {
    @MainActor static let delegate = AppDelegate()

    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)   // no Dock icon
        app.delegate = delegate
        app.run()
    }
}
