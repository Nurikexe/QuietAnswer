// QuietAnswer — a menu-bar helper that sends a screenshot (or a typed question)
// to DeepSeek and shows a short answer in a small floating panel.
//
// Hotkeys (work from any app):
//   ⌃⌥Space  capture the screen under the mouse and answer the question on it
//   ⌃⌥S      drag-select a region and answer the question in it
//   ⌃⌥⌘ tap  (press and release Control+Option+Command alone) take a photo with the camera and answer the questions in it
//   ⌃⌥T      type a question into the panel
//   ⌃⌥Z      show / hide the panel (latest answer)
//   ⌃⌥H      show / hide the history of all answers
//   ⌃⌥R      clear the history

import Cocoa
import AVFoundation
import Carbon.HIToolbox
import ImageIO
import Security

// MARK: - Settings

let apiURL = "https://api.deepseek.com/chat/completions"
// The flash model is the DeepSeek model that accepts images.
let modelID = "deepseek-flash"
// The key is never stored in this code. It comes from the Keychain ("Set API key…" in the
// menu), or from a .env-style file you point the app at once with:
//   defaults write local.quietanswer keyFile /path/to/.env
let keyName = "DEEPSEEK_API_KEY"
var keyFile: String? { UserDefaults.standard.string(forKey: "keyFile") }

let systemPrompt = """
You are helping a teacher during a live class. They need answers quickly.
If a screenshot or a camera photo is attached, find every question, task or exercise on it and answer all of them, \
in the order they appear. If the teacher typed a question, answer that.
Give only the answers: no explanation, no reasoning, no working, no preamble, no restating the question.
One question: reply with just the answer. Several questions: one line each, starting with the \
question's own number or letter if it has one, otherwise 1., 2., 3.
For multiple choice give the option letter and its text. Keep each answer as short as it can be \
while still being complete and correct.
Reply in the language the questions are written in. Plain text only, no markdown.
If you are not sure of an answer, put "?" after it. If there is no readable question in the image, \
say that in one line.
"""

// MARK: - Keychain

enum KeyStore {
    static let base: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "QuietAnswer",
        kSecAttrAccount as String: "deepseek-api-key",
    ]
    static func load() -> String? { fromKeychain() ?? fromFile() }
    static func fromFile() -> String? {
        guard let keyFile, let text = try? String(contentsOfFile: keyFile, encoding: .utf8) else { return nil }
        for line in text.split(separator: "\n") {
            let l = line.trimmingCharacters(in: .whitespaces)
            guard l.hasPrefix(keyName + "=") else { continue }
            let v = l.dropFirst(keyName.count + 1)
                .trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
            return v.isEmpty ? nil : v
        }
        return nil
    }
    static func fromKeychain() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess,
              let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    static func save(_ key: String) {
        SecItemDelete(base as CFDictionary)
        var q = base
        q[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(q as CFDictionary, nil)
    }
}

// MARK: - Camera

/// How a camera photo is corrected before it is sent.
enum Flip: Int { case none, mirror, vertical, rotate180 }

/// The "Camera image" menu choices. Auto sends the photo both as taken and mirrored and lets the
/// model read whichever one is legible, so a mirrored camera needs no setting.
let cameraModes = ["Auto (as taken + mirrored)", "As taken", "Mirrored (flip left-right)",
                   "Upside down (flip top-bottom)", "Rotated 180°"]

/// Takes one still photo with the default camera, with no preview window.
final class Camera: NSObject, AVCapturePhotoCaptureDelegate {
    private let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "quietanswer.camera")
    private var done: ((Data?) -> Void)?

    func snap(_ done: @escaping (Data?) -> Void) {
        queue.async {
            guard self.done == nil else { return } // a photo is already being taken
            self.done = done
            if self.session.inputs.isEmpty {
                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input), self.session.canAddOutput(self.output) else {
                    return self.finish(nil)
                }
                self.session.beginConfiguration()
                self.session.sessionPreset = .photo
                self.session.addInput(input)
                self.session.addOutput(self.output)
                self.session.commitConfiguration()
            }
            self.session.startRunning()
            Thread.sleep(forTimeInterval: 1.2) // let exposure and focus settle
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        queue.async { self.finish(data) }
    }

    private func finish(_ data: Data?) {
        if session.isRunning { session.stopRunning() } // turns the camera light off again
        let cb = done
        done = nil
        DispatchQueue.main.async { cb?(data) }
    }
}

// MARK: - Panel

final class KeyPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Hotkeys

func hotKeyHandler(_: EventHandlerCallRef?, _ event: EventRef?, _: UnsafeMutableRawPointer?) -> OSStatus {
    var hk = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                      nil, MemoryLayout<EventHotKeyID>.size, nil, &hk)
    let id = hk.id
    DispatchQueue.main.async {
        (NSApp.delegate as? AppDelegate)?.hotKey(id)
    }
    return noErr
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    var panel: KeyPanel!
    var textView: NSTextView!
    var field: NSTextField!
    var task: Task<Void, Never>?
    var selfTest = false
    let camera = Camera()
    var cameraMode: Int {
        get { UserDefaults.standard.integer(forKey: "cameraMode") }
        set { UserDefaults.standard.set(newValue, forKey: "cameraMode") }
    }
    var hotKeyRefs: [EventHotKeyRef?] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        buildMainMenu()
        buildStatusItem()
        buildPanel()
        registerHotKeys()
        watchModifierTap()
        // `QuietAnswer --ask "question"` answers once in the terminal and exits (for checking the setup).
        if let i = CommandLine.arguments.firstIndex(of: "--ask"), i + 1 < CommandLine.arguments.count {
            selfTest = true
            ask(question: CommandLine.arguments[i + 1], jpeg: nil, source: "Typed: \(CommandLine.arguments[i + 1])")
            return
        }
        if !CGPreflightScreenCaptureAccess() { CGRequestScreenCaptureAccess() }
        if KeyStore.load() == nil {
            show("No DeepSeek API key found. Set one from the menu-bar icon (◦).")
        } else {
            show("Ready.\n⌃⌥Space  whole screen\n⌃⌥S  select a region\ntap ⌃⌥⌘  camera photo\n⌃⌥T  type a question\n⌃⌥Z  hide / show\n⌃⌥H  answer history\n⌃⌥R  clear history")
        }
    }

    // An Edit menu so ⌘V / ⌘C work in the key dialog and the question field.
    func buildMainMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "◦"
        let menu = NSMenu()
        menu.addItem(withTitle: "Answer from screen  ⌃⌥Space", action: #selector(captureScreen), keyEquivalent: "")
        menu.addItem(withTitle: "Answer from region  ⌃⌥S", action: #selector(captureRegion), keyEquivalent: "")
        menu.addItem(withTitle: "Answer from camera photo  tap ⌃⌥⌘", action: #selector(capturePhoto), keyEquivalent: "")
        menu.addItem(withTitle: "Type a question  ⌃⌥T", action: #selector(focusField), keyEquivalent: "")
        menu.addItem(withTitle: "Show / hide panel  ⌃⌥Z", action: #selector(togglePanel), keyEquivalent: "")
        menu.addItem(withTitle: "Answer history  ⌃⌥H", action: #selector(toggleHistory), keyEquivalent: "")
        menu.addItem(withTitle: "Clear history  ⌃⌥R", action: #selector(clearHistory), keyEquivalent: "")
        menu.addItem(.separator())
        let camItem = NSMenuItem(title: "Camera image", action: nil, keyEquivalent: "")
        let camMenu = NSMenu()
        for (i, title) in cameraModes.enumerated() {
            let it = NSMenuItem(title: title, action: #selector(pickCameraMode(_:)), keyEquivalent: "")
            it.tag = i
            it.state = i == cameraMode ? .on : .off
            camMenu.addItem(it)
        }
        camItem.submenu = camMenu
        menu.addItem(camItem)
        menu.addItem(withTitle: "Set API key…", action: #selector(askForKey), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        statusItem.menu = menu
    }

    func buildPanel() {
        let size = NSSize(width: 380, height: 230)
        let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(x: vis.maxX - size.width - 16, y: vis.minY + 16)
        panel = KeyPanel(contentRect: NSRect(origin: origin, size: size),
                         styleMask: [.borderless, .nonactivatingPanel, .resizable],
                         backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        // Ask macOS to leave this window out of screen sharing and recordings.
        panel.sharingType = .none

        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .hudWindow
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 12
        bg.layer?.masksToBounds = true
        bg.autoresizingMask = [.width, .height]

        field = NSTextField(frame: NSRect(x: 10, y: 10, width: size.width - 20, height: 24))
        field.placeholderString = "Type a question and press Return"
        field.font = .systemFont(ofSize: 13)
        field.bezelStyle = .roundedBezel
        field.autoresizingMask = [.width, .maxYMargin]
        field.target = self
        field.action = #selector(submitField)

        let scroll = NSScrollView(frame: NSRect(x: 10, y: 42, width: size.width - 20, height: size.height - 52))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        textView = NSTextView(frame: scroll.bounds)
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = false
        textView.textColor = .white
        textView.font = .systemFont(ofSize: 14)
        textView.autoresizingMask = [.width]
        textView.textContainerInset = NSSize(width: 2, height: 4)
        scroll.documentView = textView

        bg.addSubview(scroll)
        bg.addSubview(field)
        panel.contentView = bg
    }

    func registerHotKeys() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), hotKeyHandler, 1, &spec, nil, nil)
        let mods = UInt32(controlKey | optionKey)
        let keys: [(Int, UInt32)] = [(kVK_Space, 1), (kVK_ANSI_S, 2), (kVK_ANSI_T, 3), (kVK_ANSI_Z, 4), (kVK_ANSI_H, 5), (kVK_ANSI_R, 6)]
        for (code, id) in keys {
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(code), mods, EventHotKeyID(signature: OSType(0x51414E53), id: id),
                                GetApplicationEventTarget(), 0, &ref)
            hotKeyRefs.append(ref)
        }
    }

    // Control+Option+Command pressed and released on their own, quickly, takes a camera photo.
    // It fires on release, and any key press macOS lets us see in between cancels it, so
    // other apps' ⌃⌥⌘ shortcuts do not take a photo.
    var modTapArmed = false
    var modTapStart = Date()
    var modMonitor: Any?

    func watchModifierTap() {
        modMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { [weak self] e in
            guard let self else { return }
            if e.type == .keyDown { self.modTapArmed = false; return }
            let flags = e.modifierFlags.intersection([.control, .option, .command, .shift])
            let combo: NSEvent.ModifierFlags = [.control, .option, .command]
            if flags == combo {
                self.modTapArmed = true
                self.modTapStart = Date()
            } else if self.modTapArmed, flags.isSubset(of: combo) {
                // One of the three keys was released with nothing else pressed in between.
                self.modTapArmed = false
                if Date().timeIntervalSince(self.modTapStart) < 0.6 { self.capturePhoto() }
            } else {
                self.modTapArmed = false
            }
        }
    }

    func hotKey(_ id: UInt32) {
        modTapArmed = false // a full shortcut was pressed, not a tap
        switch id {
        case 1: captureScreen()
        case 2: captureRegion()
        case 3: focusField()
        case 4: togglePanel()
        case 5: toggleHistory()
        case 6: clearHistory()
        default: break
        }
    }

    // MARK: Actions

    /// ⌃⌥Z: the latest answer. If the panel is showing history, switches back to the latest answer.
    @objc func togglePanel() {
        if panel.isVisible && !showingHistory {
            panel.orderOut(nil)
        } else {
            showingHistory = false
            textView.string = latest
            textView.scrollToBeginningOfDocument(nil)
            panel.orderFrontRegardless()
            if statusItem.button?.title == "●" { setDot("◦") }
        }
    }

    /// ⌃⌥H: every answer so far, newest first.
    @objc func toggleHistory() {
        if panel.isVisible && showingHistory {
            panel.orderOut(nil)
            showingHistory = false
            textView.string = latest
        } else {
            showingHistory = true
            textView.string = historyText()
            textView.scrollToBeginningOfDocument(nil)
            panel.orderFrontRegardless()
        }
    }

    @objc func clearHistory() {
        history = []
        saveHistory()
        if showingHistory { textView.string = historyText() }
    }

    // MARK: History

    struct Entry: Codable {
        let date: Date
        let source: String
        let answer: String
    }

    static let historyURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietAnswer")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.json")
    }()

    lazy var history: [Entry] = {
        guard let data = try? Data(contentsOf: Self.historyURL) else { return [] }
        return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }()

    func saveHistory() {
        if let data = try? JSONEncoder().encode(history) {
            try? data.write(to: Self.historyURL, options: .atomic)
        }
    }

    func addHistory(source: String, answer: String) {
        history.append(Entry(date: Date(), source: source, answer: answer))
        if history.count > 300 { history.removeFirst(history.count - 300) } // keep the newest 300
        saveHistory()
        if showingHistory { textView.string = historyText() }
    }

    func historyText() -> String {
        if history.isEmpty { return "No answers yet." }
        let f = DateFormatter()
        f.dateFormat = "d MMM HH:mm"
        return history.reversed().map { "— \(f.string(from: $0.date)) · \($0.source) —\n\($0.answer)" }
            .joined(separator: "\n\n")
    }

    func setDot(_ s: String) { statusItem.button?.title = s }

    @objc func focusField() {
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(field)
    }

    @objc func submitField() {
        let q = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        field.stringValue = ""
        ask(question: q, jpeg: nil, source: "Typed: \(q)")
    }

    @objc func pickCameraMode(_ sender: NSMenuItem) {
        cameraMode = sender.tag
        sender.menu?.items.forEach { $0.state = $0 == sender ? .on : .off }
    }

    @objc func askForKey() {
        let alert = NSAlert()
        alert.messageText = "DeepSeek API key"
        alert.informativeText = "Paste your key from platform.deepseek.com. It is stored in your Mac's Keychain."
        let input = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        alert.accessoryView = input
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.sharingType = .none
        alert.window.initialFirstResponder = input
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let key = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                KeyStore.save(key)
                show("Key saved. Press ⌃⌥Space to try it.")
            }
        }
    }

    @objc func captureScreen() {
        guard CGPreflightScreenCaptureAccess() else { return needPermission() }
        // Display under the mouse; screencapture numbers displays from 1 (main).
        let mouse = NSEvent.mouseLocation
        let idx = (NSScreen.screens.firstIndex { $0.frame.contains(mouse) } ?? 0) + 1
        capture(args: ["-x", "-D", "\(idx)"])
    }

    @objc func captureRegion() {
        guard CGPreflightScreenCaptureAccess() else { return needPermission() }
        capture(args: ["-x", "-i"])
    }

    @objc func capturePhoto() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setDot("◌")
            camera.snap { data in
                let mode = self.cameraMode
                let src = data.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }
                // Modes 1...4 map onto Flip 0...3; Auto (0) sends the photo as taken plus a mirrored copy.
                let first = Self.jpeg(from: src, flip: mode == 0 ? .none : Flip(rawValue: mode - 1) ?? .none)
                guard let jpeg = first else {
                    self.setDot("◦")
                    self.show("Could not take a photo. Check that a camera is connected and not in use.")
                    return
                }
                if mode == 0 {
                    self.ask(question: "These two images are the same camera photo: one as taken, one mirrored left-right. "
                             + "Read whichever one has text the right way round (it may also be upside down) "
                             + "and answer every question in it once. Answers only.",
                             jpeg: jpeg, also: Self.jpeg(from: src, flip: .mirror), source: "Photo")
                } else {
                    self.ask(question: "Answer every question shown in this photo. Answers only.", jpeg: jpeg, source: "Photo")
                }
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { if ok { self.capturePhoto() } }
            }
        default:
            show("Camera permission is needed.\nSystem Settings → Privacy & Security → Camera → turn on QuietAnswer.")
        }
    }

    func needPermission() {
        CGRequestScreenCaptureAccess()
        show("Screen Recording permission is needed.\nSystem Settings → Privacy & Security → Screen & System Audio Recording → turn on QuietAnswer, then quit and reopen it.")
    }

    func capture(args: [String]) {
        let path = NSTemporaryDirectory() + "quietanswer-\(UUID().uuidString).png"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = args + [path]
        p.terminationHandler = { _ in
            let jpeg = Self.jpeg(fromFile: path)
            try? FileManager.default.removeItem(atPath: path)
            DispatchQueue.main.async {
                guard let jpeg else { return } // cancelled with Esc
                self.ask(question: nil, jpeg: jpeg)
            }
        }
        do { try p.run() } catch { show("Could not take a screenshot: \(error.localizedDescription)") }
    }

    static func jpeg(fromFile path: String) -> Data? {
        jpeg(from: CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
    }

    /// Downscales to at most 2400 px on the long side and re-encodes as JPEG.
    static func jpeg(from source: CGImageSource?, flip: Flip = .none) -> Data? {
        guard let src = source else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: 2400,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard var img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        if flip != .none, let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) {
            let (w, h) = (CGFloat(img.width), CGFloat(img.height))
            let sx: CGFloat = flip == .vertical ? 1 : -1      // mirror and 180° both flip left-right
            let sy: CGFloat = flip == .mirror ? 1 : -1        // vertical and 180° both flip top-bottom
            ctx.translateBy(x: sx < 0 ? w : 0, y: sy < 0 ? h : 0)
            ctx.scaleBy(x: sx, y: sy)
            ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            if let flipped = ctx.makeImage() { img = flipped }
        }
        return NSBitmapImageRep(cgImage: img).representation(using: .jpeg, properties: [.compressionFactor: 0.8])
    }

    // MARK: DeepSeek

    /// The latest answer or status line. The panel shows it unless it is showing history.
    var latest = "" {
        didSet { if !showingHistory { textView.string = latest } }
    }
    var showingHistory = false

    func show(_ text: String) {
        latest = text
        if !showingHistory { textView.scrollToBeginningOfDocument(nil) }
    }

    func ask(question: String?, jpeg: Data?, also second: Data? = nil, source: String = "Screen") {
        guard let key = KeyStore.load() else {
            show("No API key yet. Menu-bar icon (◦) → Set API key…")
            return
        }
        // The panel is not brought forward here: it appears only on ⌃⌥Z.
        // The menu-bar dot shows progress instead: ◌ working, ● answer ready.
        show("…")
        setDot("◌")
        task?.cancel()
        task = Task { @MainActor in
            do {
                try await self.stream(key: key, question: question, jpegs: [jpeg, second].compactMap { $0 }, source: source)
            } catch is CancellationError {
            } catch {
                if (error as? URLError)?.code != .cancelled {
                    self.show("Error: \(error.localizedDescription)")
                }
            }
            if !Task.isCancelled { self.setDot(self.panel.isVisible ? "◦" : "●") }
            if self.selfTest {
                print(self.latest)
                NSApp.terminate(nil)
            }
        }
    }

    @MainActor
    func stream(key: String, question: String?, jpegs: [Data], source: String) async throws {
        var content: [[String: Any]] = []
        for jpeg in jpegs {
            content.append(["type": "image_url",
                            "image_url": ["url": "data:image/jpeg;base64," + jpeg.base64EncodedString()]])
        }
        content.append(["type": "text",
                        "text": question ?? "Answer every question shown on this screenshot. Answers only."])

        let body: [String: Any] = [
            "model": modelID,
            "max_tokens": 4000,
            "stream": true,
            "reasoning_effort": "low",
            "messages": [["role": "system", "content": systemPrompt],
                         ["role": "user", "content": content]],
        ]
        var req = URLRequest(url: URL(string: apiURL)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 120
        req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status != 200 {
            var data = Data()
            for try await b in bytes { data.append(b) }
            let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let msg = (obj?["error"] as? [String: Any])?["message"] as? String
            show("API error \(status): \(msg ?? String(data: data, encoding: .utf8) ?? "unknown")")
            return
        }

        var answer = ""
        for try await line in bytes.lines {
            guard line.hasPrefix("data:") else { continue }
            let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let ev = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { continue }
            if let err = ev["error"] as? [String: Any] {
                let msg = err["message"] as? String ?? "unknown"
                show(answer.isEmpty ? "API error: \(msg)" : answer + "\n\n[interrupted: \(msg)]")
                continue
            }
            guard let choice = (ev["choices"] as? [[String: Any]])?.first,
                  let delta = choice["delta"] as? [String: Any],
                  let t = delta["content"] as? String, !t.isEmpty else { continue }
            answer += t
            latest = answer
        }
        if answer.isEmpty {
            if latest == "…" { show("No answer came back. Try again.") }
        } else {
            addHistory(source: source, answer: answer)
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
