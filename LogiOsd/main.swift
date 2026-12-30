// LogiOsd — event-driven on-screen indicator for Logitech MX Keys Mini.
//
// Two kinds of events, both delivered by the keyboard's own HID reports
// (no polling, no timers except the one-shot hide animation):
//
//  * Fn+Esc (F-function lock): the keyboard firmware toggles the Fn inversion
//    state and sends an unsolicited HID++ 2.0 long report (report ID 0x11) on
//    feature 0x40a3 (FnInversionForMultiHostDevices):
//        [0x11, 0xFF, featIdx, 0x00, hostIdx, state, default, caps, ...]
//    state 0 = bare F-row keys send F1–F12 (Fn lock on), 1 = media functions.
//  * Media keys that macOS itself gives no HUD for (play/pause, next/previous,
//    etc.): consumer-control report ID 0x03 carries a 16-bit usage.
//    Volume / mute / brightness are ignored here — macOS already shows its
//    own native HUD for them.

import Cocoa
import IOKit
import IOKit.hid

// MARK: - Logging

let logURL = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/LogiOsd.log")
let iso = ISO8601DateFormatter()

func log(_ msg: String) {
    let line = "\(iso.string(from: Date())) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: logURL) {
        defer { try? h.close() }
        h.seekToEndOfFile()
        h.write(Data(line.utf8))
    } else {
        try? line.write(to: logURL, atomically: true, encoding: .utf8)
    }
}

// MARK: - HID monitor

final class KeyboardMonitor {
    private var manager: IOHIDManager?
    private var managerOpen = false
    private var candidate: IOHIDDevice?
    private var device: IOHIDDevice?
    private let reportBuf: UnsafeMutablePointer<UInt8>

    private var fnFeature: UInt8?
    private var discovering: [UInt16] = []
    private var pendingFeatureID: UInt16?
    private var retryTimer: Timer?

    var onFnLock: ((UInt8) -> Void)?
    var onMediaKey: ((UInt16) -> Void)?

    init() {
        reportBuf = .allocate(capacity: 64)
        reportBuf.initialize(repeating: 0, count: 64)
    }

    func start() {
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = m
        let match: [[String: Any]] = [[
            kIOHIDVendorIDKey as String: 0x046D,
            kIOHIDProductIDKey as String: 0xB36A,
        ]]
        IOHIDManagerSetDeviceMatchingMultiple(m, match as CFArray)
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { c, _, _, dev in
            guard let c else { return }
            Unmanaged<KeyboardMonitor>.fromOpaque(c).takeUnretainedValue().didAdd(dev)
        }, ctx)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { c, _, _, dev in
            guard let c else { return }
            Unmanaged<KeyboardMonitor>.fromOpaque(c).takeUnretainedValue().didRemove(dev)
        }, ctx)
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
        managerOpen = (r == kIOReturnSuccess)
        log("manager open ret=\(r)")
        if !managerOpen { scheduleRetry() }
    }

    private func didAdd(_ dev: IOHIDDevice) {
        guard device == nil else { return }
        candidate = dev
        tryOpen()
        if device == nil { scheduleRetry() }
    }

    private func didRemove(_ dev: IOHIDDevice) {
        guard device == dev else {
            if candidate == dev { candidate = nil }
            return
        }
        log("device removed")
        IOHIDDeviceUnscheduleFromRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        device = nil
        candidate = nil
        fnFeature = nil
        discovering = []
        pendingFeatureID = nil
        scheduleRetry()
    }

    private func tryOpen() {
        guard device == nil else { return }
        if !managerOpen, let m = manager {
            let r = IOHIDManagerOpen(m, IOOptionBits(kIOHIDOptionsTypeNone))
            managerOpen = (r == kIOReturnSuccess)
            if !managerOpen { return }
            log("manager re-opened")
        }
        guard let dev = candidate else { return }
        let r = IOHIDDeviceOpen(dev, IOOptionBits(kIOHIDOptionsTypeNone))
        guard r == kIOReturnSuccess else {
            log("device open ret=\(r) (waiting for Input Monitoring permission)")
            return
        }
        device = dev
        fnFeature = nil
        stopRetry()
        log("device opened")
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(dev, reportBuf, 64, { c, _, _, _, reportID, report, length in
            guard let c else { return }
            Unmanaged<KeyboardMonitor>.fromOpaque(c).takeUnretainedValue()
                .didReceive(reportID: reportID, report: report, length: length)
        }, ctx)
        IOHIDDeviceScheduleWithRunLoop(dev, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        startDiscovery()
    }

    // Retry only while there is no open device (e.g. Input Monitoring not yet granted).
    // Once the keyboard is open this timer is gone and no timer of any kind runs.
    private func scheduleRetry() {
        guard retryTimer == nil else { return }
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.tryOpen()
        }
    }

    private func stopRetry() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    // MARK: HID++ discovery (one request, reply arrives via the input callback)

    private func startDiscovery() {
        discovering = [0x40A3, 0x40A2]
        requestNextFeatureID()
    }

    private func requestNextFeatureID() {
        guard let dev = device, !discovering.isEmpty else {
            log("fn inversion feature not found")
            return
        }
        let id = discovering.removeFirst()
        pendingFeatureID = id
        var b: [UInt8] = [0x11, 0xFF, 0x00, 0x01, UInt8(id >> 8), UInt8(id & 0xFF)]
        while b.count < 20 { b.append(0) }
        let r = b.withUnsafeBufferPointer { p in
            IOHIDDeviceSetReport(dev, kIOHIDReportTypeOutput, 0x11, p.baseAddress!, 20)
        }
        log(String(format: "getFeature 0x%04x sent ret=%d", id, r))
        if r != kIOReturnSuccess { pendingFeatureID = nil }
    }

    private func didReceive(reportID: UInt32, report: UnsafeMutablePointer<UInt8>, length: CFIndex) {
        if reportID == 0x11, length == 20 {
            let r = Array(UnsafeBufferPointer(start: report, count: 20))
            // [0]=0x11 [1]=devIdx(0xFF) [2]=featureIndex [3]=fn|sw
            if r[2] == 0x00, r[3] == 0x01 {
                // root getFeature reply: payload[0] = feature index (0 = unsupported)
                let idx = r[4]
                let id = pendingFeatureID ?? 0
                pendingFeatureID = nil
                log(String(format: "getFeature 0x%04x -> index 0x%02x", id, idx))
                if idx != 0 {
                    fnFeature = idx
                    log(String(format: "fn inversion 0x%04x at feature index 0x%02x", id, idx))
                } else {
                    requestNextFeatureID()
                }
                return
            }
            if r[2] == 0xFF {
                // HID++ error reply (feature 0xff): try the next candidate
                pendingFeatureID = nil
                if fnFeature == nil { requestNextFeatureID() }
                return
            }
            if let fn = fnFeature, r[2] == fn {
                // unsolicited broadcast on 0x40a3 when Fn+Esc toggles the lock:
                // payload = hostIdx, state, default, caps
                let host = r[4]
                let state = r[5]
                if state <= 1 {
                    log("fn lock event: host=\(host) state=\(state)")
                    onFnLock?(state)
                }
            }
            return
        }

        if reportID == 0x03, length >= 3 {
            // consumer control report: [0x03, usageLo, usageHi, ...]
            let usage = UInt16(report[1]) | (UInt16(report[2]) << 8)
            if usage != 0 {
                log(String(format: "consumer usage 0x%04x", usage))
                onMediaKey?(usage)
            }
            return
        }
    }
}

// MARK: - HUD content

struct HUDContent {
    let iconText: String?      // drawn as text in the icon tile ("Fn")
    let symbol: String?        // SF Symbol name for media keys
    let title: String
    let subtitle: String?
}

func contentForFnState(_ state: UInt8) -> HUDContent {
    if state == 0 {
        return HUDContent(iconText: "Fn", symbol: nil, title: "Fn 锁定已开启", subtitle: "F1–F12 作为功能键")
    } else {
        return HUDContent(iconText: "Fn", symbol: nil, title: "Fn 锁定已关闭", subtitle: "顶部按键为多媒体键")
    }
}

func contentForMediaUsage(_ usage: UInt16) -> HUDContent? {
    let map: [UInt16: (String, String)] = [
        0xB0: ("play.fill", "播放"),
        0xB1: ("pause.fill", "暂停"),
        0xB2: ("record.circle", "录音"),
        0xB3: ("forward.fill", "快进"),
        0xB4: ("backward.fill", "快退"),
        0xB5: ("forward.end.fill", "下一曲"),
        0xB6: ("backward.end.fill", "上一曲"),
        0xB7: ("stop.fill", "停止"),
        0xCD: ("playpause.fill", "播放 / 暂停"),
    ]
    guard let (symbol, title) = map[usage] else { return nil }
    return HUDContent(iconText: nil, symbol: symbol, title: title, subtitle: nil)
}

// MARK: - HUD

extension NSImage {
    func tinted(_ color: NSColor) -> NSImage {
        let image = NSImage(size: size)
        image.lockFocus()
        let rect = NSRect(origin: .zero, size: size)
        draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        image.unlockFocus()
        return image
    }
}

final class HUDView: NSView {
    var content = HUDContent(iconText: "Fn", symbol: nil, title: "", subtitle: nil)

    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 6, dy: 6)
        let card = NSBezierPath(roundedRect: rect, xRadius: 18, yRadius: 18)
        NSColor(calibratedWhite: 0.09, alpha: 0.90).setFill()
        card.fill()
        NSColor(calibratedWhite: 1.0, alpha: 0.10).setStroke()
        card.lineWidth = 1
        card.stroke()

        let iconRect = NSRect(x: rect.minX + 16, y: rect.midY - 19, width: 38, height: 38)
        let tile = NSBezierPath(roundedRect: iconRect, xRadius: 9, yRadius: 9)
        NSColor(calibratedWhite: 1.0, alpha: 0.08).setFill()
        tile.fill()
        NSColor(calibratedWhite: 1.0, alpha: 0.16).setStroke()
        tile.lineWidth = 1
        tile.stroke()

        if let text = content.iconText {
            let s = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.95),
            ])
            let sz = s.size()
            s.draw(at: NSPoint(x: iconRect.midX - sz.width / 2, y: iconRect.midY - sz.height / 2))
        } else if let name = content.symbol, let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
            let img = (base.withSymbolConfiguration(cfg) ?? base).tinted(NSColor(calibratedWhite: 1.0, alpha: 0.95))
            let sz = img.size
            img.draw(in: NSRect(x: iconRect.midX - sz.width / 2, y: iconRect.midY - sz.height / 2, width: sz.width, height: sz.height))
        }

        let textX = iconRect.maxX + 14
        let titleStr = NSAttributedString(string: content.title, attributes: [
            .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
            .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.96),
        ])
        if let sub = content.subtitle {
            let subStr = NSAttributedString(string: sub, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .regular),
                .foregroundColor: NSColor(calibratedWhite: 1.0, alpha: 0.62),
            ])
            titleStr.draw(at: NSPoint(x: textX, y: rect.midY + 2))
            subStr.draw(at: NSPoint(x: textX, y: rect.midY - 17))
        } else {
            let sz = titleStr.size()
            titleStr.draw(at: NSPoint(x: textX, y: rect.midY - sz.height / 2))
        }
    }
}

final class OSDController {
    private let panel: NSPanel
    private let view: HUDView
    private var hideWork: DispatchWorkItem?
    private let size = NSSize(width: 320, height: 76)

    init() {
        panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none

        view = HUDView(frame: NSRect(origin: .zero, size: size))
        panel.contentView = view
    }

    func show(_ content: HUDContent) {
        view.content = content
        view.needsDisplay = true
        positionPanel()
        panel.alphaValue = 1
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                self.panel.animator().alphaValue = 0
            }, completionHandler: {
                self.panel.orderOut(nil)
            })
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func positionPanel() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main
            ?? NSScreen.screens[0]
        let vf = screen.visibleFrame
        panel.setFrameOrigin(NSPoint(x: vf.midX - size.width / 2, y: vf.minY + 150))
    }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var monitor: KeyboardMonitor?
    private let osd = OSDController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        log("input monitoring access rawValue=\(access.rawValue)")
        if access != kIOHIDAccessTypeGranted {
            _ = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            log("requested input monitoring access")
        }

        // Optional UI smoke test: `LogiOsd --test-fn 0|1` or `--test-media 0xCD`
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--test-fn"), i + 1 < args.count, let st = UInt8(args[i + 1]) {
            osd.show(contentForFnState(st))
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }
            return
        }
        if let i = args.firstIndex(of: "--test-media"), i + 1 < args.count {
            let arg = args[i + 1]
            let usage = UInt16(arg.hasPrefix("0x") ? String(arg.dropFirst(2)) : arg, radix: 16) ?? 0
            if let c = contentForMediaUsage(usage) { osd.show(c) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }
            return
        }

        let m = KeyboardMonitor()
        m.onFnLock = { state in
            DispatchQueue.main.async { self.osd.show(contentForFnState(state)) }
        }
        m.onMediaKey = { usage in
            guard let c = contentForMediaUsage(usage) else { return }
            DispatchQueue.main.async { self.osd.show(c) }
        }
        monitor = m
        m.start()
    }
}

let app = NSApplication.shared
let appDelegate = AppDelegate()
app.delegate = appDelegate
app.setActivationPolicy(.accessory)
app.run()
