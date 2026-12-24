// PadKM 동글 펌웨어 (ESP32-S3)
// 맥북이 USB 시리얼로 보낸 명령을 블루투스(BLE) HID 키보드·마우스 리포트로 바꿔 아이패드에 전달한다.
// 외부 라이브러리 없이 Espressif 공식 arduino-esp32 패키지의 내장 BLE 라이브러리만 사용한다.
//
// 시리얼 명령 (한 줄에 하나, 115200):
//   M dx dy                      포인터 상대 이동
//   S dz dh                      세로/가로 스크롤
//   B mask                       버튼 상태 (1 왼쪽, 2 오른쪽, 4 가운데, 8 뒤로, 16 앞으로)
//   K mods k1 k2 k3 k4 k5 k6     키보드 상태 (HID 수정키 바이트 + 사용 코드 6개)
//   R                            모두 떼기
//   D                            데모(포인터 사각형 이동) 켜기/끄기
//   ?                            상태 출력
//   !                            페어링 정보 삭제

#include <Arduino.h>
#include <BLEDevice.h>
#include <BLEServer.h>
#include <BLESecurity.h>
#include <host/ble_hs.h>
#include <host/ble_store.h>

static const char *DEVICE_NAME = "PadKM";
static const char *VERSION = "0.3";
static const uint8_t REPORT_MOUSE = 1;
static const uint8_t REPORT_KEYBOARD = 2;
// 요청할 연결 간격 (1.25ms 단위): 9 = 11.25ms, 12 = 15ms
static const uint16_t CONN_MIN = 9, CONN_MAX = 12, CONN_TIMEOUT = 400;

static const uint8_t REPORT_MAP[] = {
  // 마우스: 버튼 5개, X, Y, 휠, 가로 스크롤
  0x05, 0x01, 0x09, 0x02, 0xA1, 0x01,
  0x85, REPORT_MOUSE,
  0x09, 0x01, 0xA1, 0x00,
  0x05, 0x09, 0x19, 0x01, 0x29, 0x05,
  0x15, 0x00, 0x25, 0x01, 0x95, 0x05, 0x75, 0x01, 0x81, 0x02,
  0x95, 0x01, 0x75, 0x03, 0x81, 0x03,
  0x05, 0x01, 0x09, 0x30, 0x09, 0x31,
  0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x02, 0x81, 0x06,
  0x09, 0x38, 0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
  0x05, 0x0C, 0x0A, 0x38, 0x02,
  0x15, 0x81, 0x25, 0x7F, 0x75, 0x08, 0x95, 0x01, 0x81, 0x06,
  0xC0, 0xC0,
  // 키보드: 수정키 8비트, 예약 1바이트, LED 출력, 키 6개
  0x05, 0x01, 0x09, 0x06, 0xA1, 0x01,
  0x85, REPORT_KEYBOARD,
  0x05, 0x07, 0x19, 0xE0, 0x29, 0xE7,
  0x15, 0x00, 0x25, 0x01, 0x75, 0x01, 0x95, 0x08, 0x81, 0x02,
  0x95, 0x01, 0x75, 0x08, 0x81, 0x03,
  0x95, 0x05, 0x75, 0x01, 0x05, 0x08, 0x19, 0x01, 0x29, 0x05, 0x91, 0x02,
  0x95, 0x01, 0x75, 0x03, 0x91, 0x03,
  0x95, 0x06, 0x75, 0x08, 0x15, 0x00, 0x26, 0xFF, 0x00,
  0x05, 0x07, 0x19, 0x00, 0x2A, 0xFF, 0x00, 0x81, 0x00,
  0xC0,
};

static BLEServer *server;

static volatile bool connected = false, paired = false;
static volatile uint16_t connHandle = 0;
static volatile bool needAdvertise = false, needConnParams = false;
// 진단용: 연결/끊김/인증 횟수와 마지막 결과
static volatile uint32_t connCount = 0, discCount = 0, authCount = 0, connectedAt = 0;
static volatile int lastAuthStatus = -1;
static uint32_t secRetryCount = 0;
static int lastSecRc = 0;

// 콜백 플래그가 아니라 링크의 실제 암호화 상태를 읽는다.
static bool linkState(bool *bonded) {
  if (!connected) return false;
  ble_gap_conn_desc d;
  if (ble_gap_conn_find(connHandle, &d) != 0) return false;
  if (bonded) *bonded = d.sec_state.bonded;
  return d.sec_state.encrypted;
}

static int32_t accX = 0, accY = 0, accZ = 0, accH = 0;
static uint8_t buttons = 0, lastButtons = 0;
static uint8_t keys[8] = {0};
static bool keysDirty = false;
static bool demo = false;
static char line[64];
static size_t lineLen = 0;

static int8_t clamp127(int32_t v) { return v > 127 ? 127 : v < -127 ? -127 : (int8_t)v; }

class ServerCallbacks : public BLEServerCallbacks {
  void onConnect(BLEServer *s, ble_gap_conn_desc *desc) override {
    connected = true;
    connHandle = desc->conn_handle;
    connCount = connCount + 1;
    connectedAt = millis();
    Serial.println("connected 1");
  }
  void onDisconnect(BLEServer *s, ble_gap_conn_desc *desc) override {
    connected = false;
    paired = false;
    needAdvertise = true;
    discCount = discCount + 1;
    Serial.println("connected 0");
  }
};

class SecurityCallbacks : public BLESecurityCallbacks {
  void onAuthenticationComplete(ble_gap_conn_desc *desc, int status) override {
    paired = (status == 0) && desc->sec_state.encrypted;
    authCount = authCount + 1;
    lastAuthStatus = status;
    if (paired) needConnParams = true;
    Serial.printf("paired %d status %d\n", paired ? 1 : 0, status);
  }
};

// ---------------------------------------------------------------------------
// HID 서비스 (0x1812)
// 내장 BLE 라이브러리는 같은 UUID(0x2A4D, Report)의 특성을 한 서비스에 둘 이상 등록하지 못하므로,
// HID 서비스만 공식 패키지에 포함된 NimBLE 호스트 API로 직접 등록한다.
// ---------------------------------------------------------------------------
enum { A_INFO, A_MAP, A_CTRL, A_PROTO, A_MOUSE, A_KBD, A_KBD_OUT, A_REF_MOUSE, A_REF_KBD, A_REF_KBD_OUT };

static uint16_t hMouse = 0, hKbd = 0, hKbdOut = 0, hDummy[4];
static uint8_t lastMouse[5] = {0}, lastKbd[8] = {0}, kbdLeds = 0;
static volatile uint32_t okCount[2] = {0, 0}, failCount[2] = {0, 0}, kCmdCount = 0;
static volatile int lastRc[2] = {0, 0};

static const ble_uuid16_t U_HID = {{BLE_UUID_TYPE_16}, 0x1812};
static const ble_uuid16_t U_INFO = {{BLE_UUID_TYPE_16}, 0x2A4A};
static const ble_uuid16_t U_MAP = {{BLE_UUID_TYPE_16}, 0x2A4B};
static const ble_uuid16_t U_CTRL = {{BLE_UUID_TYPE_16}, 0x2A4C};
static const ble_uuid16_t U_REPORT = {{BLE_UUID_TYPE_16}, 0x2A4D};
static const ble_uuid16_t U_PROTO = {{BLE_UUID_TYPE_16}, 0x2A4E};
static const ble_uuid16_t U_REF = {{BLE_UUID_TYPE_16}, 0x2908};

static int hidAccess(uint16_t conn, uint16_t attr, struct ble_gatt_access_ctxt *ctxt, void *arg) {
  int id = (int)(intptr_t)arg;
  bool isRead = ctxt->op == BLE_GATT_ACCESS_OP_READ_CHR || ctxt->op == BLE_GATT_ACCESS_OP_READ_DSC;
  if (!isRead) {
    // 쓰기: 키보드 LED 상태만 기억하고 나머지는 받아들이기만 한다
    if (id == A_KBD_OUT && OS_MBUF_PKTLEN(ctxt->om) >= 1) os_mbuf_copydata(ctxt->om, 0, 1, &kbdLeds);
    return 0;
  }
  static const uint8_t info[] = {0x11, 0x01, 0x00, 0x01};   // HID 1.11, 국가 코드 0, 원격 깨우기
  static const uint8_t proto[] = {0x01};                    // Report Protocol
  static const uint8_t refMouse[] = {REPORT_MOUSE, 0x01};   // 입력
  static const uint8_t refKbd[] = {REPORT_KEYBOARD, 0x01};  // 입력
  static const uint8_t refKbdOut[] = {REPORT_KEYBOARD, 0x02}; // 출력
  const uint8_t *data = nullptr;
  size_t len = 0;
  switch (id) {
    case A_INFO: data = info; len = sizeof(info); break;
    case A_MAP: data = REPORT_MAP; len = sizeof(REPORT_MAP); break;
    case A_PROTO: data = proto; len = sizeof(proto); break;
    case A_MOUSE: data = lastMouse; len = sizeof(lastMouse); break;
    case A_KBD: data = lastKbd; len = sizeof(lastKbd); break;
    case A_KBD_OUT: data = &kbdLeds; len = 1; break;
    case A_REF_MOUSE: data = refMouse; len = 2; break;
    case A_REF_KBD: data = refKbd; len = 2; break;
    case A_REF_KBD_OUT: data = refKbdOut; len = 2; break;
    default: return BLE_ATT_ERR_UNLIKELY;
  }
  return os_mbuf_append(ctxt->om, data, len) == 0 ? 0 : BLE_ATT_ERR_INSUFFICIENT_RES;
}

static struct ble_gatt_dsc_def dscMouse[2], dscKbd[2], dscKbdOut[2];
static struct ble_gatt_chr_def hidChrs[8];
static struct ble_gatt_svc_def hidSvc[2];

static void setDsc(struct ble_gatt_dsc_def *d, int id) {
  memset(d, 0, sizeof(*d) * 2);
  d[0].uuid = &U_REF.u;
  d[0].att_flags = BLE_ATT_F_READ;
  d[0].access_cb = hidAccess;
  d[0].arg = (void *)(intptr_t)id;
}

static void setChr(struct ble_gatt_chr_def *c, const ble_uuid16_t *uuid, int id, uint16_t flags, uint16_t *handle, struct ble_gatt_dsc_def *dsc) {
  c->uuid = &uuid->u;
  c->access_cb = hidAccess;
  c->arg = (void *)(intptr_t)id;
  c->flags = flags;
  c->val_handle = handle;
  c->descriptors = dsc;
}

static bool registerHidService() {
  memset(hidChrs, 0, sizeof(hidChrs));
  memset(hidSvc, 0, sizeof(hidSvc));
  setDsc(dscMouse, A_REF_MOUSE);
  setDsc(dscKbd, A_REF_KBD);
  setDsc(dscKbdOut, A_REF_KBD_OUT);
  const uint16_t IN = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_NOTIFY;
  const uint16_t OUT = BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC | BLE_GATT_CHR_F_WRITE | BLE_GATT_CHR_F_WRITE_NO_RSP | BLE_GATT_CHR_F_WRITE_ENC;
  setChr(&hidChrs[0], &U_INFO, A_INFO, BLE_GATT_CHR_F_READ, &hDummy[0], nullptr);
  setChr(&hidChrs[1], &U_MAP, A_MAP, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_READ_ENC, &hDummy[1], nullptr);
  setChr(&hidChrs[2], &U_CTRL, A_CTRL, BLE_GATT_CHR_F_WRITE_NO_RSP, &hDummy[2], nullptr);
  setChr(&hidChrs[3], &U_PROTO, A_PROTO, BLE_GATT_CHR_F_READ | BLE_GATT_CHR_F_WRITE_NO_RSP, &hDummy[3], nullptr);
  setChr(&hidChrs[4], &U_REPORT, A_MOUSE, IN, &hMouse, dscMouse);
  setChr(&hidChrs[5], &U_REPORT, A_KBD, IN, &hKbd, dscKbd);
  setChr(&hidChrs[6], &U_REPORT, A_KBD_OUT, OUT, &hKbdOut, dscKbdOut);
  hidSvc[0].type = BLE_GATT_SVC_TYPE_PRIMARY;
  hidSvc[0].uuid = &U_HID.u;
  hidSvc[0].characteristics = hidChrs;
  int rc = ble_gatts_count_cfg(hidSvc);
  if (rc == 0) rc = ble_gatts_add_svcs(hidSvc);
  if (rc != 0) Serial.printf("hid service register failed rc %d\n", rc);
  return rc == 0;
}

// 리포트를 알림으로 보낸다. which: 0 마우스, 1 키보드
static void notifyReport(int which, const uint8_t *data, size_t len) {
  struct os_mbuf *om = ble_hs_mbuf_from_flat(data, len);
  int rc = om ? ble_gatts_notify_custom(connHandle, which == 0 ? hMouse : hKbd, om) : BLE_HS_ENOMEM;
  lastRc[which] = rc;
  if (rc == 0) okCount[which]++; else failCount[which]++;
}

static void releaseAll() {
  buttons = 0;
  accX = accY = accZ = accH = 0;
  memset(keys, 0, sizeof(keys));
  keysDirty = true;
}

static void handle(const char *cmd) {
  int a = 0, b = 0;
  switch (cmd[0]) {
    case 'M':
      if (sscanf(cmd + 1, "%d %d", &a, &b) == 2) { accX += a; accY += b; }
      break;
    case 'S':
      if (sscanf(cmd + 1, "%d %d", &a, &b) >= 1) { accZ += a; accH += b; }
      break;
    case 'B':
      if (sscanf(cmd + 1, "%d", &a) == 1) buttons = (uint8_t)a;
      break;
    case 'K': {
      int v[7] = {0};
      if (sscanf(cmd + 1, "%d %d %d %d %d %d %d", &v[0], &v[1], &v[2], &v[3], &v[4], &v[5], &v[6]) == 7) {
        keys[0] = (uint8_t)v[0];
        keys[1] = 0;
        for (int i = 0; i < 6; i++) keys[2 + i] = (uint8_t)v[1 + i];
        keysDirty = true;
        kCmdCount++;
      }
      break;
    }
    case 'R':
      releaseAll();
      break;
    case 'D':
      demo = !demo;
      Serial.printf("demo %d\n", demo ? 1 : 0);
      break;
    case '?': {
      bool bonded = false;
      bool enc = linkState(&bonded);
      Serial.printf("padkm %s paired %d connected %d demo %d | mouse ok %lu fail %lu rc %d | kbd ok %lu fail %lu rc %d cmd %lu leds %u"
                    " | enc %d bonded %d conn %lu disc %lu auth %lu last %d secretry %lu rc %d up %lus\n",
                    VERSION, paired ? 1 : 0, connected ? 1 : 0, demo ? 1 : 0,
                    (unsigned long)okCount[0], (unsigned long)failCount[0], lastRc[0],
                    (unsigned long)okCount[1], (unsigned long)failCount[1], lastRc[1], (unsigned long)kCmdCount, kbdLeds,
                    enc ? 1 : 0, bonded ? 1 : 0, (unsigned long)connCount, (unsigned long)discCount,
                    (unsigned long)authCount, lastAuthStatus, (unsigned long)secRetryCount, lastSecRc,
                    (unsigned long)(millis() / 1000));
      break;
    }
    case '!':
      ble_store_clear();
      Serial.println("bonds cleared");
      break;
    default:
      break;
  }
}

static void readSerial() {
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\n' || c == '\r') {
      if (lineLen > 0) { line[lineLen] = 0; handle(line); lineLen = 0; }
    } else if (lineLen < sizeof(line) - 1) {
      line[lineLen++] = c;
    } else {
      lineLen = 0;
    }
  }
}

static void flushMouse() {
  if (!paired) { accX = accY = accZ = accH = 0; lastButtons = buttons; return; }
  int8_t dx = clamp127(accX), dy = clamp127(accY), dz = clamp127(accZ), dh = clamp127(accH);
  if (!dx && !dy && !dz && !dh && buttons == lastButtons) return;
  uint8_t report[5] = {buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)dz, (uint8_t)dh};
  memcpy(lastMouse, report, sizeof(report));
  notifyReport(0, report, sizeof(report));
  accX -= dx; accY -= dy; accZ -= dz; accH -= dh;
  lastButtons = buttons;
}

static void startAdvertising() {
  BLEAdvertising *adv = BLEDevice::getAdvertising();
  // 광고 패킷: 플래그 + appearance + 16비트 HID UUID + 이름 (31바이트 이내)
  BLEAdvertisementData advData;
  advData.setFlags(0x06);
  advData.setAppearance(0x03C2);   // 마우스
  advData.setCompleteServices(BLEUUID((uint16_t)0x1812));
  advData.setName(DEVICE_NAME);
  adv->setAdvertisementData(advData);
  // 스캔 응답에도 이름을 넣는다
  BLEAdvertisementData scanData;
  scanData.setName(DEVICE_NAME);
  adv->setScanResponseData(scanData);
  BLEDevice::startAdvertising();
}

void setup() {
  Serial.begin(115200);
  BLEDevice::init(DEVICE_NAME);

  // 암호화 + 본딩, 코드 입력 없는 Just Works 페어링
  BLESecurity::setAuthenticationMode(true, false, true);
  BLESecurity::setCapability(ESP_IO_CAP_NONE);
  BLEDevice::setSecurityCallbacks(new SecurityCallbacks());

  server = BLEDevice::createServer();
  server->setCallbacks(new ServerCallbacks());

  registerHidService();

  // 기기 정보(0x180A)와 배터리(0x180F) 서비스는 내장 라이브러리로 만든다
  BLEService *info = server->createService(BLEUUID((uint16_t)0x180A));
  uint8_t pnp[] = {0x02, 0x3A, 0x30, 0x01, 0x80, 0x01, 0x00};   // USB VID 0x303A, PID 0x8001, 버전 0x0001
  info->createCharacteristic(BLEUUID((uint16_t)0x2A50), BLECharacteristic::PROPERTY_READ)->setValue(pnp, sizeof(pnp));
  info->createCharacteristic(BLEUUID((uint16_t)0x2A29), BLECharacteristic::PROPERTY_READ)->setValue("PadKM");
  info->start();
  BLEService *battery = server->createService(BLEUUID((uint16_t)0x180F));
  uint8_t level = 100;
  battery->createCharacteristic(BLEUUID((uint16_t)0x2A19), BLECharacteristic::PROPERTY_READ)->setValue(&level, 1);
  battery->start();

  startAdvertising();
  Serial.println("padkm ready");
}

void loop() {
  readSerial();

  if (needAdvertise) {
    needAdvertise = false;
    delay(100);
    BLEDevice::startAdvertising();
  }
  if (needConnParams) {
    needConnParams = false;
    server->updateConnParams(connHandle, CONN_MIN, CONN_MAX, 0, CONN_TIMEOUT);
  }

  static uint32_t lastReport = 0, demoStep = 0, lastLinkCheck = 0, lastSecTry = 0;
  uint32_t now = millis();

  // 1초마다 링크의 실제 암호화 상태를 확인한다. 인증 완료 콜백이 오지 않아도
  // 암호화돼 있으면 전송을 풀고, 연결만 되고 암호화가 안 된 채면 다시 요청한다.
  if (now - lastLinkCheck >= 1000) {
    lastLinkCheck = now;
    if (connected) {
      if (linkState(nullptr)) {
        if (!paired) { paired = true; needConnParams = true; Serial.println("paired 1 (link check)"); }
      } else if (now - connectedAt >= 3000 && now - lastSecTry >= 5000) {
        lastSecTry = now;
        lastSecRc = ble_gap_security_initiate(connHandle);
        secRetryCount++;
        Serial.printf("security retry rc %d\n", lastSecRc);
      }
    }
  }
  if (now - lastReport >= 15) {
    lastReport = now;
    if (demo && paired) {
      // 한 변에 약 0.75초씩 사각형으로 이동
      uint32_t side = (demoStep++ / 50) % 4;
      accX += side == 0 ? 4 : side == 2 ? -4 : 0;
      accY += side == 1 ? 4 : side == 3 ? -4 : 0;
    }
    flushMouse();
  }
  if (keysDirty) {
    keysDirty = false;
    memcpy(lastKbd, keys, sizeof(keys));
    if (paired) notifyReport(1, keys, sizeof(keys));
  }
}
