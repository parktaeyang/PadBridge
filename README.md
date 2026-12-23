# PadBridge

맥북의 키보드와 트랙패드로 아이패드를 조작합니다. iCloud 로그인이 안 되어 유니버설 컨트롤(Universal Control)을 쓸 수 없는 환경을 위한 개인용 도구입니다.

```
맥북 앱(PadBridge) --USB 시리얼--> ESP32-S3 동글(PadKM) --블루투스 HID--> 아이패드
```

아이패드에는 앱을 설치하지 않습니다. 아이패드는 동글을 일반 블루투스 키보드·마우스로 인식합니다.

## 준비물

- macOS 13 이상, Command Line Tools (`swiftc`)
- ESP32-S3 개발 보드 (ESP32-S3-DevKitC-1 호환, USB 포트 2개 중 "USB" 표기 포트 사용)
- USB-C 데이터 케이블
- `arduino-cli` 와 Espressif 공식 `esp32:esp32` 보드 패키지 (3.3.12에서 확인)

## 1. 동글 펌웨어 올리기

```bash
brew install arduino-cli
arduino-cli core update-index
arduino-cli core install esp32:esp32

cd firmware
arduino-cli compile --fqbn "esp32:esp32:esp32s3:CDCOnBoot=cdc,PartitionScheme=huge_app" --build-path /tmp/padkm_build padkm
arduino-cli upload  --fqbn "esp32:esp32:esp32s3:CDCOnBoot=cdc,PartitionScheme=huge_app" --input-dir /tmp/padkm_build --port /dev/cu.usbmodemXXXX padkm
```

포트 이름은 `ls /dev/cu.usbmodem*` 로 확인합니다. 외부 라이브러리는 필요 없습니다.

## 2. 아이패드 페어링

아이패드 설정 > Bluetooth 에서 "PadKM"을 눌러 페어링합니다.

펌웨어를 고쳐 서비스 구성이 바뀐 뒤에는 페어링을 새로 해야 합니다. 아이패드에서 "이 기기 지우기"를 하고, 동글 쪽 정보는 아래 명령으로 지웁니다.

```bash
python3 tools/sercmd.py /dev/cu.usbmodemXXXX 1 "!"
```

## 3. 맥 앱 빌드와 실행

```bash
./build.sh
open build/PadBridge.app
```

처음 실행하면 시스템 설정 > 개인정보 보호 및 보안 > 손쉬운 사용 에서 PadBridge를 허용해야 합니다. 임시(ad-hoc) 서명이라 다시 빌드하면 권한을 다시 허용해야 할 수 있습니다.

## 사용법

- **⌃⌥⌘P**: 맥북 모드 ↔ 아이패드 모드 전환
- **화면 가장자리**: 포인터를 아이패드 쪽 화면 끝에서 조금 더 밀면 아이패드로 넘어가고, 아이패드에서 맥북 쪽 끝으로 조금 더 밀면 돌아옵니다. 아이패드 위치(왼쪽/오른쪽/사용 안 함)는 메뉴 막대 아이콘에서 고릅니다.
- 아이패드 모드에서는 키보드·트랙패드·클릭·스크롤이 아이패드로만 전달되고, 맥북 포인터는 숨겨진 채 고정됩니다.
- Caps Lock 도 아이패드로 전달됩니다.
- 동글이 뽑히면 자동으로 맥북 모드로 돌아옵니다.

## 시리얼 명령 (115200, 한 줄에 하나)

| 명령 | 의미 |
| --- | --- |
| `M dx dy` | 포인터 상대 이동 |
| `S dz dh` | 세로/가로 스크롤 |
| `B mask` | 버튼 상태 (1 왼쪽, 2 오른쪽, 4 가운데, 8 뒤로, 16 앞으로) |
| `K mods k1 … k6` | 키보드 상태 (HID 수정키 바이트 + 사용 코드 6개) |
| `R` | 모두 떼기 |
| `D` | 데모(포인터 사각형 이동) 켜기/끄기 |
| `?` | 상태 출력 |
| `!` | 페어링 정보 삭제 |

## 폴더 구성

- `Sources/` 맥 메뉴 막대 앱 (입력 감시, 시리얼 전송)
- `firmware/padkm/` ESP32-S3 동글 펌웨어
- `tools/` 시리얼 명령·상태 기록 도구
- `archive/` 맥북 내장 블루투스를 HID 주변기기로 쓰려던 초기 시도 (macOS가 페어링을 거부해 중단)

## 제한

- 클립보드·파일 공유는 지원하지 않습니다.
- 맥북은 아이패드 포인터의 실제 위치를 알 수 없어, 가장자리에서 돌아오는 시점은 보낸 이동량으로 추정합니다. 아이패드의 포인터 가속에 따라 어긋날 수 있습니다.
- 지구본(fn) 키는 전달되지 않습니다.

## 참고

구조와 펌웨어의 시리얼 명령 처리·HID 리포트 맵은 [Snouzy/glisse](https://github.com/Snouzy/glisse)(MIT)를 참고했습니다. 라이선스 전문은 `third_party/glisse-LICENSE.txt`에 있습니다.
