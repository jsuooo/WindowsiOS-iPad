// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

struct SessionView: View {
    @ObservedObject var vm: VMViewModel
    @AppStorage("winios.nativeDisplayResolution") private var nativeDisplayResolution = false
    private let uiHaptic = UIImpactFeedbackGenerator(style: .light)
    private var hardwareInputEnabled: Bool { vm.isVMRunning && vm.activeSafariURL == nil }

    var body: some View {
        GeometryReader { geo in
            let size = geo.size
            let laptopActive = vm.isLaptopLayoutActive(for: size)

            ZStack {
                Color(red: 0.02, green: 0.025, blue: 0.04).ignoresSafeArea()

                // Invisible UIKit host for iOS 27.1 UIHingeInteraction & system edge-gesture deferral
                HingeSensorView { statusRaw, angleDeg in
                    vm.updateHinge(statusRaw: statusRaw, angleDegrees: angleDeg, viewportSize: size)
                }
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)

                Group {
                    if laptopActive {
                        surfaceLaptopClamshellLayout(geo: geo)
                            .transition(.opacity)
                    } else {
                        surfaceStudioOpenLayout(geo: geo)
                            .transition(.opacity)
                    }
                }
                .allowsHitTesting(vm.isVMRunning)
                .accessibilityHidden(!vm.isVMRunning)

                if !vm.isVMRunning {
                    ViewThatFits(in: .vertical) {
                        surfaceHeroBootOverlay(laptopActive: laptopActive)
                            .fixedSize(horizontal: false, vertical: true)
                        ScrollView {
                            surfaceHeroBootOverlay(laptopActive: laptopActive)
                                .frame(maxWidth: .infinity)
                        }
                    }
                    .padding(20)
                    .frame(
                        maxWidth: .infinity,
                        maxHeight: laptopActive ? size.height * 0.50 : .infinity,
                        alignment: .center
                    )
                    .frame(maxHeight: .infinity, alignment: laptopActive ? .top : .center)
                } else if vm.controlBarVisible && vm.presentedFrames == 0 {
                    VStack(spacing: 8) {
                        ProgressView("Waiting for the Windows display…")
                        if vm.firstFrameDelayed {
                            Text("The first frame is taking longer than expected. For details, open boot_status.txt in the Windows 11 folder in Files.")
                                .font(.footnote)
                                .multilineTextAlignment(.center)
                        }
                    }
                    .tint(.white)
                    .foregroundStyle(.white)
                    .padding(14)
                    .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 10))
                    .frame(maxWidth: 340)
                    .padding(.horizontal, 20)
                    .frame(maxHeight: laptopActive ? size.height * 0.50 : .infinity)
                    .frame(maxHeight: .infinity, alignment: laptopActive ? .top : .center)
                    .allowsHitTesting(false)
                }
            }
            .onChange(of: size) { _, newSize in
                WinIOSBridge.shared.updateScreenSize(newSize, scale: UIScreen.main.scale)
            }
            .sheet(item: $vm.activeSafariURL) { item in
                SafariSheet(url: item.url)
                    .ignoresSafeArea()
                    .preferredColorScheme(.dark)
            }
        }
        .task(id: vm.isVMRunning) {
            await vm.waitForFirstFrame()
        }
        .ignoresSafeArea()
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
    }

    // MARK: - 1. Sleek Midnight-Sapphire Surface Laptop Ultra Clamshell Mode (Folded)

    @ViewBuilder
    private func surfaceLaptopClamshellLayout(geo: GeometryProxy) -> some View {
        let totalW = geo.size.width
        let totalH = geo.size.height
        let lidH = (totalH * 0.50).rounded(.down)
        let deckH = max(180.0, totalH - lidH)
        let topCameraBezel = max(geo.safeAreaInsets.top > 20 ? geo.safeAreaInsets.top - 8 : 9.0, 9.0)

        VStack(spacing: 0) {
            // TOP 50%: Razor-Bezel Obsidian-Glass Surface Display Lid
            ZStack {
                // Anodized Midnight-Obsidian Lid Chassis + Diamond-Cut Outer Rim
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.038, green: 0.046, blue: 0.072),
                                Color(red: 0.020, green: 0.024, blue: 0.038),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.64, green: 0.75, blue: 0.96).opacity(0.28),
                                        Color(red: 0.45, green: 0.56, blue: 0.78).opacity(0.10),
                                        Color.black.opacity(0.60),
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.85
                            )
                    )

                VStack(spacing: 0) {
                    // Top Micro-Bezel with Windows Hello Studio Camera + IR Sensor Array
                    ZStack {
                        HStack(spacing: 7) {
                            Circle()
                                .fill(Color(red: 0.10, green: 0.12, blue: 0.18))
                                .frame(width: 3.5, height: 3.5)
                            ZStack {
                                Circle()
                                    .fill(Color(red: 0.05, green: 0.07, blue: 0.12))
                                    .frame(width: 5.5, height: 5.5)
                                    .overlay(Circle().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.4))
                                Circle()
                                    .fill(Color(red: 0.45, green: 0.65, blue: 1.0).opacity(0.55))
                                    .frame(width: 1.6, height: 1.6)
                                    .offset(x: -0.8, y: -0.8)
                            }
                            Circle()
                                .fill(vm.isJITLive ? Color.white.opacity(0.32) : Color.orange.opacity(0.6))
                                .frame(width: 2.4, height: 2.4)
                        }
                    }
                    .frame(height: topCameraBezel)

                    // Edge-to-Edge PixelSense-Style Display Glass
                    MetalDisplayView(
                        trackpadMode: $vm.trackpadMode,
                        rightClickArmed: $vm.rightClickArmed,
                        keyboardVisible: .constant(false),
                        hardwareInputEnabled: hardwareInputEnabled,
                        nativeDisplayResolution: nativeDisplayResolution,
                        onThreeFingerTap: {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                                vm.enterFullScreen()
                            }
                        }
                    )
                    .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.07), lineWidth: 0.5)
                    )
                    .padding(.horizontal, 6)

                    // Whisper-Minimal Lower Display Chin (zero toolbar clutter!)
                    ZStack {
                        HStack(spacing: 5) {
                            WindowsLogoMark(size: 7.5, color: Color.white.opacity(0.22))
                            Text("SURFACE")
                                .font(.system(size: 7.5, weight: .semibold))
                                .tracking(2.2)
                                .foregroundStyle(Color.white.opacity(0.22))
                        }

                        HStack {
                            Spacer()
                            // Discreet posture switch micro-trigger in bottom-right bezel corner
                            Button {
                                uiHaptic.impactOccurred(intensity: 0.5)
                                vm.cyclePostureMode(viewportSize: geo.size)
                            } label: {
                                Text(vm.hingeAngleDegrees.map { String(format: "%.0f°", $0) } ?? vm.postureMode.rawValue.uppercased())
                                    .font(.system(size: 8.0, weight: .medium, design: .monospaced))
                                    .foregroundStyle(Color.white.opacity(0.28))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1.5)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                    }
                    .frame(height: 15)
                }
            }
            .frame(width: totalW, height: lidH)

            // BOTTOM 50%: Midnight-Sapphire CNC Aluminum Surface Keyboard + Haptic Glass Touchpad Deck
            LaptopDeckView(vm: vm)
                .frame(width: totalW, height: deckH)
        }
        .frame(width: totalW, height: totalH)
    }

    // MARK: - 2. Open / Unfolded Surface Book Studio Mode (180° Flat Inner / Landscape Canvas)

    @ViewBuilder
    private func surfaceStudioOpenLayout(geo: GeometryProxy) -> some View {
        let w = geo.size.width
        let h = geo.size.height
        let isPortrait = h > w
        let fullScreen = vm.postureMode == .fullScreen
        let controlsHidden = fullScreen && !vm.controlBarVisible && vm.isVMRunning
        let safeTop = max(geo.safeAreaInsets.top + 8.0, isPortrait ? 54.0 : 12.0)
        let safeBottom = max(geo.safeAreaInsets.bottom + 8.0, 12.0)
        let framedHeight = isPortrait ? min((w - 20) * 0.76, h * 0.64) : h - 14

        ZStack {
            if fullScreen {
                Color.black.ignoresSafeArea()
            } else {
                studioObsidianBackdrop(size: geo.size)
            }
            VStack(spacing: fullScreen ? 0 : 14) {
                if isPortrait && !fullScreen {
                    Spacer(minLength: safeTop + (vm.controlBarVisible ? 44 : 8))
                }
                framedStudioDisplay(
                    maxWidth: max(1, fullScreen ? w : w - (isPortrait ? 20 : 16)),
                    maxHeight: max(1, fullScreen ? h : framedHeight),
                    fullScreen: fullScreen
                )
                if isPortrait && !fullScreen {
                    surfaceStudioFooterStrip(viewportSize: geo.size)
                        .padding(.horizontal, 18)
                    Spacer(minLength: safeBottom)
                }
            }

            if vm.controlBarVisible {
                surfaceStudioCommandPill(viewportSize: geo.size)
                    .padding(.top, safeTop)
                    .padding(.horizontal, 14)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .transition(.move(edge: .top).combined(with: .opacity))
            } else if !controlsHidden {
                Button {
                    uiHaptic.impactOccurred()
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        vm.controlBarVisible = true
                    }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(vm.isJITLive ? Color.white.opacity(0.85) : Color.orange)
                            .frame(width: 5, height: 5)
                        WindowsLogoMark(size: 10, color: .white.opacity(0.90))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(red: 0.05, green: 0.065, blue: 0.11).opacity(0.82), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color(red: 0.72, green: 0.82, blue: 1.0).opacity(0.24), lineWidth: 0.65)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show controls")
                .padding(.top, safeTop)
                .padding(.trailing, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
    }

    private func studioObsidianBackdrop(size: CGSize) -> some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.024, green: 0.030, blue: 0.050),
                    Color(red: 0.012, green: 0.015, blue: 0.026),
                    Color(red: 0.030, green: 0.038, blue: 0.064),
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            // Subtle sculpted metallic light ribbon behind the display
            EllipticalGradient(
                colors: [
                    Color(red: 0.20, green: 0.28, blue: 0.46).opacity(0.22),
                    Color(red: 0.08, green: 0.12, blue: 0.22).opacity(0.06),
                    Color.clear,
                ],
                center: .init(x: 0.5, y: 0.44),
                startRadiusFraction: 0.05,
                endRadiusFraction: 0.62
            )
        }
        .ignoresSafeArea()
    }

    private func framedStudioDisplay(maxWidth: CGFloat, maxHeight: CGFloat, fullScreen: Bool) -> some View {
        let fbAspect: CGFloat = (vm.fbWidth > 0 && vm.fbHeight > 0)
            ? CGFloat(vm.fbWidth) / CGFloat(vm.fbHeight)
            : (4.0 / 3.0)
        let fittedW = fullScreen ? maxWidth : min(maxWidth, maxHeight * fbAspect)
        let fittedH = fullScreen ? maxHeight : fittedW / fbAspect
        let border: CGFloat = fullScreen ? 0 : 3.5

        return ZStack {
            if !fullScreen {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.black)
                    .shadow(color: .black.opacity(0.75), radius: 26, x: 0, y: 12)
            }

            MetalDisplayView(
                trackpadMode: $vm.trackpadMode,
                rightClickArmed: $vm.rightClickArmed,
                keyboardVisible: $vm.systemKeyboardVisible,
                hardwareInputEnabled: hardwareInputEnabled,
                nativeDisplayResolution: nativeDisplayResolution,
                onControlsShortcut: { vm.controlBarVisible = true },
                onThreeFingerTap: {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                        vm.toggleControls()
                    }
                }
            )
            .accessibilityLabel("Windows display")
            .accessibilityAction(named: Text("Show controls")) { vm.controlBarVisible = true }
            .clipShape(RoundedRectangle(cornerRadius: fullScreen ? 0 : 8.5, style: .continuous))
            .padding(border)
        }
        .frame(width: fittedW + 2 * border, height: fittedH + 2 * border)
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color(red: 0.72, green: 0.82, blue: 1.0).opacity(0.32),
                            Color(red: 0.44, green: 0.54, blue: 0.74).opacity(0.12),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.85
                )
                .opacity(fullScreen ? 0 : 1)
                .allowsHitTesting(false)
        )
    }

    private func surfaceStudioFooterStrip(viewportSize: CGSize) -> some View {
        VStack(spacing: 10) {
            HStack {
                Text("DEVICE_NAME = SURFACE_DUO_ULTRA")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(Color(red: 0.72, green: 0.80, blue: 0.95).opacity(0.55))

                Spacer()

                HStack(spacing: 5) {
                    Circle()
                        .fill(vm.isJITLive ? Color.white.opacity(0.75) : Color.orange)
                        .frame(width: 4.5, height: 4.5)
                    Text("WIN11 ARM64 · \(vm.runningGuestMemoryMB) MiB")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Color.white.opacity(0.45))
                }
            }

            // Quick Studio Action Strip for Portrait Open Mode
            HStack(spacing: 8) {
                studioQuickTile(title: "Laptop Deck", icon: "laptopcomputer", prominent: true) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        vm.postureMode = .laptop
                        vm.systemKeyboardVisible = false
                    }
                    SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
                }

                studioQuickTile(title: "Antigravity", icon: "sparkles") {
                    vm.launchGuestAntigravity()
                }

                studioQuickTile(title: "Paint", icon: "paintbrush.pointed") {
                    vm.launchGuestPaint()
                }

                studioQuickTile(title: "Edge Web", icon: "globe") {
                    vm.launchGuestEdgeBrowser()
                }

                studioQuickTile(title: "Explorer", icon: "folder") {
                    WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x08)
                }

                studioQuickTile(title: "Keyboard", icon: "keyboard", active: vm.systemKeyboardVisible) {
                    vm.systemKeyboardVisible.toggle()
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color(red: 0.055, green: 0.070, blue: 0.115).opacity(0.72))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color(red: 0.68, green: 0.78, blue: 0.98).opacity(0.16), lineWidth: 0.65)
                )
        )
    }

    private func studioQuickTile(
        title: String,
        icon: String,
        active: Bool = false,
        prominent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            uiHaptic.impactOccurred(intensity: 0.6)
            action()
        } label: {
            VStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 13.5, weight: .medium))
                Text(title)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(
                active || prominent
                    ? Color(red: 0.05, green: 0.07, blue: 0.11)
                    : Color(red: 0.92, green: 0.95, blue: 1.0)
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 9)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(
                        active || prominent
                            ? Color(red: 0.88, green: 0.93, blue: 1.0)
                            : Color(red: 0.10, green: 0.13, blue: 0.20).opacity(0.85)
                    )
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(Color.white.opacity(active || prominent ? 0.0 : 0.10), lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Smoked-Obsidian Surface Studio Floating Command Pill

    private func surfaceStudioCommandPill(viewportSize: CGSize) -> some View {
        let fullScreen = vm.postureMode == .fullScreen
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // Authentic 4-pane Start button
                Button {
                    uiHaptic.impactOccurred(intensity: 0.65)
                    WinIOSBridge.shared.sendWindowsKey()
                } label: {
                    HStack(spacing: 6) {
                        WindowsLogoMark(size: 10.5, color: Color(red: 0.05, green: 0.07, blue: 0.11))
                        Text("Start")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Color(red: 0.05, green: 0.07, blue: 0.11))
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6.5)
                    .background(Color(red: 0.90, green: 0.94, blue: 1.0), in: Capsule())
                }
                .buttonStyle(.plain)

                studioPillItem(
                    icon: fullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    label: fullScreen ? "Exit Full Screen" : "Full Screen"
                ) {
                    if fullScreen { vm.leaveFullScreen() }
                    else { vm.enterFullScreen() }
                }

                if fullScreen && vm.isVMRunning {
                    studioPillItem(icon: "eye.slash", label: "Hide UI") {
                        vm.toggleControls()
                    }
                    .accessibilityHint("Tap the display with three fingers or press Control, Alt and Escape to show controls.")
                }

                studioPillItem(icon: "laptopcomputer", label: "Laptop") {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        vm.postureMode = .laptop
                        vm.systemKeyboardVisible = false
                    }
                    SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
                }

                studioPillItem(icon: "sparkles", label: "Antigravity") {
                    vm.launchGuestAntigravity()
                }

                studioPillItem(icon: "paintbrush.pointed", label: "Paint") {
                    vm.launchGuestPaint()
                }

                studioPillItem(icon: "globe", label: "Edge") {
                    vm.launchGuestEdgeBrowser()
                }

                studioPillItem(
                    icon: vm.useSafariForOAuth ? "safari" : "network",
                    label: vm.useSafariForOAuth ? "OAuth: Safari" : "OAuth: Edge",
                    active: vm.useSafariForOAuth
                ) {
                    vm.toggleOAuthBrowserMode()
                }

                studioPillItem(icon: "keyboard", label: "Keys", active: vm.systemKeyboardVisible) {
                    vm.systemKeyboardVisible.toggle()
                }

                studioPillItem(
                    icon: vm.trackpadMode ? "rectangle.and.hand.point.up.left" : "hand.tap",
                    label: vm.trackpadMode ? "Trackpad" : "Touch",
                    active: vm.trackpadMode
                ) {
                    vm.trackpadMode.toggle()
                }

                studioPillItem(icon: "computermouse", label: "R-Click", active: vm.rightClickArmed) {
                    vm.rightClickArmed.toggle()
                }

                Menu {
                    Button("Windows Task Manager", systemImage: "waveform.path.ecg", action: openTaskManager)
                    Button("Windows Security Screen", systemImage: "lock.shield") {
                        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe0), NSNumber(value: 0xe2)], key: 0x4c)
                    }
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Toggle("Native iPad Resolution", isOn: $nativeDisplayResolution)
                    }
                } label: {
                    Label("Display & Recovery", systemImage: "display")
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                }

                studioPillItem(icon: "power", label: "") {
                    WinIOSBridge.shared.pressPowerButton()
                }

                if !fullScreen {
                    studioPillItem(icon: "chevron.up", label: "") {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.86)) {
                            vm.toggleControls()
                        }
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6.5)
            .background(
                Capsule()
                    .fill(Color(red: 0.045, green: 0.058, blue: 0.096).opacity(0.88))
            )
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color(red: 0.72, green: 0.82, blue: 1.0).opacity(0.22), lineWidth: 0.65)
            )
            .shadow(color: .black.opacity(0.55), radius: 14, x: 0, y: 6)
        }
    }

    private func openTaskManager() {
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe0), NSNumber(value: 0xe1)], key: 0x29)
    }

    private func studioPillItem(
        icon: String,
        label: String,
        active: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            uiHaptic.impactOccurred(intensity: 0.6)
            action()
        } label: {
            HStack(spacing: 4.5) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                if !label.isEmpty {
                    Text(label)
                        .font(.system(size: 11.5, weight: .medium))
                }
            }
            .foregroundStyle(
                active
                    ? Color(red: 0.05, green: 0.07, blue: 0.11)
                    : Color(red: 0.92, green: 0.95, blue: 1.0)
            )
            .padding(.horizontal, label.isEmpty ? 9 : 10.5)
            .padding(.vertical, 6.5)
            .background(
                Capsule().fill(
                    active
                        ? Color(red: 0.86, green: 0.92, blue: 1.0)
                        : Color.white.opacity(0.07)
                )
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 3. SURFACE_LAPTOP_ULTRA Boot / Portal Hero Overlay

    private func surfaceHeroBootOverlay(laptopActive: Bool) -> some View {
        VStack(spacing: laptopActive ? 11 : 16) {
            HStack(spacing: 9) {
                WindowsLogoMark(size: laptopActive ? 14 : 17, color: .white)
                Text("Windows 11")
                    .font(.system(size: laptopActive ? 13.5 : 15.5, weight: .semibold, design: .monospaced))
                    .tracking(2.0)
                    .foregroundStyle(.white)
            }

            Text(vm.vmStatusText)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)

            if vm.isUnpacking {
                ProgressView(value: vm.unpackProgress, total: 1.0)
                    .tint(.white)
                    .frame(maxWidth: 260)
            } else if vm.isStarting {
                ProgressView()
                    .tint(.white)
                    .accessibilityLabel("Starting Windows")
            }

            HStack(spacing: 14) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(vm.isJITLive ? Color.white : Color.orange)
                        .frame(width: 5.5, height: 5.5)
                    Text(vm.isJITLive ? "TXM JIT LIVE" : vm.jitStatusText.uppercased())
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.80))
                }

                Text("·")
                    .foregroundStyle(.white.opacity(0.35))

                Text("\(vm.availableMemoryMB) MB HEADROOM")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.60))
            }

            if !vm.isUnpacking && !vm.isStarting {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    guestHardwareControls
                }
                if vm.direct3DRuntimeInstalled {
                    Toggle("Direct3D 11 (experimental)", isOn: $vm.direct3DEnabled)
                        .font(.footnote)
                    if vm.direct3DEnabled {
                        Text("If Windows setup stalls, turn this off before the next boot.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 10) {
                    if !vm.isJITLive {
                        Button {
                            vm.requestStikDebugJIT()
                        } label: {
                            Text("ENABLE JIT")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .tracking(1.0)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        uiHaptic.impactOccurred()
                        vm.startOrRetry()
                    } label: {
                        Text("BOOT WINDOWS 11")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .tracking(1.1)
                            .foregroundStyle(Color(red: 0.04, green: 0.05, blue: 0.09))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .background(Color(red: 0.92, green: 0.95, blue: 1.0), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(laptopActive ? 18 : 26)
        .frame(maxWidth: 420)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(red: 0.04, green: 0.052, blue: 0.088).opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            Color(red: 0.74, green: 0.84, blue: 1.0).opacity(0.32),
                            Color(red: 0.40, green: 0.50, blue: 0.72).opacity(0.10),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
        )
        .shadow(color: .black.opacity(0.70), radius: 24, x: 0, y: 10)
    }

    private var guestHardwareControls: some View {
        let guestGiB = Double(vm.guestMemoryMB) / 1024
        let size = guestGiB.formatted(.number.precision(.fractionLength(0...2)))
        let minimum = Double(WinIOSBridge.minimumGuestMemoryMB)
        let maximum = Double(WinIOSBridge.maximumGuestMemoryMB)
        return VStack(spacing: 8) {
            Stepper(value: $vm.guestCPUCount, in: 2...WinIOSBridge.maximumGuestCPUCount) {
                Text("Guest CPU · \(vm.guestCPUCount) vCPUs")
                    .font(.footnote.monospacedDigit())
            }
            .accessibilityLabel("Guest CPU count")
            .accessibilityValue("\(vm.guestCPUCount) virtual CPUs")
            Text("Guest RAM · \(size) GiB")
                .font(.footnote.monospacedDigit())
            Slider(
                value: Binding(
                    get: { Double(vm.guestMemoryMB) },
                    set: { vm.guestMemoryMB = Int($0) }
                ),
                in: minimum...maximum,
                step: 256
            ) {
                Text("Guest RAM size")
            }
            .accessibilityValue(Text("\(size) GiB"))
            Picker("Guest RAM backing", selection: $vm.guestMemoryMode) {
                Text("Automatic").tag(WinIOSGuestMemoryMode.automatic)
                Text("RAM").tag(WinIOSGuestMemoryMode.physical)
                Text("Storage").tag(WinIOSGuestMemoryMode.storage)
            }
            .pickerStyle(.segmented)
        }
    }
}
