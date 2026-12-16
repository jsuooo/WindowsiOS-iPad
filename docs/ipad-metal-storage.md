# iPad에서 Direct3D 11과 저장소 기반 RAM 사용

## 빌드

Apple Silicon Mac에서 원본의 Windows ARM64 디스크 및 UEFI 준비 절차를 사용합니다. Xcode와 XcodeGen으로 앱을 빌드하고, Xcode의 Signing & Capabilities에서 본인의 개발 팀과 번들 ID를 지정합니다. [원본 WindowsiOS 빌드 절차](../README.md#building-provisioning--deploying)

```sh
python3 -m venv build/directx-env
build/directx-env/bin/python -m pip install -r ios/scripts/windows_directx_requirements.txt
build/directx-env/bin/python ios/scripts/fetch_windows_directx.py
./scripts/build_ios_deps.sh
make -j4 ios-lib
(cd ios && xcodegen generate && open WindowsiOS.xcodeproj)
```

처음 부팅하기 전에 파일 앱의 **나의 iPad → Windows 11 → Machines → Win11**에 `code.fd`, `vars.fd`, `windows11.hvsparse` 또는 준비된 `windows11.img`를 넣고 JIT를 활성화합니다. Actions의 IPA에는 Windows 게스트 디스크와 UEFI 파일이 들어 있지 않습니다. 부팅 준비가 끝나지 않으면 이 화면에 필요한 파일이나 오류가 표시되고, 앱의 파일 폴더에 `boot_status.txt`도 저장됩니다. [Windows 디스크 준비](../README.md#building-provisioning--deploying)

준비 스크립트는 SHA-256을 확인한 UTM v5.0.9-2 IPA에서 iOS 그래픽 프레임워크 여섯 개를 추출합니다. Xcode는 프레임워크와 라이선스를 앱에 포함하고 앱과 같은 서명으로 프레임워크를 서명합니다. 프레임워크 준비 없이 빌드하면 기본 Metal 프레임버퍼로 실행됩니다. [UTM v5.0.9-2](https://github.com/utmapp/UTM/releases/tag/v5.0.9-2)

## Windows PC에서 USB로 부팅 파일 확인 및 전송

iPad에 앱을 설치한 상태에서 iPad를 잠금 해제하고, Windows PC에 USB로 연결한 다음 iPad의 컴퓨터 신뢰 요청을 승인합니다. Windows용 Apple Devices 또는 iTunes의 USB 드라이버가 필요합니다. PowerShell에서 저장소 루트로 이동해 확인합니다. [Apple의 컴퓨터 신뢰 안내](https://support.apple.com/109054)

```powershell
py -m pip install pymobiledevice3==11.77.5
py scripts/sync_ipad_boot.py
```

부팅 파일이 준비된 PC에서 iPad의 앱을 닫고 다음 명령을 실행합니다. `--source-dir`은 `code.fd`, `vars.fd`, `windows11.hvsparse` 또는 `windows11.img`가 들어 있는 폴더입니다. 서명 과정에서 바뀐 번들 ID를 자동으로 찾지 못하면 `--bundle-id`로 지정할 수 있습니다.

```powershell
py scripts/sync_ipad_boot.py --source-dir .\work
```

스크립트는 iPad의 `Machines/Win11`에 빠진 파일만 복사합니다. Windows 디스크는 복사가 끝난 뒤 앱이 인식하는 이름으로 바뀝니다. 전송을 시작하기 전에 기존 파일을 확인하며, 같은 이름의 불완전한 파일이 있으면 파일 앱에서 옮긴 후 다시 실행합니다. iPad에서 **Check Boot Files**를 눌러 파일 목록을 갱신한 다음 **Boot Windows 11**을 누릅니다.

## Windows에서 그래픽 가속 확인

1. `build/windows-directx/WindowsiOS-DirectX-ARM64.iso`를 iPad의 WindowsiOS 앱 `Shared` 폴더에 복사합니다. iPad에서 **Direct3D 11 (experimental)**을 켜고 Windows를 부팅합니다.
2. 게스트 Windows에서 `http://10.0.2.4/WindowsiOS-DirectX-ARM64.iso`를 내려받아 탑재합니다. 관리자 명령 프롬프트에서 아래 명령을 실행합니다. `D:`를 ISO가 실제로 연결된 드라이브 문자로 바꿉니다. 드라이버의 원본 INF, 카탈로그 및 바이너리가 ISO에 그대로 들어 있습니다. [서명된 VirtIO 3D WDDM v0.6 드라이버](https://github.com/utmapp/viogpu-wddm/releases/tag/v0.6)

   ```bat
   pnputil /add-driver "D:\Driver\*.inf" /subdirs /install
   ```

3. Windows를 다시 시작합니다. `dxdiag`의 디스플레이 탭에서 VirtIO 3D 어댑터와 Direct3D 가속을 확인합니다. ISO에 `Verify-DirectX.exe`가 있으면 셰이더까지 확인할 수 있습니다. 자체 빌드 시에는 Visual Studio C++ Build Tools가 설치된 Windows PC에서 `tools/build_windows_directx_probe.ps1`를 실행한 후 ISO를 다시 생성합니다. 검증 도구가 게스트의 VirtIO D3D11 장치에서 셰이더를 실행하고 예상 픽셀을 읽어야 통과입니다. [검증 도구 소스](../tools/windows_directx_smoke.c)

Direct3D 11은 실험적입니다. VirtIO 큐, 펜스, 스캔아웃 전환에는 호스트 테스트가 있습니다. 실제 iPad에서 드라이버 초기화와 GPU 셰이더 결과를 확인하는 단계가 남아 있습니다.

## 블루투스 입력과 전체화면

1. iPad의 **설정 → Bluetooth**에서 키보드와 마우스를 페어링한 뒤 Windows를 시작합니다. 키보드는 Windows로 HID 키를 전달합니다. 마우스 커서를 Windows 화면 위로 옮기면 이동, 왼쪽·오른쪽·가운데 클릭, 세로 스크롤을 전달합니다. [Apple Game Controller 키보드](https://developer.apple.com/documentation/gamecontroller/gckeyboard) · [Apple Game Controller 마우스](https://developer.apple.com/documentation/gamecontroller/gcmouse)
2. 상단에서 **Full Screen**을 선택합니다. 화면 비율은 유지하면서 Windows 화면이 앱 영역 전체를 사용합니다.
3. **Hide UI**는 상단 조작 바까지 숨깁니다. 화면을 세 손가락으로 탭하거나 키보드에서 **Ctrl+Alt+Esc**를 눌러 조작 바를 다시 표시합니다. **Exit Full Screen**을 누르면 일반 화면으로 돌아갑니다.

Metal은 VirtIO 화면 또는 커서의 상태가 바뀌거나 표시 영역이 달라졌을 때 프레임을 다시 제출합니다. 커서만 움직일 때는 이미 복사한 게스트 화면 텍스처를 재사용합니다. 진단 PNG는 새 프레임이 표시됐을 때 저장하며, PNG 인코딩 중에도 화면 크기 조회와 입력을 계속 처리할 수 있습니다.

VirtIO GPU에 처리할 명령, 펜스 또는 리셋이 없으면 Metal 렌더러 폴링을 건너뜁니다. 다른 vCPU의 그래픽 명령이나 비동기 펜스 완료는 렌더러를 담당하는 vCPU를 깨웁니다. CPU에서 복사하는 VirtIO 화면은 지원되는 경우 Metal 텍스처의 공유 버퍼에 직접 써서 중간 복사를 줄입니다.

## 게스트 RAM 선택

| 모드 | 동작 |
| --- | --- |
| **Automatic** | VM 시작 시 앱의 가용 메모리를 확인합니다. 게스트 4GiB와 앱 여유 768MiB가 들어가면 익명 메모리를 쓰고, 여유가 부족하면 파일을 매핑합니다. |
| **RAM** | 물리 메모리 경로를 사용합니다. 앱 메모리가 부족하면 부팅 전에 오류를 표시합니다. |
| **Storage** | 앱 전용 임시 파일을 사용합니다. 게스트 RAM과 별도 여유 공간 1GiB를 합쳐 최소 5GiB가 필요합니다. |

설정은 다음 VM 부팅에 적용됩니다. 파일 모드는 APFS에 공간을 예약한 뒤 게스트의 주소 공간에 매핑하고, 파일 이름을 제거합니다. 백그라운드에서 제한된 범위씩 비동기 쓰기 반영을 요청하며, VM을 종료하면 매핑과 할당된 공간이 해제됩니다. iPadOS가 페이지 회수와 앱 메모리 한도를 관리하며, 저장소 접근 지연과 메모리 압박은 기기에서 측정해야 합니다. [Apple 앱 가용 메모리 API](https://developer.apple.com/documentation/os/os_proc_available_memory) · [iPadOS Virtual Memory Swap](https://www.apple.com/newsroom/2022/10/ipados-16-is-available-today/)

기기의 가상 주소 공간이 부족하면 해당 기능을 지원하는 개발 프로비저닝 프로필에서 Extended Virtual Addressing 및 Increased Memory Limit을 활성화한 후 `CODE_SIGN_ENTITLEMENTS=WindowsiOS-Memory.entitlements`로 서명해 시험할 수 있습니다. [Apple Extended Virtual Addressing](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.extended-virtual-addressing) · [Apple Increased Memory Limit](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit)

## 테스트 및 출처

`make test-ipad`는 모의 GPU 백엔드로 VirtIO 명령, 스캔아웃, 펜스와 커서 갱신을 확인하고, 디스크 RAM 매핑의 실패 복구를 확인합니다. macOS와 Linux에서 실행할 수 있습니다. GitHub Actions의 **Build WindowsiOS for iPad**는 `main` 대상 PR과 `main` 푸시에서 `macos-15-intel`로 테스트와 iPad용 arm64 Xcode Release 빌드를 실행합니다. 수동 실행 시에는 `macos-26`도 선택할 수 있습니다.

폴더블 기기의 힌지 감지 기능을 포함해 빌드하려면 Xcode 27.1 이상이 필요합니다. [Apple UIHingeInteraction](https://developer.apple.com/documentation/uikit/uihingeinteraction)

빌드가 성공하면 **WindowsiOS-iPad** 아티팩트에서 미서명 `WindowsiOS-iPad-unsigned.ipa`, 드라이버 ISO, SHA-256 파일을 받습니다. 실기기에 설치하려면 개발 서명이 필요합니다. [GitHub Actions 빌드 아티팩트](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

VirtIO GPU 및 RAM 파일 구현은 HengeWindows의 코드를 WindowsiOS의 PCIe 장치, 실행 수명 주기 및 화면 출력에 맞춰 이식했습니다. [HengeWindows 소스](https://github.com/jsuooo/HengeWindows) · [라이선스 고지](../THIRD_PARTY_NOTICES.md)
