import AppKit
import AVFoundation
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var settings = HostSettings.load()
    private let audio = AudioIO()
    private var plugin: PluginHost?
    private var pluginWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private let model = SettingsModel()
    private var knownDeviceUIDs: Set<String> = []
    private var viewObservers: [Any] = []
    private var saveTimer: Timer?
    private var meterTimer: Timer?
    private var meterInput: Float = 0
    private var meterOutput: Float = 0

    private static let setupDoneKey = "setupDone"
    private static let windowTopLeftKey = "windowTopLeft"
    private var setupDone: Bool {
        get { UserDefaults.standard.bool(forKey: Self.setupDoneKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.setupDoneKey) }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        model.onApply = { [weak self] in self?.apply($0) }

        if settings.plugin == nil {
            settings.plugin = PluginHost.installedEffects().first { $0.name.localizedCaseInsensitiveContains("Helix") }
        }
        if !setupDone && settings.outputDeviceUID == nil {
            settings.outputDeviceUID = AudioDevices.defaultDeviceUID(input: false)
        }

        knownDeviceUIDs = Set(AudioDevices.all().map(\.uid))
        AudioDevices.observeDeviceList { [weak self] in self?.devicesChanged() }

        saveTimer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { [weak self] _ in
            self?.plugin?.saveState()
        }

        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            self?.updateMeters()
        }

        loadPlugin()
        if !setupDone { showSettings(nil) }
    }

    func applicationWillTerminate(_ notification: Notification) {
        plugin?.saveState()
        audio.stop()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        pluginWindow?.makeKeyAndOrderFront(nil)
        return true
    }

    // MARK: Plugin

    private func loadPlugin() {
        guard let id = settings.plugin else {
            model.status = "Choose a plugin"
            showSettings(nil)
            return
        }
        PluginHost.load(id) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let host):
                self.plugin = host
                self.showPluginWindow(host)
                if self.setupDone { self.startAudio() }
            case .failure(let error):
                self.model.status = "Could not load \(id.name): \(error.localizedDescription)"
                self.showSettings(nil)
            }
        }
    }

    private func showPluginWindow(_ host: PluginHost) {
        host.requestView { [weak self] view in
            guard let self else { return }
            let content = view ?? Self.placeholder("\(host.id.name) has no editor window")
            let window = self.pluginWindow ?? self.makePluginWindow()
            window.title = host.id.name.components(separatedBy: ": ").last ?? host.id.name

            self.viewObservers.removeAll()
            content.postsFrameChangedNotifications = true
            self.viewObservers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: content, queue: .main
            ) { [weak self] _ in self?.fitWindow(to: content.frame.size) })
            if let vc = host.viewController {
                self.viewObservers.append(vc.observe(\.preferredContentSize) { [weak self] vc, _ in
                    DispatchQueue.main.async { self?.fitWindow(to: vc.preferredContentSize) }
                })
            }

            let size = content.frame.size
            window.contentView = content
            self.fitWindow(to: size)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    private func makePluginWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        if let s = UserDefaults.standard.string(forKey: Self.windowTopLeftKey) {
            window.setFrameTopLeftPoint(NSPointFromString(s))
        } else {
            window.center()
        }
        pluginWindow = window
        return window
    }

    /// Resizes the window to the plugin's size, keeping its top-left corner in place.
    private func fitWindow(to size: NSSize) {
        guard let window = pluginWindow, size.width > 0, size.height > 0,
              window.contentLayoutRect.size != size else { return }
        let old = window.frame
        var frame = window.frameRect(forContentRect: NSRect(origin: .zero, size: size))
        frame.origin = NSPoint(x: old.minX, y: old.maxY - frame.height)
        window.setFrame(frame, display: true)
    }

    private static func placeholder(_ text: String) -> NSView {
        let label = NSTextField(labelWithString: text)
        label.frame = NSRect(x: 20, y: 20, width: 360, height: 40)
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 80))
        view.addSubview(label)
        return view
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? NSWindow) === pluginWindow { NSApp.terminate(nil) }
    }

    func windowDidMove(_ notification: Notification) {
        guard let window = pluginWindow, (notification.object as? NSWindow) === window else { return }
        let topLeft = NSPoint(x: window.frame.minX, y: window.frame.maxY)
        UserDefaults.standard.set(NSStringFromPoint(topLeft), forKey: Self.windowTopLeftKey)
    }

    // MARK: Audio

    private func startAudio() {
        guard let plugin else { return }
        hostLog("Starting audio; microphone permission \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue)")
        if settings.inputDeviceUID != nil {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    DispatchQueue.main.async { self.startAudio() }
                }
                return
            case .denied, .restricted:
                model.status = "Input is silent: allow SoloHost in System Settings > Privacy & Security > Microphone."
            default:
                break
            }
        }
        do {
            try audio.start(settings: settings, plugin: plugin)
            logLevelsSoon()
            if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized || settings.inputDeviceUID == nil {
                model.status = audio.statusText
            }
        } catch {
            model.status = audio.statusText
            hostLog("Start failed: \(error.localizedDescription)")
        }
    }

    /// Updates the meters, and explains a silent input when we know why.
    private func updateMeters() {
        let peaks = audio.takePeaks()
        // Rise instantly, fall at about 30 dB per second (1 dB per 30 Hz tick).
        let release: Float = 0.891
        meterInput = max(peaks.input, meterInput * release)
        meterOutput = max(peaks.output, meterOutput * release)
        guard settingsWindow?.isVisible == true else { return }
        model.inputLevel = meterInput
        model.outputLevel = meterOutput

        var note = ""
        if audio.isRunning && settings.inputDeviceUID != nil {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .denied, .restricted:
                note = "macOS is blocking input. Allow SoloHost in System Settings > Privacy & Security > Microphone, then quit and reopen it."
            case .notDetermined:
                note = "SoloHost has not been given microphone access yet."
            default:
                if peaks.inputStatus != noErr { note = "Reading the input failed (error \(peaks.inputStatus))." }
            }
        }
        model.levelNote = note
    }

    private func logLevelsSoon() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, self.audio.isRunning else { return }
            let auth = AVCaptureDevice.authorizationStatus(for: .audio).rawValue
            hostLog("\(self.audio.statusText); mic auth \(auth); input peak \(self.meterInput); output peak \(self.meterOutput); \(self.audio.debugText)")
        }
    }

    private func devicesChanged() {
        let devices = AudioDevices.all()
        let uids = Set(devices.map(\.uid))
        guard uids != knownDeviceUIDs else { return }
        knownDeviceUIDs = uids
        model.devices = devices

        let needed = [settings.inputDeviceUID, settings.outputDeviceUID].compactMap { $0 }
        let allPresent = needed.allSatisfy { uids.contains($0) }
        if audio.isRunning && !allPresent {
            audio.stop()
            model.status = "Waiting for the audio device to come back"
        } else if !audio.isRunning && allPresent && setupDone {
            startAudio()
        }
    }

    // MARK: Settings

    @objc private func showSettings(_ sender: Any?) {
        model.draft = settings
        model.devices = AudioDevices.all()
        model.plugins = PluginHost.installedEffects()
        if audio.isRunning { model.status = audio.statusText }

        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(model: model)))
            window.title = "Audio Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            settingsWindow = window
        }
        settingsWindow?.center()
        settingsWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func apply(_ new: HostSettings) {
        let pluginChanged = new.plugin != settings.plugin
        settings = new
        settings.save()
        setupDone = true

        if pluginChanged || plugin == nil {
            audio.stop()
            plugin?.saveState()
            plugin = nil
            loadPlugin()
        } else {
            startAudio()
        }
    }

    // MARK: Menu

    private func buildMenu() {
        let main = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About SoloHost", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        let settingsItem = appMenu.addItem(withTitle: "Audio Settings…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Hide SoloHost", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit SoloHost", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "", action: nil, keyEquivalent: "").submenu = appMenu

        // Lets text fields inside the plugin use copy and paste.
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = editMenu

        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = main
    }
}
