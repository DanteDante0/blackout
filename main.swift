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

// MARK: - AppDelegate (menu bar + ⌃⌘D / ⌃⌘C)

final class AppDelegate: NSObject, NSApplicationDelegate {
  private var statusItem: NSStatusItem!
  private var statusMenuItem: NSMenuItem!
  private var disconnectHotKey: EventHotKeyRef?
  private var reconnectHotKey: EventHotKeyRef?

  func applicationDidFinishLaunching(_ notification: Notification) {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    updateIcon()

    let menu = NSMenu()
    statusMenuItem = NSMenuItem(title: "Monitors: On", action: nil, keyEquivalent: "")
    statusMenuItem.isEnabled = false
    menu.addItem(statusMenuItem)
    menu.addItem(.separator())

    let disconnectItem = NSMenuItem(title: "Disconnect Monitors (⌃⌘D)", action: #selector(disconnect), keyEquivalent: "")
    disconnectItem.target = self
    menu.addItem(disconnectItem)

    let reconnectItem = NSMenuItem(title: "Reconnect Monitors (⌃⌘C)", action: #selector(reconnect), keyEquivalent: "")
    reconnectItem.target = self
    menu.addItem(reconnectItem)

    menu.addItem(.separator())
    let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
    quitItem.target = self
    menu.addItem(quitItem)

    statusItem.menu = menu
    DisplayManager.shared.onStateChange = { [weak self] in self?.updateIcon() }
    registerHotKeys()
  }

  func applicationWillTerminate(_ notification: Notification) {
    DisplayManager.shared.reconnectAll()
  }

  private func updateIcon() {
    let off = DisplayManager.shared.isDisconnected
    let symbol = off ? "display.trianglebadge.exclamationmark" : "display.2"
    statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Blackout")
    statusMenuItem?.title = off ? "Monitors: Disconnected (Virtual Active)" : "Monitors: On"
  }

  private func registerHotKeys() {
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

    let sig = OSType(0x4453_5754) // "DSWT"
    RegisterEventHotKey(UInt32(kVK_ANSI_D), UInt32(controlKey | cmdKey), EventHotKeyID(signature: sig, id: 1),
                        GetApplicationEventTarget(), 0, &disconnectHotKey)
    RegisterEventHotKey(UInt32(kVK_ANSI_C), UInt32(controlKey | cmdKey), EventHotKeyID(signature: sig, id: 2),
                        GetApplicationEventTarget(), 0, &reconnectHotKey)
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
