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

Windows 첫 부팅의 **Getting devices ready**에서 멈추면 다음 부팅 전에 **Direct3D 11 (experimental)**을 끄고 같은 Windows 디스크로 설정을 계속합니다. 바탕 화면이 나온 뒤 Windows를 정상 종료하고 Direct3D를 켠 상태로 부팅해 그래픽 드라이버를 설치할 수 있습니다. `boot_status.txt`의 `uptime_sec`는 마지막으로 저장된 기록의 VM 실행 시간입니다. 앱을 강제 종료하면 마지막 기록이 남습니다.

로그인 후 검은 화면이면 **Display & Recovery → Windows Task Manager**를 엽니다. 작업 관리자가 보이면 **Windows Explorer**를 다시 시작합니다. 목록에 없으면 **Run new task**에서 `explorer.exe`를 실행합니다. 작업 관리자도 보이지 않으면 같은 메뉴에서 Windows 보안 화면을 열어 화면 출력이 계속되는지 확인할 수 있습니다. Direct3D를 켠 상태에서만 문제가 생기면 다음 부팅에 Direct3D를 끄고 비교합니다. [Microsoft의 Windows 검은 화면 문제 해결](https://support.microsoft.com/en-us/windows/hardware/display-graphics/troubleshooting-blank-screens-in-windows)

준비 스크립트는 SHA-256을 확인한 UTM v5.0.9-2 IPA에서 iOS 그래픽 프레임워크 여섯 개를 추출합니다. Xcode는 프레임워크와 라이선스를 앱에 포함하고 앱과 같은 서명으로 프레임워크를 서명합니다. 프레임워크 준비 없이 빌드하면 기본 Metal 프레임버퍼로 실행됩니다. [UTM v5.0.9-2](https://github.com/utmapp/UTM/releases/tag/v5.0.9-2)

## Windows에서 그래픽 가속 확인

1. `build/windows-directx/WindowsiOS-DirectX-ARM64.iso`를 iPad의 WindowsiOS 앱 `Shared` 폴더에 복사합니다. iPad에서 **Direct3D 11 (experimental)**을 켜고 Windows를 부팅합니다.
2. 게스트 Windows에서 `http://10.0.2.4/WindowsiOS-DirectX-ARM64.iso`를 내려받아 탑재합니다. 관리자 명령 프롬프트에서 아래 명령을 실행합니다. `D:`를 ISO가 실제로 연결된 드라이브 문자로 바꿉니다. 드라이버의 원본 INF, 카탈로그 및 바이너리가 ISO에 그대로 들어 있습니다. [서명된 VirtIO 3D WDDM v0.6 드라이버](https://github.com/utmapp/viogpu-wddm/releases/tag/v0.6)

   ```bat
   pnputil /add-driver "D:\Driver\*.inf" /subdirs /install
   ```

3. Windows를 다시 시작합니다. `dxdiag`의 디스플레이 탭에서 VirtIO 3D 어댑터와 Direct3D 가속을 확인합니다. ISO에 `Verify-DirectX.exe`가 있으면 셰이더까지 확인할 수 있습니다. 자체 빌드 시에는 Visual Studio C++ Build Tools가 설치된 Windows PC에서 `tools/build_windows_directx_probe.ps1`를 실행한 후 ISO를 다시 생성합니다. 검증 도구가 게스트의 VirtIO D3D11 장치에서 셰이더를 실행하고 예상 픽셀을 읽어야 통과입니다. [검증 도구 소스](../tools/windows_directx_smoke.c)

Direct3D 11은 실험적입니다. VirtIO 큐, 펜스, 스캔아웃 전환에는 호스트 테스트가 있습니다. 실제 iPad에서 드라이버 초기화와 GPU 셰이더 결과를 확인하는 단계가 남아 있습니다.

`boot_status.txt`에서 `gpu_guest_driver_ready: true`와 증가하는 `gpu_control_requests`를 확인합니다. 앱에 VirtIO GPU가 준비됐다는 상태만 표시되면 Windows가 드라이버를 로드했는지는 알 수 없습니다. `display_present_rate_hz`는 iPad에서 표시를 완료한 프레임의 빈도입니다. 게임 자체의 FPS와는 별도로 봅니다.

`WindowsiOS-DisplaySetup.zip`이 Shared 폴더에 있으면 게스트 브라우저에서 `http://10.0.2.4/WindowsiOS-DisplaySetup.zip`으로 받아 압축을 풉니다. 관리자로 `Install-Display-Driver.cmd`를 실행하고 Windows를 재시작한 뒤 `Check-Display.cmd`를 실행합니다. 이 도구는 VirtIO 어댑터에서 셰이더 실행과 픽셀 읽기를 검사합니다. 오버워치 설치 전 하드웨어 기능 수준 11_0 이상을 확인합니다. [오버워치 시스템 요구 사항](https://store.steampowered.com/app/2357570/Overwatch/)

Windows 시스템 드라이브와 별도로 게임을 저장하려면 `windows-games.hvsparse` 또는 `windows-games.img`를 `Machines/Win11`에 둡니다. 앱은 다음 부팅에 아카이브를 가상 디스크로 풀어 쓰기 가능한 보조 NVMe로 연결합니다. 게임 설치 중 늘어나는 데이터만큼 iPad의 물리 저장 공간도 필요합니다. 초기화된 Games 이미지에 도구가 포함되어 있으면 Games 드라이브의 **DisplaySetup**에서도 실행할 수 있습니다.

## 블루투스 입력과 전체화면

1. iPad의 **설정 → Bluetooth**에서 키보드와 마우스를 페어링한 뒤 Windows를 시작합니다. 키보드는 Windows로 HID 키를 전달합니다. 마우스 커서를 Windows 화면 위로 옮기면 이동, 왼쪽·오른쪽·가운데 클릭, 세로 스크롤을 전달합니다. [Apple Game Controller 키보드](https://developer.apple.com/documentation/gamecontroller/gckeyboard) · [Apple Game Controller 마우스](https://developer.apple.com/documentation/gamecontroller/gcmouse)
2. 상단에서 **Full Screen**을 선택합니다. 화면 비율은 유지하면서 Windows 화면이 앱 영역 전체를 사용합니다.
3. **Hide UI**는 상단 조작 바까지 숨깁니다. 화면을 세 손가락으로 탭하거나 키보드에서 **Ctrl+Alt+Esc**를 눌러 조작 바를 다시 표시합니다. **Exit Full Screen**을 누르면 일반 화면으로 돌아갑니다.

Metal은 VirtIO 화면 또는 커서의 상태가 바뀌거나 표시 영역이 달라졌을 때 프레임을 다시 제출합니다. 커서만 움직일 때는 이미 복사한 게스트 화면 텍스처를 재사용합니다. 진단 PNG는 새 프레임의 픽셀을 CPU에서 바로 읽을 수 있을 때 저장합니다. GPU 텍스처만 있는 프레임은 표시하고 다음 캡처 기회를 기다립니다.

VirtIO GPU에 처리할 명령, 펜스 또는 리셋이 없으면 Metal 렌더러 폴링을 건너뜁니다. 다른 vCPU의 그래픽 명령이나 비동기 펜스 완료는 렌더러를 담당하는 vCPU를 깨웁니다. CPU에서 복사하는 VirtIO 화면은 지원되는 경우 Metal 텍스처의 공유 버퍼에 직접 써서 중간 복사를 줄입니다.

iPad용 화면 셰이더는 Xcode 빌드 중에 컴파일합니다. 2D 화면은 변경된 영역만 공유 버퍼로 복사하고, 포인터가 이동하면 커서 텍스처를 재사용합니다. Windows가 부팅 디스크를 읽을 때 NVMe는 검증된 RAM 영역에 데이터를 직접 읽어 들입니다. [Metal 셰이더 라이브러리](https://developer.apple.com/documentation/metal/shader-libraries)

iPad는 기본적으로 Metal 출력의 긴 변을 최대 1920픽셀로 제한해 전체 화면 합성 부담을 줄입니다. Windows 안에서 선택한 해상도는 그대로 적용됩니다. 앱에서 **Display & Recovery → Native iPad Resolution**을 켜면 iPad의 전체 해상도를 사용합니다.

## 가상 CPU 선택

iPad 부팅 화면의 **Guest CPU**에서 가상 CPU 수를 조절합니다. 기본값은 4개입니다. iPadOS가 보고한 활성 프로세서 수에서 하나를 뺀 값을 상한으로 삼고, 2~8개 범위에서 설정합니다. 선택한 값은 다음 부팅에도 유지됩니다. 부팅 시 활성 프로세서 수가 줄었다면 그때의 상한을 적용합니다. 실제 적용된 개수는 부팅 상태와 `boot_status.txt`의 `cpus`에서 확인할 수 있습니다.

여러 작업을 동시에 실행한다면 4개와 6개로 같은 작업의 완료 시간을 비교해 보세요. 가상 CPU마다 변환 캐시와 스레드가 필요합니다. 화면 반응이 느려지거나 메모리가 부족해지면 Windows를 종료한 뒤 개수를 줄이세요.

## 게스트 RAM 선택

iPad 부팅 화면의 **Guest RAM**에서 2~16GiB를 256MiB 단위로 선택할 수 있습니다. 기본값은 4GiB이며, 선택한 용량은 저장되어 다음 부팅부터 적용됩니다. Windows 11 설치에는 4GiB 이상을 사용합니다.

| 모드 | 동작 |
| --- | --- |
| **Automatic** | VM 시작 시 앱의 가용 메모리를 확인합니다. 선택한 게스트 RAM과 앱 여유 768MiB가 들어가면 익명 메모리를 쓰고, 여유가 부족하면 파일을 매핑합니다. |
| **RAM** | 물리 메모리 경로를 사용합니다. 앱 메모리가 부족하면 부팅 전에 오류를 표시합니다. |
| **Storage** | 앱 전용 임시 파일을 사용합니다. 선택한 게스트 RAM보다 1GiB 이상의 여유 공간이 더 필요합니다. |

설정은 다음 VM 부팅에 적용됩니다. 파일 모드는 APFS에 공간을 예약한 뒤 게스트의 주소 공간에 매핑하고, 파일 이름을 제거합니다. 백그라운드에서 제한된 범위씩 비동기 쓰기 반영을 요청하며, VM을 종료하면 매핑과 할당된 공간이 해제됩니다. iPadOS가 페이지 회수와 앱 메모리 한도를 관리하며, 저장소 접근 지연과 메모리 압박은 기기에서 측정해야 합니다. [Apple 앱 가용 메모리 API](https://developer.apple.com/documentation/os/os_proc_available_memory) · [iPadOS Virtual Memory Swap](https://www.apple.com/newsroom/2022/10/ipados-16-is-available-today/)

기기의 가상 주소 공간이 부족하면 해당 기능을 지원하는 개발 프로비저닝 프로필에서 Extended Virtual Addressing 및 Increased Memory Limit을 활성화한 후 `CODE_SIGN_ENTITLEMENTS=WindowsiOS-Memory.entitlements`로 서명해 시험할 수 있습니다. [Apple Extended Virtual Addressing](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.extended-virtual-addressing) · [Apple Increased Memory Limit](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.developer.kernel.increased-memory-limit)

## 테스트 및 출처

`make test-ipad`는 가상 CPU 수 제한, 분기 캐시 무효화와 주소 공간 ID 재사용, 코어별 메모리 쓰기 권한 추적, VirtIO GPU 명령, RAM 매핑, NVMe 쓰기를 확인합니다. macOS와 Linux에서 실행할 수 있습니다. `HV_BENCH_CPU=1 build/test_windows_cpu`는 32개 페이지의 분기 대상을 등록하고 사용자 분기 캐시를 초기화하는 작업을 2,000회 반복해 소요 시간을 출력합니다. 이 테스트는 호스트에서 실행하며 Windows 전체 실행 성능은 별도로 측정해야 합니다.

주소 캐시의 짧은 목록이 넘치면 채워진 슬롯의 비트맵을 이용해 사용자·커널 항목을 정리합니다. GPU 펜스 완료는 토큰으로 조회하고 완료된 요청을 한 번에 회수합니다. `HV_BENCH_CPU=1 build/test_windows_cpu`와 `HV_BENCH_GPU=1 build/test_windows_gpu`에서 내부 작업 시간을 출력합니다. Linux x64 호스트의 3회 비교 중앙값에서 4,096페이지의 사용자 TLB 정리 1,000회는 111.0ms에서 12.4ms로, 펜스 완료 신호 51,200개는 17.35ms에서 0.96ms로 줄었습니다. iPad에서 게임 실행과 FPS를 측정하는 단계는 남아 있습니다.

GitHub Actions의 **Build WindowsiOS for iPad**는 `main`에 푸시할 때마다 `macos-15-intel`에서 테스트와 iPad용 arm64 Xcode Release 빌드를 실행합니다. 수동 실행 시에는 `macos-26`도 선택할 수 있습니다.

폴더블 기기의 힌지 감지 기능을 포함해 빌드하려면 Xcode 27.1 이상이 필요합니다. [Apple UIHingeInteraction](https://developer.apple.com/documentation/uikit/uihingeinteraction)

빌드가 성공하면 **WindowsiOS-iPad** 아티팩트에서 미서명 `WindowsiOS-iPad-unsigned.ipa`, 드라이버 ISO, SHA-256 파일을 받습니다. 실기기에 설치하려면 개발 서명이 필요합니다. [GitHub Actions 빌드 아티팩트](https://docs.github.com/en/actions/how-tos/manage-workflow-runs/download-workflow-artifacts)

VirtIO GPU 및 RAM 파일 구현은 HengeWindows의 코드를 WindowsiOS의 PCIe 장치, 실행 수명 주기 및 화면 출력에 맞춰 이식했습니다. [HengeWindows 소스](https://github.com/jsuooo/HengeWindows) · [라이선스 고지](../THIRD_PARTY_NOTICES.md)
