import AppKit
import AVFoundation
import ServiceManagement
import ShotNamerCore

@MainActor
final class AppModel: ObservableObject {
    @Published var recent: [URL] = []
    @Published var status: String?

    @Published private(set) var folder: URL
    private let fixedFolder: Bool // SHOTNAMER_FOLDER set: never follow the system setting
    private let log: UndoLog
    private var history = AppHistory()
    private var titles = AppHistory(capacity: 600) // window title over time; "" = none
    private var lastTitle: String?
    private var urls = AppHistory(capacity: 600) // browser domain over time; "" = none
    private var lastURL: String?
    private var urlDenied: Set<String> = [] // browsers that refused Automation; the others still work
    private var ticks = 0
    private var sampling = false
    private let sampler = DispatchQueue(label: "shotnamer.sampler") // serial: NSAppleScript must not run concurrently
    private let backupDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ShotNamer/Originals", isDirectory: true)
    private var written: Set<String> = [] // files this app produced; never process them again
    private var watcher: FolderWatcher?
    private var inFlight = 0 // renames running; the updater waits for 0 before it swaps the app
    private(set) lazy var updater = Updater(isBusy: { [unowned self] in self.inFlight > 0 })
    private let ignoredBundles: Set<String> = ["com.apple.screencaptureui", Bundle.main.bundleIdentifier ?? ""]

    init() {
        UserDefaults.standard.register(defaults: ["useOCR": false, "useTitle": true, "useSite": true, "searchable": true, "redact": false, "useBrowserURL": false, "textSites": false, "autoUpdate": true])
        // SHOTNAMER_FOLDER lets tests and debugging point the app at a scratch folder.
        if let p = ProcessInfo.processInfo.environment["SHOTNAMER_FOLDER"] {
            folder = URL(fileURLWithPath: p, isDirectory: true); fixedFolder = true
        } else {
            folder = Renamer.screenshotFolder(); fixedFolder = false
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ShotNamer", isDirectory: true)
        log = UndoLog(url: support.appendingPathComponent("renames.json"))

        // Seed with the current app, then follow activations.
        if let front = NSWorkspace.shared.frontmostApplication { note(front) }
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] n in
            guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.note(app) }
        }

        if UserDefaults.standard.bool(forKey: "useTitle"), !WindowTitle.isTrusted { WindowTitle.requestPermission() }
        // Sample the focused window title once a second so the right one is known at capture time.
        let timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.5 // lets macOS batch the wake-ups with other work: saves battery


        Redactor.purgeBackups(in: backupDir) // originals hold the redacted secrets: keep them 7 days only
        startWatching()
        updater.startSchedule { [weak self] msg in self?.status = msg }
    }

    private func startWatching() {
        watcher = FolderWatcher(folder: folder) { [weak self] url in
            Task { @MainActor in await self?.handle(url) }
        }
        if watcher?.start() != true {
            watcher = nil
            status = "Can't read \(folder.lastPathComponent). Allow folder access in System Settings › Privacy & Security."
        } else if status?.hasPrefix("Can't read") == true {
            status = nil
        }
    }

    private func tick() {
        sampleTitle()
        ticks += 1
        guard ticks % 10 == 0 else { return }
        // The save location can change in the ⌘⇧5 options; a failed start (no permission yet) is retried.
        let now = fixedFolder ? folder : Renamer.screenshotFolder()
        if now != folder { folder = now; startWatching() } else if watcher?.isAlive != true { startWatching() } // never started, or the folder vanished
        if ticks % 3600 == 0 { Redactor.purgeBackups(in: backupDir) } // hourly: the app can run for weeks
    }

    private func note(_ app: NSRunningApplication) {
        guard let name = app.localizedName, !ignoredBundles.contains(app.bundleIdentifier ?? "") else { return }
        history.record(name: name, at: Date())
    }

    /// Once a second: what the front app's window title and (opt-in) browser address are. The slow calls
    /// (Accessibility, AppleScript) run on a background queue so a hung app can't freeze the menu bar; a sample
    /// is skipped while the previous one is still running.
    private func sampleTitle() {
        let defaults = UserDefaults.standard
        let wantURL = defaults.bool(forKey: "useBrowserURL"), wantTitle = defaults.bool(forKey: "useTitle")
        guard !sampling, wantURL || wantTitle,
              let app = NSWorkspace.shared.frontmostApplication, let name = app.localizedName,
              let bid = app.bundleIdentifier, !ignoredBundles.contains(bid) else { return }
        let pid = app.processIdentifier, at = Date()
        let askBrowser = wantURL && BrowserURL.supported[bid] != nil && !urlDenied.contains(bid)
        sampling = true
        sampler.async {
            let url: BrowserURL.Result = askBrowser ? BrowserURL.current(bundleID: bid) : .none
            let title = wantTitle ? (WindowTitle.focused(pid: pid, appName: name) ?? "") : nil
            Task { @MainActor in
                self.sampling = false
                if wantURL { self.record(url: url, bundle: bid, appName: name, at: at) }
                if let title, title != self.lastTitle { self.lastTitle = title; self.titles.record(name: title, at: at) }
            }
        }
    }

    private func record(url: BrowserURL.Result, bundle: String, appName: String, at: Date) {
        var domain = "" // any other app in front (e.g. Firefox): the last browser's page is no longer what is shown
        switch url {
        case .url(let u): domain = SiteDetector.domain(ofURL: u) ?? ""
        case .none: break
        case .denied:
            urlDenied.insert(bundle)
            status = "Allow ShotNamer to control \(appName) in Privacy & Security › Automation to read page addresses."
        }
        guard domain != lastURL else { return }
        lastURL = domain
        urls.record(name: domain, at: at)
    }

    private func handle(_ url: URL) async {
        inFlight += 1
        defer { inFlight -= 1 }
        guard !UserDefaults.standard.bool(forKey: "paused"), await waitUntilStable(url) else { return }
        // Checked after the wait: our own rename finishes (and is recorded) well within it.
        guard !written.contains(url.path) else { return }
        let date = Renamer.captureDate(of: url)
        let app = history.app(at: date)
        let title = UserDefaults.standard.bool(forKey: "useTitle") ? titles.app(at: date) : nil
        let useOCR = UserDefaults.standard.bool(forKey: "useOCR")
        let useSite = UserDefaults.standard.bool(forKey: "useSite")
        let template = UserDefaults.standard.string(forKey: "nameTemplate") ?? Template.defaultName
        let sort = SortMode(rawValue: UserDefaults.standard.string(forKey: "sortMode") ?? "") ?? .off
        let sortPath = UserDefaults.standard.string(forKey: "sortRoot") ?? ""
        let sortRoot = sortPath.isEmpty || sort == .off ? nil : URL(fileURLWithPath: sortPath, isDirectory: true)
        let searchable = UserDefaults.standard.bool(forKey: "searchable")
        let redact = UserDefaults.standard.bool(forKey: "redact")
        let backups = self.backupDir
        let knownSite = UserDefaults.standard.bool(forKey: "useBrowserURL") ? urls.app(at: date).flatMap { $0.isEmpty ? nil : $0 } : nil
        let textSites = UserDefaults.standard.bool(forKey: "textSites")
        let log = self.log
        let note = RedactionNote()
        do {
            // OCR is slow; keep it off the main thread.
            let new = try await Task.detached {
                try Renamer.rename(url, date: date, app: app, title: title, useSite: useSite, useOCR: useOCR, template: template,
                                      sort: sort, sortRoot: sortRoot, searchable: searchable, redact: redact, backupDir: backups,
                                      onRedacted: { note.kinds = $0 },
                                      knownSite: knownSite, textSites: textSites, log: log)
            }.value
            written.insert(new.path)
            status = note.kinds.isEmpty ? nil : "Blacked out: \(note.kinds.joined(separator: ", "))"
            recent = Array(([new] + recent).prefix(5))
        } catch {
            status = "Rename failed: \(error.localizedDescription)"
        }
    }

    /// macOS may still be writing the file when it appears; wait until its size stops changing.
    /// A recording must also be a finished, playable movie (its index is written last) and stay unchanged longer.
    private func waitUntilStable(_ url: URL) async -> Bool {
        let video = FileNamer.isVideo(url)
        let needed = video ? 3 : 1
        var last = -1, same = 0
        for _ in 0..<(video ? 600 : 20) { // videos: up to 10 min of recording
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.intValue ?? -1 // .size is UInt64, `as? Int` would fail
            same = (size > 0 && size == last) ? same + 1 : 0
            last = size
            if same >= needed {
                if !video { return true }
                if let d = try? await AVURLAsset(url: url).load(.duration), d.seconds > 0 { return true }
                same = 0
            }
            try? await Task.sleep(for: .milliseconds(video ? 1000 : 500))
        }
        return false
    }

    func checkForUpdates() {
        status = "Checking for updates…"
        Task { status = await updater.check(manual: true) }
    }

    func undoLast() {
        do {
            if let restored = try Renamer.undoLast(log: log) {
                written.insert(restored.path) // it reappears under its screenshot name; don't rename it again
                recent.removeAll { !FileManager.default.fileExists(atPath: $0.path) }
                status = "Restored \(restored.lastPathComponent)"
            } else {
                status = "Nothing to undo"
            }
        } catch {
            status = "Undo failed: \(error.localizedDescription)"
        }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                status = "Launch at login failed (move the app to /Applications first): \(error.localizedDescription)"
            }
            objectWillChange.send()
        }
    }
}

/// Set from the rename task (off the main thread), read after it returns: per screenshot, no shared state.
private final class RedactionNote: @unchecked Sendable { var kinds: [String] = [] }
