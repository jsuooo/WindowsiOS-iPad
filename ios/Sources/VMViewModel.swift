// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import SafariServices
import SwiftUI
import UIKit

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.preferredBarTintColor = UIColor(red: 0.045, green: 0.058, blue: 0.096, alpha: 1.0)
        vc.preferredControlTintColor = UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

enum PostureMode: String, CaseIterable {
    case auto = "Auto"
    case laptop = "Laptop"
    case fullScreen = "Full Screen"

    var iconName: String {
        switch self {
        case .auto: return "sparkles"
        case .laptop: return "laptopcomputer"
        case .fullScreen: return "ipad.landscape"
        }
    }
}

enum DeckLayout: String, CaseIterable {
    case split = "Split"
    case trackpad = "Trackpad"
    case keyboard = "Keyboard"

    var iconName: String {
        switch self {
        case .split: return "laptopcomputer"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .keyboard: return "keyboard"
        }
    }

    var next: DeckLayout {
        switch self {
        case .split: return .trackpad
        case .trackpad: return .keyboard
        case .keyboard: return .split
        }
    }
}

@MainActor
final class VMViewModel: ObservableObject {
    @Published var isJITLive: Bool = false
    @Published var isDebuggerAttached: Bool = false
    @Published var isVMRunning: Bool = false
    @Published private(set) var isStarting: Bool = false
    @Published var isUnpacking: Bool = false
    @Published var unpackProgress: Double = 0
    @Published var jitStatusText: String = "Checking JIT..."
    @Published var vmStatusText: String = "Initializing..."
    @Published var fbWidth: UInt32 = 0
    @Published var fbHeight: UInt32 = 0
    @Published var presentedFrames: UInt64 = 0
    @Published private(set) var firstFrameDelayed = false
    @Published var availableMemoryMB: UInt64 = 0
    @Published private(set) var runningGuestMemoryMB: UInt64 = 0
    @Published var guestCPUCount = WinIOSBridge.shared.guestCPUCount {
        didSet { WinIOSBridge.shared.guestCPUCount = guestCPUCount }
    }
    @Published var guestMemoryMB = WinIOSBridge.shared.guestMemoryMB {
        didSet { WinIOSBridge.shared.guestMemoryMB = guestMemoryMB }
    }
    @Published var guestMemoryMode = WinIOSBridge.shared.guestMemoryMode {
        didSet { WinIOSBridge.shared.guestMemoryMode = guestMemoryMode }
    }
    @Published var direct3DEnabled = WinIOSBridge.shared.direct3DEnabled {
        didSet { WinIOSBridge.shared.direct3DEnabled = direct3DEnabled }
    }
    let direct3DRuntimeInstalled = WinIOSBridge.shared.direct3DRuntimeInstalled

    @Published var usbKeyboardReady: Bool = false
    @Published var usbTabletReady: Bool = false
    @Published var usbEventsDelivered: UInt64 = 0

    // iOS 27.1 UIHinge state (0 = unknown, 1 = closed, 2 = partiallyOpen, 3 = fullyOpen)
    @Published var hingeStatusRaw: Int = 0
    @Published var hingeAngleDegrees: Double? = nil

    @Published var postureMode: PostureMode = .auto
    @Published var deckLayout: DeckLayout = .split
    @Published var controlBarVisible: Bool = true
    @Published var trackpadMode: Bool = false
    @Published var rightClickArmed: Bool = false
    @Published var systemKeyboardVisible: Bool = false
    @Published var activeSafariURL: IdentifiableURL? = nil
    @Published var useSafariForOAuth: Bool = WinIOSBridge.shared.useSafariForGuestLinks

    private var didAutoLaunchAttempt = false
    private var oauthPollTimer: Timer? = nil

    init() {
        let bridge = WinIOSBridge.shared
        bridge.installTrapGuard()
        bridge.onStateChanged = { [weak self] in
            Task { @MainActor in
                self?.syncFromBridge()
            }
        }
        syncFromBridge()
        startOAuthPoller()
    }

    private func startOAuthPoller() {
        oauthPollTimer?.invalidate()
        oauthPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let b = WinIOSBridge.shared
                if b.takeGuestOAuthDone() {
                    if self.activeSafariURL != nil {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.activeSafariURL = nil
                    }
                }
                if let urlStr = b.takeGuestOpenURL(), let u = URL(string: urlStr) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.activeSafariURL = IdentifiableURL(url: u)
                }
            }
        }
    }

    func toggleOAuthBrowserMode() {
        useSafariForOAuth.toggle()
        WinIOSBridge.shared.useSafariForGuestLinks = useSafariForOAuth
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func isLaptopLayoutActive(for size: CGSize) -> Bool {
        switch postureMode {
        case .laptop:
            return true
        case .fullScreen:
            return false
        case .auto:
            if UIDevice.current.userInterfaceIdiom == .pad { return false }
            // Hardware hinge folded into laptop posture (partiallyOpen == 2, or live hinge angle 30°..166°)
            if hingeStatusRaw == 2 {
                return true
            }
            if let deg = hingeAngleDegrees {
                return deg >= 30.0 && deg <= 166.0
            }
            // Fallback when UIHinge hasn't reported yet: portrait inner screen defaults to Laptop
            let isUnfoldedInner = max(size.width, size.height) > 780 && min(size.width, size.height) > 580
            if hingeStatusRaw == 0 && isUnfoldedInner && size.height > size.width {
                return true
            }
            return false
        }
    }

    func updateHinge(statusRaw: Int, angleDegrees: Double?, viewportSize: CGSize) {
        let wasPartiallyOpen = (hingeStatusRaw == 2)
        hingeStatusRaw = statusRaw
        hingeAngleDegrees = angleDegrees
        if postureMode == .auto && statusRaw == 2 && !wasPartiallyOpen {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        }
    }

    func cyclePostureMode(viewportSize: CGSize) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch postureMode {
        case .auto:
            postureMode = .laptop
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        case .laptop:
            enterFullScreen()
        case .fullScreen:
            leaveFullScreen()
        }
    }

    func enterFullScreen() {
        postureMode = .fullScreen
        controlBarVisible = true
        systemKeyboardVisible = false
    }

    func leaveFullScreen() {
        postureMode = .auto
        controlBarVisible = true
        systemKeyboardVisible = false
    }

    func toggleControls() {
        controlBarVisible.toggle()
        if !controlBarVisible { systemKeyboardVisible = false }
    }

    func launchGuestEdgeBrowser() {
        // Win+R -> "msedge" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            let msedgeHids: [UInt8] = [0x10, 0x16, 0x08, 0x07, 0x0a, 0x08, 0x28] // m s e d g e Enter
            for (idx, code) in msedgeHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.045) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestAntigravity() {
        // Win+R -> "antigravity" -> Enter (registered in HKCU\...\App Paths\antigravity.exe)
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // a n t i g r a v i t y Enter
            let agHids: [UInt8] = [0x04, 0x11, 0x17, 0x0c, 0x0a, 0x15, 0x04, 0x19, 0x0c, 0x17, 0x1c, 0x28]
            for (idx, code) in agHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.040) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestPaint() {
        // Win+R -> "mspaint" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // m s p a i n t Enter
            let paintHids: [UInt8] = [0x10, 0x16, 0x13, 0x04, 0x0c, 0x11, 0x17, 0x28]
            for (idx, code) in paintHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.042) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func syncFromBridge() {
        let b = WinIOSBridge.shared
        isJITLive = b.isJITLive
        isDebuggerAttached = b.isDebuggerAttached
        let running = b.isVMRunning
        if isVMRunning && !running {
            controlBarVisible = true
            systemKeyboardVisible = false
        }
        isVMRunning = running
        isStarting = b.isStarting
        isUnpacking = b.isUnpacking
        unpackProgress = b.unpackProgress
        jitStatusText = b.jitStatusText
        vmStatusText = b.vmStatusText
        let frame = b.framebufferSize
        fbWidth = UInt32(frame.width)
        fbHeight = UInt32(frame.height)
        presentedFrames = b.presentedFrames
        availableMemoryMB = b.availableMemoryMB
        runningGuestMemoryMB = b.runningGuestMemoryMB
        usbKeyboardReady = b.usbKeyboardReady
        usbTabletReady = b.usbTabletReady
        usbEventsDelivered = b.usbEventsDelivered
    }

    func onAppBecameActive() {
        let b = WinIOSBridge.shared
        defer { syncFromBridge() }
        if !b.isJITLive && b.isDebuggerAttached {
            _ = b.tryAcquireJIT(true)
        }
        guard !b.isVMRunning && !b.isStarting && !b.isUnpacking else { return }
        let bootFilesReady = b.refreshBootFilesStatus()
        if b.isJITLive && !didAutoLaunchAttempt && bootFilesReady {
            didAutoLaunchAttempt = true
            b.prepareAndStart(with: nil)
        }
    }

    func startOrRetry() {
        let bridge = WinIOSBridge.shared
        bridge.prepareAndStart(with: nil)
        if bridge.isStarting || bridge.isUnpacking || bridge.isVMRunning {
            didAutoLaunchAttempt = true
        }
        syncFromBridge()
    }

    func waitForFirstFrame() async {
        firstFrameDelayed = false
        let bridge = WinIOSBridge.shared
        let clock = ContinuousClock()
        let helpDeadline = clock.now + .seconds(30)
        while isVMRunning && presentedFrames == 0 && !Task.isCancelled {
            let frames = bridge.presentedFrames
            if frames > 0 {
                presentedFrames = frames
                return
            }
            if !firstFrameDelayed && clock.now >= helpDeadline {
                firstFrameDelayed = true
            }
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
        }
    }

    func requestStikDebugJIT() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        var urlStr = "stikjit://enable-jit?bundle-id=\(bundleID)&pid=\(getpid())"
        if let scriptPath = Bundle.main.path(forResource: "henge-jit", ofType: "js"),
           let script = try? String(contentsOfFile: scriptPath, encoding: .utf8),
           let data = script.data(using: .utf8) {
            let b64 = data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .trimmingCharacters(in: CharacterSet(charactersIn: "="))
            if let encoded = b64.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
                urlStr += "&script-data=\(encoded)"
            }
        }
        if let url = URL(string: urlStr) {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }
}
