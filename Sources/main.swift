// PadBridge: 맥북의 키보드·트랙패드 입력을 PadKM 동글(USB 시리얼)로 보내 아이패드를 조작한다.
//
// - ⌃⌥⌘P 또는 화면 가장자리 밀기로 "맥북 모드"와 "아이패드 모드"를 전환한다.
// - 아이패드 모드에서는 입력을 맥북에 전달하지 않고 동글로만 보낸다.
// - 동글 연결이 끊기면 자동으로 맥북 모드로 돌아온다.

import AppKit
import ApplicationServices
import Darwin

// MARK: - 로그

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    print("[\(stamp)] \(message)")
    fflush(stdout)
}

// MARK: - 시리얼 포트

final class SerialPort {
    private var fd: Int32 = -1
    private(set) var path: String?

    var isOpen: Bool { fd >= 0 }

    /// /dev/cu.usbmodem* 중 첫 번째 장치를 연다.
    func openFirstDongle() -> Bool {
        close()
        let candidates = ((try? FileManager.default.contentsOfDirectory(atPath: "/dev")) ?? [])
            .filter { $0.hasPrefix("cu.usbmodem") }
            .sorted()
            .map { "/dev/" + $0 }
        for candidate in candidates {
            let handle = Darwin.open(candidate, O_RDWR | O_NOCTTY | O_NONBLOCK)
            if handle < 0 { continue }
            var options = termios()
            tcgetattr(handle, &options)
            cfmakeraw(&options)
            cfsetspeed(&options, speed_t(B115200))
            options.c_cflag |= tcflag_t(CLOCAL | CREAD)
            tcsetattr(handle, TCSANOW, &options)
            fd = handle
            path = candidate
            return true
        }
        return false
    }

    func close() {
        if fd >= 0 { Darwin.close(fd) }
        fd = -1
        path = nil
    }

    /// 한 줄 명령을 보낸다. 실패하면 false.
    @discardableResult
    func send(_ line: String) -> Bool {
        guard fd >= 0 else { return false }
        let bytes = Array((line + "\n").utf8)
        let written = bytes.withUnsafeBufferPointer { Darwin.write(fd, $0.baseAddress, $0.count) }
        if written < 0 && errno != EAGAIN {
            close()
            return false
        }
        return true
    }

    /// 도착해 있는 응답을 읽는다.
    func readAvailable() -> String {
        guard fd >= 0 else { return "" }
        var buffer = [UInt8](repeating: 0, count: 1024)
        let count = Darwin.read(fd, &buffer, buffer.count)
        if count <= 0 { return "" }
        return String(decoding: buffer[0..<count], as: UTF8.self)
    }
}

// MARK: - 키 코드 변환 (macOS 가상 키 코드 → HID 사용 코드)

let keyMap: [Int64: UInt8] = [
    0: 0x04, 1: 0x16, 2: 0x07, 3: 0x09, 4: 0x0B, 5: 0x0A, 6: 0x1D, 7: 0x1B, 8: 0x06, 9: 0x19,
    11: 0x05, 12: 0x14, 13: 0x1A, 14: 0x08, 15: 0x15, 16: 0x1C, 17: 0x17,
    18: 0x1E, 19: 0x1F, 20: 0x20, 21: 0x21, 22: 0x23, 23: 0x22, 24: 0x2E, 25: 0x26, 26: 0x24,
    27: 0x2D, 28: 0x25, 29: 0x27, 30: 0x30, 31: 0x12, 32: 0x18, 33: 0x2F, 34: 0x0C, 35: 0x13,
    36: 0x28, 37: 0x0F, 38: 0x0D, 39: 0x34, 40: 0x0E, 41: 0x33, 42: 0x31, 43: 0x36, 44: 0x38,
    45: 0x11, 46: 0x10, 47: 0x37, 48: 0x2B, 49: 0x2C, 50: 0x35, 51: 0x2A, 53: 0x29,
    96: 0x3E, 97: 0x3F, 98: 0x40, 99: 0x3C, 100: 0x41, 101: 0x42, 103: 0x44, 109: 0x43,
    111: 0x45, 118: 0x3D, 120: 0x3B, 122: 0x3A,
    115: 0x4A, 116: 0x4B, 117: 0x4C, 119: 0x4D, 121: 0x4E,
    123: 0x50, 124: 0x4F, 125: 0x51, 126: 0x52,
]
let capsLockKeyCode: Int64 = 57
let capsLockUsage: UInt8 = 0x39
let toggleKeyCode: Int64 = 35   // P

func hidModifiers(_ flags: CGEventFlags) -> UInt8 {
    var mods: UInt8 = 0
    if flags.contains(.maskControl) { mods |= 0x01 }
    if flags.contains(.maskShift) { mods |= 0x02 }
    if flags.contains(.maskAlternate) { mods |= 0x04 }
    if flags.contains(.maskCommand) { mods |= 0x08 }
    return mods
}

// MARK: - 브리지

final class Bridge {
    let serial = SerialPort()
    var remote = false            // true = 아이패드 모드
    var tap: CFMachPort?
    var onStateChange: (() -> Void)?

    private var pressed: [UInt8] = []
    private var modifiers: UInt8 = 0
    private var buttons: UInt8 = 0
    private var scrollRemainder: (Double, Double) = (0, 0)

    // 화면 가장자리 전환
    enum Edge: String { case off, left, right }
    var edge: Edge = Edge(rawValue: UserDefaults.standard.string(forKey: "edge") ?? "right") ?? .right {
        didSet { UserDefaults.standard.set(edge.rawValue, forKey: "edge") }
    }
    private let enterThreshold = 120.0    // 맥북 화면 끝에서 이만큼 더 밀면 아이패드로 넘어간다
    private let returnThreshold = 250.0   // 아이패드 화면의 맥북 쪽 끝에서 이만큼 더 밀면 돌아온다
    private var enterPush = 0.0
    private var virtualX = 0.0            // 아이패드 화면 안으로 들어간 거리(추정값)
    private var returnPush = 0.0

    /// 모든 디스플레이를 합친 영역의 왼쪽·오른쪽 끝 좌표
    private func desktopBounds() -> (minX: Double, maxX: Double) {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let rects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        let minX = rects.map { Double($0.minX) }.min() ?? 0
        let maxX = rects.map { Double($0.maxX) }.max() ?? 0
        return (minX, maxX)
    }

    /// 맥북 모드에서 포인터가 가장자리를 계속 밀고 있는지 본다. 넘어가야 하면 true.
    private func shouldEnter(event: CGEvent) -> Bool {
        guard edge != .off, serial.isOpen, buttonsHeldOnMac == 0 else { enterPush = 0; return false }
        let x = Double(event.location.x)
        let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
        let bounds = desktopBounds()
        let atEdge = edge == .right ? x >= bounds.maxX - 1.5 : x <= bounds.minX + 0.5
        let outward = edge == .right ? dx : -dx
        if atEdge && outward > 0 {
            enterPush += outward
        } else if !atEdge || outward < 0 {
            enterPush = 0
        }
        if enterPush >= enterThreshold { enterPush = 0; return true }
        return false
    }

    /// 아이패드 모드에서 포인터 이동량으로 위치를 추정한다. 맥북으로 돌아가야 하면 true.
    private func shouldReturn(dx: Int64) -> Bool {
        guard edge != .off else { return false }
        let inward = edge == .right ? Double(dx) : -Double(dx)
        virtualX += inward
        if virtualX < 0 {
            returnPush += -virtualX
            virtualX = 0
        } else if inward > 0 {
            returnPush = 0
        }
        return returnPush >= returnThreshold
    }
    private var buttonsHeldOnMac = 0

    func connectIfNeeded() {
        if serial.isOpen {
            // 장치가 뽑혔는지 확인
            if let path = serial.path, !FileManager.default.fileExists(atPath: path) {
                log("동글 연결 끊김")
                serial.close()
                if remote { setRemote(false) }
                onStateChange?()
            }
            return
        }
        if serial.openFirstDongle() {
            log("동글 연결: \(serial.path ?? "?")")
            onStateChange?()
        }
    }

    func setRemote(_ on: Bool, viaEdge: Bool = false) {
        virtualX = viaEdge ? 0 : 600
        returnPush = 0
        enterPush = 0
        if on && !serial.isOpen {
            log("동글이 없어 아이패드 모드로 전환할 수 없음")
            NSSound.beep()
            return
        }
        remote = on
        pressed.removeAll()
        modifiers = 0
        buttons = 0
        serial.send("R")
        // 아이패드 모드에서는 맥북 포인터를 그 자리에 고정하고 숨긴다
        CGAssociateMouseAndMouseCursorPosition(on ? 0 : 1)
        if on { CGDisplayHideCursor(CGMainDisplayID()) } else { CGDisplayShowCursor(CGMainDisplayID()) }
        log(on ? "아이패드 모드" : "맥북 모드")
        onStateChange?()
    }

    private func sendKeyboard() {
        var keys = Array(pressed.suffix(6))
        while keys.count < 6 { keys.append(0) }
        let ok = serial.send("K \(modifiers) " + keys.map { String($0) }.joined(separator: " "))
        if !ok { setRemote(false) }
    }

    /// 이벤트 탭 콜백. 반환값이 nil 이면 맥북에는 전달되지 않는다.
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }

        // 전환 단축키 ⌃⌥⌘P 는 어느 모드에서든 가로챈다
        if type == .keyDown || type == .keyUp {
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            let flags = event.flags
            if code == toggleKeyCode && flags.contains(.maskControl) && flags.contains(.maskAlternate) && flags.contains(.maskCommand) {
                if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                    setRemote(!remote)
                }
                return nil
            }
        }

        if !remote {
            switch type {
            case .leftMouseDown, .rightMouseDown, .otherMouseDown: buttonsHeldOnMac += 1
            case .leftMouseUp, .rightMouseUp, .otherMouseUp: buttonsHeldOnMac = max(0, buttonsHeldOnMac - 1)
            case .mouseMoved:
                if shouldEnter(event: event) {
                    setRemote(true, viaEdge: true)
                    return nil
                }
            default: break
            }
            return Unmanaged.passUnretained(event)
        }

        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = event.getIntegerValueField(.mouseEventDeltaX)
            let dy = event.getIntegerValueField(.mouseEventDeltaY)
            if type == .mouseMoved && buttons == 0 && shouldReturn(dx: dx) {
                setRemote(false)
                return nil
            }
            if dx != 0 || dy != 0 { serial.send("M \(dx) \(dy)") }
        case .leftMouseDown: buttons |= 1; serial.send("B \(buttons)")
        case .leftMouseUp: buttons &= ~1; serial.send("B \(buttons)")
        case .rightMouseDown: buttons |= 2; serial.send("B \(buttons)")
        case .rightMouseUp: buttons &= ~2; serial.send("B \(buttons)")
        case .otherMouseDown: buttons |= 4; serial.send("B \(buttons)")
        case .otherMouseUp: buttons &= ~4; serial.send("B \(buttons)")
        case .scrollWheel:
            // 트랙패드(연속 스크롤)는 픽셀 단위 값을 누적해 정수 단위로 보낸다
            var dz: Double, dh: Double
            if event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
                dz = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) / 12.0
                dh = event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) / 12.0
            } else {
                dz = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
                dh = Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis2))
            }
            scrollRemainder.0 += dz
            scrollRemainder.1 += dh
            let iz = Int(scrollRemainder.0.rounded(.towardZero))
            let ih = Int(scrollRemainder.1.rounded(.towardZero))
            scrollRemainder.0 -= Double(iz)
            scrollRemainder.1 -= Double(ih)
            if iz != 0 || ih != 0 { serial.send("S \(iz) \(-ih)") }
        case .keyDown:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            modifiers = hidModifiers(event.flags)
            if let usage = keyMap[code], !pressed.contains(usage) { pressed.append(usage) }
            sendKeyboard()
        case .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            modifiers = hidModifiers(event.flags)
            if let usage = keyMap[code] { pressed.removeAll { $0 == usage } }
            sendKeyboard()
        case .flagsChanged:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            modifiers = hidModifiers(event.flags)
            if code == capsLockKeyCode {
                // Caps Lock 은 눌렀다 떼는 한 번의 입력으로 보낸다 (아이패드의 한/영 전환에 사용)
                pressed.append(capsLockUsage)
                sendKeyboard()
                pressed.removeAll { $0 == capsLockUsage }
            }
            sendKeyboard()
        default:
            break
        }
        return nil
    }

    func startTap() -> Bool {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp,
            .scrollWheel, .keyDown, .keyUp, .flagsChanged,
        ]
        var mask: CGEventMask = 0
        for type in types { mask |= CGEventMask(1) << CGEventMask(type.rawValue) }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            let bridge = Unmanaged<Bridge>.fromOpaque(refcon!).takeUnretainedValue()
            return bridge.handle(type: type, event: event)
        }
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask, callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        tap = port
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        return true
    }
}

// MARK: - 앱

final class AppDelegate: NSObject, NSApplicationDelegate {
    let bridge = Bridge()
    var statusItem: NSStatusItem!
    var stateMenuItem: NSMenuItem!
    var timer: Timer?
    var tapStarted = false
    var edgeItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        stateMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        menu.addItem(stateMenuItem)
        menu.addItem(NSMenuItem.separator())
        let toggle = NSMenuItem(title: "맥북/아이패드 전환 (⌃⌥⌘P)", action: #selector(toggleRemote), keyEquivalent: "")
        toggle.target = self
        menu.addItem(toggle)
        let edgeItem = NSMenuItem(title: "아이패드 위치 (가장자리 전환)", action: nil, keyEquivalent: "")
        let edgeMenu = NSMenu()
        for (title, value) in [("왼쪽", "left"), ("오른쪽", "right"), ("사용 안 함", "off")] {
            let item = NSMenuItem(title: title, action: #selector(selectEdge(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = value
            edgeMenu.addItem(item)
        }
        edgeItem.submenu = edgeMenu
        menu.addItem(edgeItem)
        edgeItems = edgeMenu.items
        let quit = NSMenuItem(title: "PadBridge 종료", action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)
        statusItem.menu = menu

        bridge.onStateChange = { [weak self] in self?.refresh() }
        bridge.connectIfNeeded()
        tryStartTap(prompt: true)
        refresh()

        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            self.bridge.connectIfNeeded()
            _ = self.bridge.serial.readAvailable()   // 동글 응답을 비워 버퍼가 차지 않게 한다
            if !self.tapStarted { self.tryStartTap(prompt: false) }
        }
        log("PadBridge 시작")
    }

    func tryStartTap(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        guard AXIsProcessTrustedWithOptions(options) else {
            if prompt { log("손쉬운 사용 권한이 필요함: 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용 에서 PadBridge 허용") }
            return
        }
        if bridge.startTap() {
            tapStarted = true
            log("입력 감시 시작")
            refresh()
        } else {
            log("입력 감시를 시작하지 못함 (권한 확인 필요)")
        }
    }

    func refresh() {
        let title: String
        let detail: String
        if !tapStarted {
            title = "⚠️"; detail = "손쉬운 사용 권한 필요"
        } else if !bridge.serial.isOpen {
            title = "⌨︎✕"; detail = "동글 없음"
        } else if bridge.remote {
            title = "⌨︎→iPad"; detail = "아이패드 모드"
        } else {
            title = "⌨︎"; detail = "맥북 모드 (동글 연결됨)"
        }
        statusItem.button?.title = title
        stateMenuItem.title = detail
        for item in edgeItems {
            item.state = (item.representedObject as? String) == bridge.edge.rawValue ? .on : .off
        }
    }

    @objc func toggleRemote() { bridge.setRemote(!bridge.remote) }

    @objc func selectEdge(_ sender: NSMenuItem) {
        if let value = sender.representedObject as? String, let edge = Bridge.Edge(rawValue: value) {
            bridge.edge = edge
            log("아이패드 위치: \(value)")
            refresh()
        }
    }

    @objc func quit() {
        if bridge.remote { bridge.setRemote(false) }
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if bridge.remote { bridge.setRemote(false) }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
