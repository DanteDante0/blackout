import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation

// MARK: - SkyLight CGSConfigureDisplayEnabled

private typealias CGSConfigureDisplayEnabledFunc =
  @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

private let skyLightHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
private let cgsConfigureDisplayEnabled: CGSConfigureDisplayEnabledFunc? = {
  guard let handle = skyLightHandle, let sym = dlsym(handle, "CGSConfigureDisplayEnabled") else {
    return nil
  }
  return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFunc.self)
}()

private func setDisplayEnabled(_ id: CGDirectDisplayID, enabled: Bool) -> Bool {
  guard let configure = cgsConfigureDisplayEnabled else { return false }
  var config: CGDisplayConfigRef?
  guard CGBeginDisplayConfiguration(&config) == .success else { return false }
  let err = configure(config, id, enabled)
  guard err == .success else {
    CGCancelDisplayConfiguration(config)
    return false
  }
  return CGCompleteDisplayConfiguration(config, .forSession) == .success
}

// MARK: - CGVirtualDisplay (runtime lookup)

@objc protocol CGVirtualDisplayDescriptorProtocol {
  init()
  var name: String { get set }
  var maxPixelsWide: UInt32 { get set }
  var maxPixelsHigh: UInt32 { get set }
  var sizeInMillimeters: CGSize { get set }
  var productID: UInt32 { get set }
  var vendorID: UInt32 { get set }
  var serialNum: UInt32 { get set }
  var queue: DispatchQueue { get set }
  var redPrimary: CGPoint { get set }
  var greenPrimary: CGPoint { get set }
  var bluePrimary: CGPoint { get set }
  var whitePoint: CGPoint { get set }
}

@objc protocol CGVirtualDisplayModeProtocol {
  init(width: UInt32, height: UInt32, refreshRate: Double)
}

@objc protocol CGVirtualDisplaySettingsProtocol {
  init()
  var hiDPI: UInt32 { get set }
  var modes: [Any] { get set }
}

@objc protocol CGVirtualDisplayProtocol {
  @objc(initWithDescriptor:)
  init?(descriptor: AnyObject)
  @objc(applySettings:)
  func applySettings(_ settings: AnyObject) -> Bool
  var displayID: CGDirectDisplayID { get }
}

final class VirtualDisplay {
  private var instance: AnyObject?
  private(set) var displayID: CGDirectDisplayID?

  var isActive: Bool { instance != nil }

  @discardableResult
  func start() -> CGDirectDisplayID? {
    if let existing = displayID { return existing }
    guard
      let descClass = NSClassFromString("CGVirtualDisplayDescriptor") as? NSObject.Type,
      let modeClass = NSClassFromString("CGVirtualDisplayMode") as? NSObject.Type,
      let settingsClass = NSClassFromString("CGVirtualDisplaySettings") as? NSObject.Type,
      let displayClass = NSClassFromString("CGVirtualDisplay") as? NSObject.Type
    else { return nil }

    let desc = unsafeBitCast(descClass.init(), to: CGVirtualDisplayDescriptorProtocol.self)
    desc.name = "Virtual Main"
    desc.maxPixelsWide = 1920
    desc.maxPixelsHigh = 1080
    desc.sizeInMillimeters = CGSize(width: 600, height: 340)
    desc.vendorID = 0x4453
    desc.productID = 0x5754
    desc.serialNum = 1
    desc.queue = .main
    desc.redPrimary = CGPoint(x: 0.64, y: 0.33)
    desc.greenPrimary = CGPoint(x: 0.30, y: 0.60)
    desc.bluePrimary = CGPoint(x: 0.15, y: 0.06)
    desc.whitePoint = CGPoint(x: 0.3127, y: 0.3290)

    let modeType = unsafeBitCast(modeClass, to: CGVirtualDisplayModeProtocol.Type.self)
    let mode = modeType.init(width: 1920, height: 1080, refreshRate: 60)

    let settings = unsafeBitCast(settingsClass.init(), to: CGVirtualDisplaySettingsProtocol.self)
    settings.hiDPI = 0
    settings.modes = [mode]

    let displayType = unsafeBitCast(displayClass, to: CGVirtualDisplayProtocol.Type.self)
    guard let display = displayType.init(descriptor: desc as AnyObject) else { return nil }
    _ = display.applySettings(settings as AnyObject)
    let id = display.displayID
    instance = display as AnyObject
    displayID = id
    return id
  }

  func stop() {
    instance = nil
    displayID = nil
  }
}

// MARK: - DisplayManager

final class DisplayManager {
  static let shared = DisplayManager()

  private let virtualDisplay = VirtualDisplay()
  private var disconnectedIDs: Set<CGDirectDisplayID> = []
  private(set) var isDisconnected = false

  var onStateChange: (() -> Void)?

  private func onlineDisplayIDs() -> [CGDirectDisplayID] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &ids, &count)
    return Array(ids[..<Int(count)])
  }

  private func ensureMainActive(_ id: CGDirectDisplayID) {
    _ = setDisplayEnabled(id, enabled: true)
    var config: CGDisplayConfigRef?
    if CGBeginDisplayConfiguration(&config) == .success {
      CGConfigureDisplayOrigin(config, id, 0, 0)
      CGCompleteDisplayConfiguration(config, .forSession)
    }
  }

  func disconnectAll() {
    let virtualID = virtualDisplay.start()
    let targets = onlineDisplayIDs().filter { $0 != virtualID }
    guard !targets.isEmpty else { return }

    disconnectedIDs.formUnion(targets)
    isDisconnected = true
    onStateChange?()

    let disableReal = { [weak self] in
      guard let self else { return }
      for id in targets {
        _ = setDisplayEnabled(id, enabled: false)
      }
      if let vid = virtualID {
        self.ensureMainActive(vid)
      }
    }

    if let vid = virtualID {
      ensureMainActive(vid)
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: disableReal)
    } else {
      disableReal()
    }
  }

  func reconnectAll() {
    var ids = disconnectedIDs
    ids.formUnion(onlineDisplayIDs().filter { $0 != virtualDisplay.displayID })
    for id in ids {
      _ = setDisplayEnabled(id, enabled: true)
    }
    disconnectedIDs.removeAll()
    virtualDisplay.stop()
    isDisconnected = false
    onStateChange?()
  }
}

// MARK: - Shortcut model & persistence

struct Shortcut: Codable, Equatable {
  var keyCode: UInt32
  var carbonModifiers: UInt32
  var display: String

  static let defaultDisconnect = Shortcut(keyCode: UInt32(kVK_ANSI_B), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), display: "⌃⌥⌘B")
  static let defaultReconnect = Shortcut(keyCode: UInt32(kVK_ANSI_C), carbonModifiers: UInt32(controlKey | optionKey | cmdKey), display: "⌃⌥⌘C")

  private static let specialKeyNames: [UInt16: String] = [
    UInt16(kVK_F1): "F1", UInt16(kVK_F2): "F2", UInt16(kVK_F3): "F3", UInt16(kVK_F4): "F4",
    UInt16(kVK_F5): "F5", UInt16(kVK_F6): "F6", UInt16(kVK_F7): "F7", UInt16(kVK_F8): "F8",
    UInt16(kVK_F9): "F9", UInt16(kVK_F10): "F10", UInt16(kVK_F11): "F11", UInt16(kVK_F12): "F12",
    UInt16(kVK_F13): "F13", UInt16(kVK_F14): "F14", UInt16(kVK_F15): "F15", UInt16(kVK_F16): "F16",
    UInt16(kVK_F17): "F17", UInt16(kVK_F18): "F18", UInt16(kVK_F19): "F19", UInt16(kVK_F20): "F20",
    UInt16(kVK_Space): "Space", UInt16(kVK_Return): "↩", UInt16(kVK_Tab): "⇥", UInt16(kVK_Delete): "⌫",
    UInt16(kVK_ForwardDelete): "⌦", UInt16(kVK_Home): "Home", UInt16(kVK_End): "End",
    UInt16(kVK_PageUp): "PgUp", UInt16(kVK_PageDown): "PgDn",
    UInt16(kVK_LeftArrow): "←", UInt16(kVK_RightArrow): "→", UInt16(kVK_UpArrow): "↑", UInt16(kVK_DownArrow): "↓",
  ]

  static func from(event: NSEvent) -> Shortcut? {
    let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
    var mods: UInt32 = 0
    var label = ""
    if flags.contains(.control) { mods |= UInt32(controlKey); label += "⌃" }
    if flags.contains(.option) { mods |= UInt32(optionKey); label += "⌥" }
    if flags.contains(.shift) { mods |= UInt32(shiftKey); label += "⇧" }
    if flags.contains(.command) { mods |= UInt32(cmdKey); label += "⌘" }
    let key = specialKeyNames[event.keyCode] ?? (event.charactersIgnoringModifiers ?? "").uppercased()
    guard !key.isEmpty else { return nil }
    return Shortcut(keyCode: UInt32(event.keyCode), carbonModifiers: mods, display: label + key)
  }

  static func load(key: String, fallback: Shortcut) -> Shortcut {
    guard let data = UserDefaults.standard.data(forKey: key),
          let decoded = try? JSONDecoder().decode(Shortcut.self, from: data) else {
      return fallback
    }
    return decoded
  }

  func save(key: String) {
    if let data = try? JSONEncoder().encode(self) {
      UserDefaults.standard.set(data, forKey: key)
    }
  }
}

final class ShortcutRecorderRowView: NSView {
  private let titleLabel: NSTextField
  private let badgeButton: NSButton
  private var isRecording = false
  private var localMonitor: Any?

  var onChange: ((Shortcut) -> Void)?
  var onRecordingStart: (() -> Void)?
  var onRecordingEnd: (() -> Void)?

  var shortcut: Shortcut {
    didSet { if !isRecording { badgeButton.title = shortcut.display } }
  }

  init(title: String, shortcut: Shortcut) {
    self.shortcut = shortcut
    self.titleLabel = NSTextField(labelWithString: title)
    self.badgeButton = NSButton(title: shortcut.display, target: nil, action: nil)
    super.init(frame: NSRect(x: 0, y: 0, width: 250, height: 28))

    titleLabel.font = .menuFont(ofSize: 13)
    titleLabel.frame = NSRect(x: 18, y: 5, width: 130, height: 18)
    addSubview(titleLabel)

    badgeButton.bezelStyle = .rounded
    badgeButton.font = .monospacedSystemFont(ofSize: 11, weight: .medium)
    badgeButton.frame = NSRect(x: 150, y: 3, width: 88, height: 22)
    badgeButton.target = self
    badgeButton.action = #selector(toggleRecording)
    addSubview(badgeButton)
  }

  required init?(coder: NSCoder) { fatalError() }

  @objc private func toggleRecording() {
    if isRecording {
      stopRecording()
    } else {
      startRecording()
    }
  }

  private func modifierPreview(_ flags: NSEvent.ModifierFlags) -> String {
    var s = ""
    if flags.contains(.control) { s += "⌃" }
    if flags.contains(.option) { s += "⌥" }
    if flags.contains(.shift) { s += "⇧" }
    if flags.contains(.command) { s += "⌘" }
    return s.isEmpty ? "Press keys…" : s + "…"
  }

  private func startRecording() {
    isRecording = true
    onRecordingStart?()
    badgeButton.title = "Press keys…"
    localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
      guard let self, self.isRecording else { return event }
      if event.type == .flagsChanged {
        self.badgeButton.title = self.modifierPreview(event.modifierFlags)
        return nil
      }
      if event.keyCode == UInt16(kVK_Escape) {
        self.stopRecording()
        return nil
      }
      if let next = Shortcut.from(event: event) {
        self.shortcut = next
        self.onChange?(next)
        self.stopRecording()
        return nil
      }
      return nil
    }
  }

  func stopRecording() {
    guard isRecording else { return }
    isRecording = false
    if let monitor = localMonitor {
      NSEvent.removeMonitor(monitor)
      localMonitor = nil
    }
    badgeButton.title = shortcut.display
    onRecordingEnd?()
  }
}

// MARK: - AppDelegate (menu bar popover + inline remappable hotkeys)

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
  private var statusItem: NSStatusItem!
  private var popover = NSPopover()
  private var statusLabel: NSTextField!
  private var disconnectButton: NSButton!
  private var reconnectButton: NSButton!
  private var disconnectRow: ShortcutRecorderRowView!
  private var reconnectRow: ShortcutRecorderRowView!
  private var loginItemButton: NSButton!
  private var disconnectHotKey: EventHotKeyRef?
  private var reconnectHotKey: EventHotKeyRef?
  private var handlerInstalled = false

  private var disconnectShortcut = Shortcut.load(key: "disconnectShortcut", fallback: .defaultDisconnect)
  private var reconnectShortcut = Shortcut.load(key: "reconnectShortcut", fallback: .defaultReconnect)

  private let launchAgentURL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/LaunchAgents/local.blackout.plist")

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    statusItem.button?.target = self
    statusItem.button?.action = #selector(togglePopover)

    let vc = NSViewController()
    let root = NSView(frame: NSRect(x: 0, y: 0, width: 256, height: 222))

    statusLabel = NSTextField(labelWithString: "Monitors: On")
    statusLabel.font = .systemFont(ofSize: 12, weight: .semibold)
    statusLabel.textColor = .secondaryLabelColor
    statusLabel.frame = NSRect(x: 16, y: 194, width: 224, height: 18)
    root.addSubview(statusLabel)

    disconnectButton = NSButton(title: "", target: self, action: #selector(disconnect))
    disconnectButton.bezelStyle = .rounded
    disconnectButton.frame = NSRect(x: 14, y: 160, width: 228, height: 26)
    root.addSubview(disconnectButton)

    reconnectButton = NSButton(title: "", target: self, action: #selector(reconnect))
    reconnectButton.bezelStyle = .rounded
    reconnectButton.frame = NSRect(x: 14, y: 130, width: 228, height: 26)
    root.addSubview(reconnectButton)

    let sep1 = NSBox(frame: NSRect(x: 14, y: 120, width: 228, height: 1))
    sep1.boxType = .separator
    root.addSubview(sep1)

    disconnectRow = ShortcutRecorderRowView(title: "Disconnect key", shortcut: disconnectShortcut)
    disconnectRow.frame = NSRect(x: 0, y: 88, width: 256, height: 28)
    disconnectRow.onRecordingStart = { [weak self] in
      self?.reconnectRow.stopRecording()
      self?.unregisterHotKeys()
    }
    disconnectRow.onRecordingEnd = { [weak self] in self?.registerHotKeys() }
    disconnectRow.onChange = { [weak self] shortcut in
      guard let self else { return }
      self.disconnectShortcut = shortcut
      shortcut.save(key: "disconnectShortcut")
      self.updateIcon()
    }
    root.addSubview(disconnectRow)

    reconnectRow = ShortcutRecorderRowView(title: "Reconnect key", shortcut: reconnectShortcut)
    reconnectRow.frame = NSRect(x: 0, y: 60, width: 256, height: 28)
    reconnectRow.onRecordingStart = { [weak self] in
      self?.disconnectRow.stopRecording()
      self?.unregisterHotKeys()
    }
    reconnectRow.onRecordingEnd = { [weak self] in self?.registerHotKeys() }
    reconnectRow.onChange = { [weak self] shortcut in
      guard let self else { return }
      self.reconnectShortcut = shortcut
      shortcut.save(key: "reconnectShortcut")
      self.updateIcon()
    }
    root.addSubview(reconnectRow)

    loginItemButton = NSButton(checkboxWithTitle: "Launch at Login", target: self, action: #selector(toggleLaunchAtLogin))
    loginItemButton.font = .systemFont(ofSize: 12)
    loginItemButton.frame = NSRect(x: 16, y: 34, width: 224, height: 20)
    loginItemButton.state = FileManager.default.fileExists(atPath: launchAgentURL.path) ? .on : .off
    root.addSubview(loginItemButton)

    let quitButton = NSButton(title: "Quit Blackout", target: self, action: #selector(quit))
    quitButton.bezelStyle = .inline
    quitButton.font = .systemFont(ofSize: 12)
    quitButton.frame = NSRect(x: 14, y: 8, width: 228, height: 20)
    root.addSubview(quitButton)

    vc.view = root
    popover.contentViewController = vc
    popover.contentSize = root.frame.size
    popover.behavior = .transient
    popover.delegate = self

    DisplayManager.shared.onStateChange = { [weak self] in self?.updateIcon() }
    updateIcon()
    registerHotKeys()
  }

  @objc private func togglePopover() {
    guard let button = statusItem.button else { return }
    if popover.isShown {
      popover.performClose(nil)
    } else {
      NSApp.activate(ignoringOtherApps: true)
      popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
      popover.contentViewController?.view.window?.makeKey()
    }
  }

  func popoverWillClose(_ notification: Notification) {
    disconnectRow?.stopRecording()
    reconnectRow?.stopRecording()
  }

  func applicationWillTerminate(_ notification: Notification) {
    DisplayManager.shared.reconnectAll()
  }

  private func updateIcon() {
    let off = DisplayManager.shared.isDisconnected
    let symbol = off ? "display.trianglebadge.exclamationmark" : "display.2"
    statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Blackout")
    statusLabel?.stringValue = off ? "Monitors: Disconnected (Virtual Active)" : "Monitors: On"
    disconnectButton?.title = "Disconnect Monitors (\(disconnectShortcut.display))"
    reconnectButton?.title = "Reconnect Monitors (\(reconnectShortcut.display))"
  }

  private func registerHotKeys() {
    if !handlerInstalled {
      var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
      InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
        var hotKeyID = EventHotKeyID()
        GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                          nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
        DispatchQueue.main.async {
          if hotKeyID.id == 1 {
            DisplayManager.shared.disconnectAll()
          } else if hotKeyID.id == 2 {
            DisplayManager.shared.reconnectAll()
          }
        }
        return noErr
      }, 1, &spec, nil, nil)
      handlerInstalled = true
    }

    unregisterHotKeys()

    let sig = OSType(0x4453_5754) // "DSWT"
    RegisterEventHotKey(disconnectShortcut.keyCode, disconnectShortcut.carbonModifiers,
                        EventHotKeyID(signature: sig, id: 1), GetApplicationEventTarget(), 0, &disconnectHotKey)
    RegisterEventHotKey(reconnectShortcut.keyCode, reconnectShortcut.carbonModifiers,
                        EventHotKeyID(signature: sig, id: 2), GetApplicationEventTarget(), 0, &reconnectHotKey)
  }

  private func unregisterHotKeys() {
    if let ref = disconnectHotKey { UnregisterEventHotKey(ref); disconnectHotKey = nil }
    if let ref = reconnectHotKey { UnregisterEventHotKey(ref); reconnectHotKey = nil }
  }

  @objc private func toggleLaunchAtLogin() {
    let fm = FileManager.default
    if loginItemButton.state == .on {
      let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
      let plist = """
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0">
      <dict>
        <key>Label</key>
        <string>local.blackout</string>
        <key>ProgramArguments</key>
        <array>
          <string>\(execPath)</string>
        </array>
        <key>RunAtLoad</key>
        <true/>
        <key>KeepAlive</key>
        <false/>
      </dict>
      </plist>
      """
      try? fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? plist.write(to: launchAgentURL, atomically: true, encoding: .utf8)
    } else {
      try? fm.removeItem(at: launchAgentURL)
    }
  }

  @objc private func disconnect() { DisplayManager.shared.disconnectAll() }
  @objc private func reconnect() { DisplayManager.shared.reconnectAll() }
  @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
