// PadBridge 1단계 스파이크: 맥북이 BLE HID(키보드+마우스) 주변기기로 등록·광고되는지 확인한다.
// 아이패드가 마우스 입력 리포트를 구독하면 포인터를 작은 사각형으로 움직인다(동작 확인용).
import AppKit
import CoreBluetooth
import Foundation

// MARK: - 설정 (환경 변수)
let env = ProcessInfo.processInfo.environment
/// short: 16비트 UUID("2908"), long: 128비트 전체 문자열. 어느 쪽이 CoreBluetooth에서 받아들여지는지 실험용.
let uuidMode = env["PB_UUID_MODE"] ?? "long"
/// 암호화(페어링) 요구 여부. HOGP 규격은 요구하지만 실험을 위해 끌 수 있게 둔다.
let requireEncryption = (env["PB_ENCRYPT"] ?? "1") == "1"
/// 0보다 크면 해당 초 뒤 자동 종료.
let autoExitSeconds = Double(env["PB_TIMEOUT"] ?? "0") ?? 0
let deviceName = env["PB_NAME"] ?? "PadKM"
/// 비공개 페어링 에이전트 등록 여부 (실험용 스위치)
let useAgent = (env["PB_AGENT"] ?? "1") == "1"
/// 1이면 Dock 아이콘과 창이 있는 일반 앱으로 실행
let showWindow = (env["PB_WINDOW"] ?? "1") == "1"

/// 창에 로그를 보여 주는 텍스트 뷰 (창이 만들어진 뒤 설정됨)
var logView: NSTextView?

func log(_ message: String) {
    let stamp = ISO8601DateFormatter().string(from: Date())
    let line = "[\(stamp)] \(message)"
    print(line)
    fflush(stdout)
    DispatchQueue.main.async {
        guard let view = logView else { return }
        view.textStorage?.append(NSAttributedString(string: line + "\n", attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.labelColor,
        ]))
        view.scrollToEndOfDocument(nil)
    }
}

func uuid(_ short: String) -> CBUUID {
    uuidMode == "short"
        ? CBUUID(string: short)
        : CBUUID(string: "0000\(short)-0000-1000-8000-00805F9B34FB")
}

// MARK: - HID 리포트 맵 (Report ID 1 = 키보드, 2 = 마우스)
let reportMap = Data([
    // 키보드
    0x05, 0x01, 0x09, 0x06, 0xA1, 0x01, 0x85, 0x01,
    0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7, 0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02, // 수정키 8비트
    0x95, 0x01, 0x75, 0x08, 0x81, 0x01,                                                             // 예약 1바이트
    0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,                         // LED 출력 5비트
    0x95, 0x01, 0x75, 0x03, 0x91, 0x01,                                                             // LED 패딩
    0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x25, 0x65, 0x05, 0x07, 0x19, 0x00, 0x29, 0x65, 0x81, 0x00, // 키 6개
    0xC0,
    // 마우스
    0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x02, 0x09, 0x01, 0xA1, 0x00,
    0x05, 0x09, 0x19, 0x01, 0x29, 0x03, 0x15, 0x00, 0x25, 0x01, 0x95, 0x03, 0x75, 0x01, 0x81, 0x02, // 버튼 3개
    0x95, 0x01, 0x75, 0x05, 0x81, 0x01,                                                             // 패딩
    0x05, 0x01, 0x09, 0x30, 0x09, 0x31, 0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x03, 0x81, 0x06, // X, Y, 휠
    0xC0, 0xC0,
])

// MARK: - 페어링 요청 처리 (CoreBluetooth 비공개 API)
// macOS는 주변기기 역할의 앱으로 들어온 페어링 요청을 처리할 "페어링 에이전트"가 등록돼 있지 않으면
// 요청을 거부한다(bluetoothd 로그: "Denying pairing request ... as there's no one to handle the request").
// 공개 API에는 등록 방법이 없어 CBManager의 비공개 sharedPairingAgent를 사용한다. 개인 사용 전용.
final class PairingHandler: NSObject {
    private var agent: NSObject?

    func register(with manager: CBPeripheralManager) {
        let getter = NSSelectorFromString("sharedPairingAgent")
        guard manager.responds(to: getter),
              let agent = manager.perform(getter)?.takeUnretainedValue() as? NSObject else {
            log("페어링 에이전트를 얻지 못함 (비공개 API 없음)"); return
        }
        agent.perform(NSSelectorFromString("setDelegate:"), with: self)
        self.agent = agent
        log("페어링 에이전트 등록됨")
    }

    @objc(pairingAgent:peerDidRequestPairing:type:passkey:)
    func pairingAgent(_ agent: NSObject, peerDidRequestPairing peer: NSObject, type: Int, passkey: NSObject?) {
        log("페어링 요청 수신: peer=\(peer) type=\(type) passkey=\(passkey.map { "\($0)" } ?? "없음")")
        // 아무 기기나 붙지 못하도록 맥북에서 직접 승인받는다.
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "PadBridge 페어링 요청"
        var text = "블루투스 기기가 이 Mac을 키보드·마우스로 연결하려고 합니다. 본인의 아이패드에서 방금 연결을 누른 경우에만 허용하세요."
        if let passkey { text += "\n\n확인 코드: \(passkey)" }
        alert.informativeText = text
        alert.addButton(withTitle: "허용")
        alert.addButton(withTitle: "거부")
        let accept = alert.runModal() == .alertFirstButtonReturn
        respond(agent: agent, peer: peer, type: type, accept: accept)
        log("페어링 요청 응답: \(accept ? "허용" : "거부")")
    }

    @objc(pairingAgent:peerDidCompletePairing:)
    func pairingAgent(_ agent: NSObject, peerDidCompletePairing peer: NSObject) {
        log("페어링 완료: \(peer)")
    }

    @objc(pairingAgent:peerDidFailToCompletePairing:error:)
    func pairingAgent(_ agent: NSObject, peerDidFailToCompletePairing peer: NSObject, error: NSError?) {
        log("페어링 실패: \(error?.localizedDescription ?? "원인 없음")")
    }

    @objc(pairingAgent:peerDidUnpair:)
    func pairingAgent(_ agent: NSObject, peerDidUnpair peer: NSObject) {
        log("페어링 해제됨: \(peer)")
    }

    /// respondToPairingRequest:type:accept:data: 는 인자가 4개라 perform으로 부를 수 없어 IMP를 직접 호출한다.
    private func respond(agent: NSObject, peer: NSObject, type: Int, accept: Bool) {
        let selector = NSSelectorFromString("respondToPairingRequest:type:accept:data:")
        guard let method = class_getInstanceMethod(Swift.type(of: agent), selector) else {
            log("응답 메서드를 찾지 못함"); return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject, Int, ObjCBool, AnyObject?) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: Fn.self)
        fn(agent, selector, peer, type, ObjCBool(accept), nil)
    }
}

final class HIDPeripheral: NSObject, CBPeripheralManagerDelegate {
    private var manager: CBPeripheralManager!
    private let pairing = PairingHandler()
    private var pendingServices: [CBMutableService] = []
    private var readValues: [CBUUID: Data] = [:]          // UUID로 구분되는 읽기 값
    private var keyboardInput: CBMutableCharacteristic!
    private var keyboardOutput: CBMutableCharacteristic!
    private var mouseInput: CBMutableCharacteristic!
    private var demoTimer: Timer?
    private var demoTick = 0

    override init() {
        super.init()
        manager = CBPeripheralManager(delegate: self, queue: nil)
    }

    // 1) 블루투스 상태 확인
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let names: [CBManagerState: String] = [
            .unknown: "unknown", .resetting: "resetting", .unsupported: "unsupported",
            .unauthorized: "unauthorized(블루투스 권한 없음)", .poweredOff: "poweredOff", .poweredOn: "poweredOn",
        ]
        log("블루투스 상태: \(names[peripheral.state] ?? "?")")
        guard peripheral.state == .poweredOn else { return }
        if useAgent { pairing.register(with: peripheral) }
        buildServices()
        addNextService()
    }

    // 2) GATT 서비스 구성
    private func buildServices() {
        let readPerm: CBAttributePermissions = requireEncryption ? .readEncryptionRequired : .readable
        let writePerm: CBAttributePermissions = requireEncryption ? .writeEncryptionRequired : .writeable
        let notifyProp: CBCharacteristicProperties = requireEncryption ? [.read, .notifyEncryptionRequired] : [.read, .notify]

        func reportReference(id: UInt8, type: UInt8) -> CBMutableDescriptor {
            // Report Reference(0x2908): [리포트 ID, 타입(1=입력, 2=출력)]
            CBMutableDescriptor(type: uuid("2908"), value: Data([id, type]))
        }

        let hidInfo = CBMutableCharacteristic(type: uuid("2A4A"), properties: [.read], value: nil, permissions: readPerm)
        readValues[hidInfo.uuid] = Data([0x11, 0x01, 0x00, 0x02])   // HID 1.11, 국가 코드 0, normally connectable
        let map = CBMutableCharacteristic(type: uuid("2A4B"), properties: [.read], value: nil, permissions: readPerm)
        readValues[map.uuid] = reportMap
        let controlPoint = CBMutableCharacteristic(type: uuid("2A4C"), properties: [.writeWithoutResponse], value: nil, permissions: writePerm)
        let protocolMode = CBMutableCharacteristic(type: uuid("2A4E"), properties: [.read, .writeWithoutResponse], value: nil, permissions: [readPerm, writePerm])
        readValues[protocolMode.uuid] = Data([0x01])                 // Report Protocol

        keyboardInput = CBMutableCharacteristic(type: uuid("2A4D"), properties: notifyProp, value: nil, permissions: readPerm)
        keyboardInput.descriptors = [reportReference(id: 1, type: 1)]
        keyboardOutput = CBMutableCharacteristic(type: uuid("2A4D"), properties: [.read, .write, .writeWithoutResponse], value: nil, permissions: [readPerm, writePerm])
        keyboardOutput.descriptors = [reportReference(id: 1, type: 2)]
        mouseInput = CBMutableCharacteristic(type: uuid("2A4D"), properties: notifyProp, value: nil, permissions: readPerm)
        mouseInput.descriptors = [reportReference(id: 2, type: 1)]

        let hid = CBMutableService(type: uuid("1812"), primary: true)
        hid.characteristics = [hidInfo, map, controlPoint, protocolMode, keyboardInput, keyboardOutput, mouseInput]

        let pnp = CBMutableCharacteristic(type: uuid("2A50"), properties: [.read], value: nil, permissions: .readable)
        readValues[pnp.uuid] = Data([0x02, 0x34, 0x12, 0x01, 0x00, 0x01, 0x00])   // USB-IF 체계, VID 0x1234, PID 1, 버전 1
        let maker = CBMutableCharacteristic(type: uuid("2A29"), properties: [.read], value: nil, permissions: .readable)
        readValues[maker.uuid] = Data("PadBridge".utf8)
        let deviceInfo = CBMutableService(type: uuid("180A"), primary: true)
        deviceInfo.characteristics = [pnp, maker]

        let level = CBMutableCharacteristic(type: uuid("2A19"), properties: [.read, .notify], value: nil, permissions: .readable)
        readValues[level.uuid] = Data([100])
        let battery = CBMutableService(type: uuid("180F"), primary: true)
        battery.characteristics = [level]

        pendingServices = [deviceInfo, battery, hid]
    }

    private func addNextService() {
        guard !pendingServices.isEmpty else { startAdvertising(); return }
        manager.add(pendingServices.removeFirst())
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didAdd service: CBService, error: Error?) {
        if let error {
            log("서비스 등록 실패 \(service.uuid): \(error.localizedDescription)")
        } else {
            log("서비스 등록 성공 \(service.uuid) (특성 \(service.characteristics?.count ?? 0)개)")
        }
        addNextService()
    }

    // 3) 광고 시작
    private func startAdvertising() {
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: deviceName,
            // 광고에는 반드시 16비트 단축형을 쓴다. 128비트 전체형으로 넣으면 전파에 128비트 목록으로 실려
            // 아이패드가 HID 장치로 인식하지 못하고 이름도 광고 패킷에 들어갈 자리가 없어진다.
            CBAdvertisementDataServiceUUIDsKey: [CBUUID(string: "1812")],
        ])
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            log("광고 시작 실패: \(error.localizedDescription)")
        } else {
            log("광고 시작됨: 아이패드 설정 > Bluetooth 에서 \"\(deviceName)\" 을(를) 찾아 연결")
        }
    }

    // 4) 읽기/쓰기 요청 처리
    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveRead request: CBATTRequest) {
        let ch = request.characteristic
        var value = readValues[ch.uuid] ?? Data()
        if ch === keyboardInput { value = Data(count: 8) }
        if ch === mouseInput { value = Data(count: 4) }
        if ch === keyboardOutput { value = Data(count: 1) }
        guard request.offset <= value.count else {
            peripheral.respond(to: request, withResult: .invalidOffset); return
        }
        request.value = value.subdata(in: request.offset..<value.count)
        peripheral.respond(to: request, withResult: .success)
        log("읽기 \(ch.uuid) offset=\(request.offset) from \(request.central.identifier.uuidString.prefix(8))")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            let hex = (request.value ?? Data()).map { String(format: "%02X", $0) }.joined()
            log("쓰기 \(request.characteristic.uuid) 값=\(hex)")
        }
        if let first = requests.first { peripheral.respond(to: first, withResult: .success) }
    }

    // 5) 구독되면 데모 동작
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        log("구독 \(characteristic.uuid) central=\(central.identifier.uuidString.prefix(8)) MTU=\(central.maximumUpdateValueLength)")
        // 구독 직후 기준 리포트(변화 없음)를 한 번 보내야 호스트가 입력 수신을 시작하는 경우가 있다.
        if characteristic === keyboardInput { _ = manager.updateValue(Data(count: 8), for: keyboardInput, onSubscribedCentrals: nil) }
        if characteristic === mouseInput {
            _ = manager.updateValue(Data(count: 4), for: mouseInput, onSubscribedCentrals: nil)
            startDemo()
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        log("구독 해제 \(characteristic.uuid)")
        if characteristic === mouseInput { demoTimer?.invalidate(); demoTimer = nil }
    }

    private func startDemo() {
        log("데모: 포인터를 사각형으로 움직임")
        demoTick = 0
        demoTimer?.invalidate()
        demoTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
            guard let self else { return }
            let side = (self.demoTick / 40) % 4          // 40틱마다 방향 전환
            let delta: [(Int8, Int8)] = [(4, 0), (0, 4), (-4, 0), (0, -4)]
            let (dx, dy) = delta[side]
            let report = Data([0x00, UInt8(bitPattern: dx), UInt8(bitPattern: dy), 0x00])   // [버튼, X, Y, 휠]
            let sent = self.manager.updateValue(report, for: self.mouseInput, onSubscribedCentrals: nil)
            if self.demoTick % 200 == 0 { log("마우스 리포트 전송 tick=\(self.demoTick) 성공=\(sent)") }
            self.demoTick += 1
        }
    }
}

log("PadBridge 스파이크 시작 (UUID 모드=\(uuidMode), 암호화 요구=\(requireEncryption), 이름=\(deviceName))")
let peripheral = HIDPeripheral()
if autoExitSeconds > 0 {
    Timer.scheduledTimer(withTimeInterval: autoExitSeconds, repeats: false) { _ in
        log("자동 종료"); exit(0)
    }
}
// 페어링 승인 창을 띄우려면 NSApplication 런루프가 필요하다.
let app = NSApplication.shared
app.setActivationPolicy(showWindow ? .regular : .accessory)
var window: NSWindow?
if showWindow {
    // 일반 앱(전면 창 있음)으로 실행: 시스템이 페어링 요청을 이 앱에 연결해 주는지 확인하기 위함
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 360),
                       styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    win.title = "PadBridge (\(deviceName))"
    let scroll = NSTextView.scrollableTextView()
    scroll.frame = win.contentView!.bounds
    scroll.autoresizingMask = [.width, .height]
    let text = scroll.documentView as! NSTextView
    text.isEditable = false
    win.contentView!.addSubview(scroll)
    win.center()
    win.makeKeyAndOrderFront(nil)
    logView = text
    window = win
    app.activate(ignoringOtherApps: true)
}
app.run()
