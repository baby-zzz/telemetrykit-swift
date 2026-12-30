import Foundation
import Testing
import TelemetryKit
#if canImport(UIKit)
import UIKit
#endif
#if canImport(UIKit) && canImport(SwiftUI)
import SwiftUI
#endif
@testable import TelemetryKitAutoInstrumentation

@Suite(.serialized)
struct ReplayCompanionTests {
    // MARK: - Platform-free companion logic (runs on macOS & iOS)

    @Test func autoInstrumentationSessionReplayDefaultsOff() {
        let defaults = TelemetryAutoInstrumentation.Options()
        #expect(!defaults.sessionReplay)
    }

    @Test func markerTreeNestsChildrenAndBlocksDescendantMarkers() {
        var nextID = 10
        let entries = [
            ReplayMarkerEntry(markerID: 1, role: .container, rect: WireframeRect(left: 0, top: 0, width: 300, height: 500),
                              identifier: "screen", blocked: false, zIndex: 0),
            ReplayMarkerEntry(markerID: 2, role: .button, rect: WireframeRect(left: 20, top: 40, width: 120, height: 44),
                              identifier: "play-btn", blocked: false, zIndex: 1),
            ReplayMarkerEntry(markerID: 3, role: .video, rect: WireframeRect(left: 10, top: 100, width: 280, height: 180),
                              identifier: "camera-feed", blocked: true, zIndex: 2),
            ReplayMarkerEntry(markerID: 4, role: .text, rect: WireframeRect(left: 20, top: 120, width: 100, height: 20),
                              identifier: "secret-overlay", blocked: false, zIndex: 1),
            ReplayMarkerEntry(markerID: 5, role: .container, rect: .zero, identifier: "invisible", blocked: false, zIndex: 3),
        ]

        let roots = ReplayMarkerTree.buildNodes(from: entries, nextID: &nextID)
        #expect(roots.count == 1)
        #expect(roots[0].identifier == "screen")
        #expect(roots[0].children.count == 2) // play-btn and camera-feed; secret-overlay dropped inside blocked camera-feed; invisible dropped
        #expect(roots[0].children[0].identifier == "play-btn")
        #expect(roots[0].children[1].identifier == "camera-feed")
        #expect(roots[0].children[1].blocked)
        #expect(roots[0].children[1].children.isEmpty)
    }

    @Test func markerTreeEnrichesMatchingUIKitControlsWithoutDuplicating() {
        var nextID = 100
        let uiKitChildren = [
            WireframeNode(id: 1, role: .input, rect: WireframeRect(left: 20, top: 50, width: 260, height: 40), zIndex: 1),
        ]
        let markers = [
            ReplayMarkerEntry(markerID: 10, role: .input, rect: WireframeRect(left: 20, top: 50, width: 260, height: 40),
                              identifier: "email-input", blocked: false, zIndex: 0),
            ReplayMarkerEntry(markerID: 11, role: .button, rect: WireframeRect(left: 20, top: 110, width: 260, height: 44),
                              identifier: "submit-btn", blocked: false, zIndex: 1),
        ]
        let merged = ReplayMarkerTree.merge(uiKitChildren: uiKitChildren, markers: markers, nextID: &nextID)
        #expect(merged.count == 2)
        #expect(merged[0].role == .input && merged[0].identifier == "email-input")
        #expect(merged[1].role == .button && merged[1].identifier == "submit-btn")
    }

    @Test func settleDefaultsAreConfigurable() {
        let url = URL(string: "https://monitoring.test/replay/ingest")!
        let defaults = ReplayConfiguration(ingestURL: url, accessTokenProvider: { nil })
        #expect(defaults.settleDelay == 0.25)
        #expect(defaults.maxSettleWait == 1.0)
        let custom = ReplayConfiguration(ingestURL: url, accessTokenProvider: { nil }, settleDelay: 0.1, maxSettleWait: 2)
        #expect(custom.settleDelay == 0.1)
        #expect(custom.maxSettleWait == 2)
    }

    @Test func throttlerCapturesOnceAfterABurstSettles() {
        var throttler = ReplayCaptureThrottler()
        #expect(!throttler.pending)
        // A 200 ms crossfade reports changes every 50 ms; each one pushes the capture 250 ms past itself
        var captureAt = 0.0
        for step in 0..<5 {
            let now = 10.0 + Double(step) * 0.05
            let delay = throttler.noteChange(now: now, interval: 0.5, settle: 0.25, maxWait: 1.0)
            #expect(delay == 0.25)
            captureAt = now + delay
        }
        #expect(throttler.pending)
        #expect(abs(captureAt - 10.45) < 0.0001)
        throttler.didCapture(at: captureAt)
        #expect(!throttler.pending)
    }

    @Test func throttlerCapturesAtTheCapWhenChangesNeverSettle() {
        var throttler = ReplayCaptureThrottler()
        var now = 5.0
        var captureAt: Double?
        while captureAt == nil, now < 20 {
            let delay = throttler.noteChange(now: now, interval: 0.5, settle: 0.25, maxWait: 1.0)
            // The wait that would run past the cap is cut to it; the next change would arrive after the capture
            if now + delay >= 5.0 + 1.0 - 0.0001, delay < 0.25 { captureAt = now + delay }
            now += 0.1
        }
        #expect(abs((captureAt ?? 0) - 6.0) < 0.0001)
    }

    @Test func aMovingFingerIsFollowedFiveTimesASecondOrLessWhereSnapshotsAreSlow() {
        var throttler = ReplayCaptureThrottler()
        #expect(throttler.movingDelay(now: 1, interval: 0.5, cost: 0) == 0)
        throttler.didCapture(at: 1)
        #expect(abs(throttler.movingDelay(now: 1.05, interval: 0.5, cost: 0.004) - 0.15) < 0.0001)
        #expect(abs(throttler.movingDelay(now: 1.05, interval: 0.5, cost: 0.015) - 0.25) < 0.0001)
        // Never slower than any other change is
        #expect(abs(throttler.movingDelay(now: 1.05, interval: 0.5, cost: 1) - 0.45) < 0.0001)
        #expect(throttler.movingDelay(now: 3, interval: 0.5, cost: 1) == 0)
    }

    @Test func throttlerKeepsCapturesApartAndFirstChangeIsNotDelayedByEarlierOnes() {
        var throttler = ReplayCaptureThrottler()
        _ = throttler.noteChange(now: 1, interval: 0.5, settle: 0.25, maxWait: 1.0)
        throttler.didCapture(at: 1.25)
        // Next change just after a capture waits for the minimum spacing, not only the settle time
        #expect(abs(throttler.noteChange(now: 1.3, interval: 0.5, settle: 0.25, maxWait: 1.0) - 0.45) < 0.0001)
        throttler.cancelPending()
        #expect(!throttler.pending)
        // A change long after the last capture starts a fresh wait
        #expect(throttler.noteChange(now: 9, interval: 0.5, settle: 0.25, maxWait: 1.0) == 0.25)
    }

    // MARK: - UIKit + SwiftUI capture tests

    #if canImport(UIKit)
    @MainActor
    @Test func wireframeCaptureMapsRolesStatesAndRespectsPrivacy() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let root = UIView(frame: window.bounds)
        window.rootViewController?.view.addSubview(root)

        let safeLabel = UILabel(frame: CGRect(x: 16, y: 40, width: 200, height: 24))
        safeLabel.text = "Monitor"

        let privateLabel = UILabel(frame: CGRect(x: 16, y: 72, width: 200, height: 24))
        privateLabel.text = "Jane's Nursery"

        let textField = UITextField(frame: CGRect(x: 16, y: 110, width: 300, height: 44))
        textField.accessibilityIdentifier = "name-input-jane@example.com"
        textField.text = "super secret field value"
        textField.placeholder = "secret placeholder"

        let textView = UITextView(frame: CGRect(x: 16, y: 164, width: 300, height: 80))
        textView.text = "private notes"

        let toggle = UISwitch(frame: CGRect(x: 16, y: 260, width: 51, height: 31))
        toggle.isOn = true
        toggle.isEnabled = false

        let button = UIButton(frame: CGRect(x: 16, y: 310, width: 140, height: 44))
        button.accessibilityIdentifier = "save-button"
        button.setTitle("Save", for: .normal)
        button.isSelected = true

        let imageView = UIImageView(frame: CGRect(x: 16, y: 370, width: 100, height: 100))
        imageView.accessibilityIdentifier = "avatar"

        let metalView = UIView(frame: CGRect(x: 16, y: 480, width: 200, height: 120))
        metalView.layer.addSublayer(CAMetalLayer())

        let customBlocked = UIView(frame: CGRect(x: 16, y: 610, width: 200, height: 50))
        customBlocked.accessibilityIdentifier = "blocked-box"
        let childInBlocked = UILabel(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        childInBlocked.text = "Hidden"
        customBlocked.addSubview(childInBlocked)

        let hiddenLabel = UILabel(frame: CGRect(x: 16, y: 680, width: 100, height: 20))
        hiddenLabel.text = "Should Not Appear"
        hiddenLabel.isHidden = true

        [safeLabel, privateLabel, textField, textView, toggle, button, imageView, metalView, customBlocked, hiddenLabel].forEach(root.addSubview)

        let snapshot = try #require(WireframeCapture.capture(
            windows: [window],
            safeLabels: ["Monitor", "Save"],
            blockedIdentifiers: ["blocked-box"],
            screenName: "monitor",
            timestampMs: 1234
        ))
        let nodes = flattenNodes(snapshot.roots)

        let capturedSafe = nodes.first { $0.role == .text && $0.label == "Monitor" }
        #expect(capturedSafe != nil)

        let capturedPrivate = nodes.first { $0.role == .text && $0.rect.top == 72 }
        #expect(capturedPrivate?.label == nil)
        #expect(capturedPrivate?.maskedTextLength == 16)

        let capturedInputs = nodes.filter { $0.role == .input }
        try #require(capturedInputs.count == 2)
        #expect(capturedInputs.allSatisfy { $0.label == nil && $0.maskedTextLength == 0 && $0.children.isEmpty })
        #expect(capturedInputs[0].identifier == TelemetryScrub.emailRedacted)

        let capturedSwitch = nodes.first { $0.role == .switch }
        #expect(capturedSwitch?.state == Set<NodeState>([.checked, .disabled]))

        let capturedButton = nodes.first { $0.role == .button && $0.identifier == "save-button" }
        #expect(capturedButton?.label == "Save")
        #expect(capturedButton?.state.contains(.selected) == true)

        let capturedImage = nodes.first { $0.role == .image && $0.identifier == "avatar" }
        #expect(capturedImage?.blocked == true && capturedImage?.children.isEmpty == true)

        let capturedMetal = nodes.first { $0.role == .video && $0.rect.top == 480 }
        #expect(capturedMetal?.blocked == true && capturedMetal?.children.isEmpty == true)

        let capturedBlocked = nodes.first { $0.identifier == "blocked-box" }
        #expect(capturedBlocked?.blocked == true && capturedBlocked?.children.isEmpty == true)

        #expect(!nodes.contains { $0.rect.top == 680 })
    }

    @MainActor
    @Test func wireframeCaptureExtractsVisualStylesAndPrunesUnstyledLayoutContainers() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()

        // Pure unstyled wrapper around multiple controls -> must be pruned and children hoisted
        let wrapper = UIView(frame: CGRect(x: 16, y: 40, width: 358, height: 220))
        window.rootViewController?.view.addSubview(wrapper)

        let card = UIView(frame: CGRect(x: 0, y: 0, width: 358, height: 120))
        card.backgroundColor = UIColor(red: 1, green: 1, blue: 1, alpha: 1)
        card.layer.cornerRadius = 12
        card.layer.borderWidth = 1.5
        card.layer.borderColor = UIColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1).cgColor

        let heading = UILabel(frame: CGRect(x: 12, y: 12, width: 200, height: 24))
        heading.text = "Header"
        heading.font = .systemFont(ofSize: 18, weight: .bold)
        heading.textColor = UIColor(red: 0.1, green: 0.1, blue: 0.1, alpha: 1)
        heading.textAlignment = .center
        heading.accessibilityTraits.insert(.header)
        card.addSubview(heading)

        let bodyLabel = UILabel(frame: CGRect(x: 12, y: 44, width: 200, height: 20))
        bodyLabel.text = "Details"
        bodyLabel.textAlignment = .right
        card.addSubview(bodyLabel)

        let secondChild = UIButton(frame: CGRect(x: 0, y: 140, width: 140, height: 44))
        secondChild.setTitle("Continue", for: .normal)
        secondChild.backgroundColor = UIColor(red: 0.15, green: 0.39, blue: 0.92, alpha: 1)
        secondChild.layer.cornerRadius = 8

        wrapper.addSubview(card)
        wrapper.addSubview(secondChild)

        let snapshot = try #require(WireframeCapture.capture(
            windows: [window],
            safeLabels: ["Header", "Continue"],
            timestampMs: 5000
        ))
        let nodes = flattenNodes(snapshot.roots)

        // Unstyled layout wrapper (`358x220` at y=40 with 2 children) is pruned; styled `card` and `secondChild` remain
        #expect(!nodes.contains { $0.role == .container && $0.rect.height == 220 })

        let capturedCard = try #require(nodes.first { $0.role == .container && $0.rect.height == 120 })
        #expect(capturedCard.style?.backgroundColor == "#ffffff")
        #expect(capturedCard.style?.cornerRadius == 12)
        #expect(capturedCard.style?.borderWidth == 1.5)
        #expect(capturedCard.style?.borderColor == "#3366cc")

        let capturedHeading = try #require(nodes.first { $0.role == .text && $0.label == "Header" })
        #expect(capturedHeading.style?.isHeading == true)
        #expect(capturedHeading.style?.fontSize == 18)
        #expect(capturedHeading.style?.fontWeight == 700)
        #expect(capturedHeading.style?.textAlign == "center")
        #expect(capturedHeading.style?.textColor == "#1a1a1a")

        let capturedBody = try #require(nodes.first { $0.role == .text && $0.rect.height == 20 })
        #expect(capturedBody.label == nil) // not in safeLabels
        #expect(capturedBody.style?.textAlign == "right")

        let capturedButton = try #require(nodes.first { $0.role == .button && $0.label == "Continue" })
        #expect(capturedButton.style?.backgroundColor == "#2663eb")
        #expect(capturedButton.style?.cornerRadius == 8)
    }

    private final class FakeKeyboardWindow: UIWindow {}

    @MainActor
    @Test func theKeyboardsWindowDoesNotCoverTheScreen() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.isHidden = false
        let keyboard = FakeKeyboardWindow(frame: window.frame)
        keyboard.windowLevel = UIWindow.Level(10_000_001)
        keyboard.isHidden = false
        let snapshot = try #require(WireframeCapture.capture(windows: [window, keyboard], timestampMs: 1000))
        #expect(!snapshot.roots.contains { $0.role == .dialog })
        #expect(TapObserver.isKeyboard(windowClass: "UITextEffectsWindow"))
        #expect(!TapObserver.isKeyboard(windowClass: "UIWindow"))
    }

    @MainActor
    @Test func detectsThemeFromRootViewControllerThenWindow() throws {
        #expect(WireframeCapture.theme(for: .dark) == .dark)
        #expect(WireframeCapture.theme(for: .light) == .light)
        #expect(WireframeCapture.theme(for: .unspecified) == nil)

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        let controller = UIViewController()
        controller.overrideUserInterfaceStyle = .dark
        window.rootViewController = controller
        window.isHidden = false
        let snapshot = try #require(WireframeCapture.capture(windows: [window], timestampMs: 1000))
        #expect(snapshot.theme == .dark)
    }

    @MainActor
    @Test func swiftUIMarkerViewRegistersAndMergesWithWindowCapture() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.isHidden = false
        let marker = ReplayMarkerView(frame: CGRect(x: 24, y: 120, width: 200, height: 48))
        marker.role = .video
        marker.identifier = "swiftui-cam"
        marker.blocked = true
        window.addSubview(marker)
        defer { marker.removeFromSuperview() }

        let snapshot = try #require(WireframeCapture.capture(windows: [window], timestampMs: 1000))
        let nodes = flattenNodes(snapshot.roots)
        let cam = nodes.first { $0.identifier == "swiftui-cam" }
        #expect(cam?.role == .video)
        #expect(cam?.blocked == true)
        #expect(cam?.rect == WireframeRect(left: 24, top: 120, width: 200, height: 48))

        #if canImport(SwiftUI)
        struct SampleView: View {
            var body: some View {
                VStack(spacing: 8) {
                    Text("Camera").telemetryReplay(.video, id: "hosted-cam", blocked: true)
                    Text("Action").telemetryReplay(.button, id: "hosted-btn")
                }
                .frame(width: 240, height: 160)
                .telemetryReplay(.container, id: "hosted-root")
            }
        }
        let host = UIHostingController(rootView: SampleView())
        let hostWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        hostWindow.rootViewController = host
        hostWindow.makeKeyAndVisible()
        host.view.frame = hostWindow.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let hostedSnapshot = try #require(WireframeCapture.capture(windows: [hostWindow], timestampMs: 1100))
        let hostedNodes = flattenNodes(hostedSnapshot.roots)
        let rootNode = try #require(hostedNodes.first { $0.identifier == "hosted-root" && $0.role == .container })
        let camNode = try #require(hostedNodes.first { $0.identifier == "hosted-cam" && $0.role == .video && $0.blocked })
        let btnNode = try #require(hostedNodes.first { $0.identifier == "hosted-btn" && $0.role == .button && !$0.blocked })
        #expect(camNode.zIndex > rootNode.zIndex)
        #expect(btnNode.zIndex > rootNode.zIndex)
        #endif
    }

    @MainActor
    @Test func chromeBarBackgroundSpinnerIconsTitleAndTabBarAreNotMisclassified() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let barBackground = _UIBarBackground(frame: CGRect(x: 0, y: 0, width: 390, height: 113))
        let navImageView = UIImageView(frame: CGRect(x: 0, y: 0, width: 390, height: 113))
        navImageView.backgroundColor = UIColor(red: 46.0 / 255.0, green: 6.0 / 255.0, blue: 61.0 / 255.0, alpha: 1.0)
        barBackground.addSubview(navImageView)

        let titleControl = _UINavigationBarTitleControl(frame: CGRect(x: 120, y: 70, width: 150, height: 21))
        let titleLabel = UILabel(frame: CGRect(x: 0, y: 0, width: 150, height: 21))
        titleLabel.text = "Settings"
        titleLabel.accessibilityTraits = [.header]
        titleControl.addSubview(titleLabel)

        let spinner = UIActivityIndicatorView(style: .large)
        spinner.frame = CGRect(x: 176, y: 478, width: 37, height: 37)
        spinner.startAnimating()
        let spinnerInternalImage = UIImageView(frame: CGRect(x: 0, y: 0, width: 37, height: 37))
        spinner.addSubview(spinnerInternalImage)

        let tinyIcon = UIImageView(frame: CGRect(x: 20, y: 200, width: 24, height: 24))
        let zeroInheritedWrapper = UIView(frame: CGRect(x: 0, y: 59, width: 0, height: 0))
        let barButtonItem = UIImageView(frame: CGRect(x: 330, y: 4, width: 30, height: 30))
        barButtonItem.accessibilityIdentifier = "profile-avatar"
        zeroInheritedWrapper.addSubview(barButtonItem)

        let tabBar = UITabBar(frame: CGRect(x: 0, y: 761, width: 390, height: 83))
        let platter = UIView(frame: CGRect(x: 101, y: 0, width: 188, height: 62))
        let selectedContainer = SelectedContentView(frame: platter.bounds)
        let lens = _UILiquidLensView(frame: CGRect(x: 4, y: 4, width: 94, height: 54))
        let destOut = DestOutView(frame: CGRect(x: 0, y: 0, width: 94, height: 54))
        destOut.backgroundColor = .black

        let selTab1 = _UITabButton(frame: CGRect(x: 4, y: 4, width: 94, height: 54))
        let selIcon1 = UIImageView(frame: CGRect(x: 30, y: 8, width: 33, height: 25))
        let selLabel1 = UILabel(frame: CGRect(x: 10, y: 35, width: 74, height: 12))
        selLabel1.text = "Monitor"
        selTab1.addSubview(selIcon1)
        selTab1.addSubview(selLabel1)

        let selTab2 = _UITabButton(frame: CGRect(x: 90, y: 4, width: 94, height: 54))
        let selIcon2 = UIImageView(frame: CGRect(x: 30, y: 8, width: 34, height: 25))
        let selLabel2 = UILabel(frame: CGRect(x: 10, y: 35, width: 74, height: 12))
        selLabel2.text = "Cameras"
        selTab2.addSubview(selIcon2)
        selTab2.addSubview(selLabel2)
        selectedContainer.addSubview(selTab1)
        selectedContainer.addSubview(selTab2)

        let contentContainer = ContentView(frame: platter.bounds)
        let unselTab1 = _UITabButton(frame: CGRect(x: 4, y: 4, width: 94, height: 54))
        let unselIcon1 = UIImageView(frame: CGRect(x: 30, y: 8, width: 33, height: 25))
        let unselLabel1 = UILabel(frame: CGRect(x: 10, y: 35, width: 74, height: 12))
        unselLabel1.text = "Monitor"
        unselTab1.addSubview(unselIcon1)
        unselTab1.addSubview(unselLabel1)

        let unselTab2 = _UITabButton(frame: CGRect(x: 90, y: 4, width: 94, height: 54))
        let unselIcon2 = UIImageView(frame: CGRect(x: 30, y: 8, width: 34, height: 25))
        let unselLabel2 = UILabel(frame: CGRect(x: 10, y: 35, width: 74, height: 12))
        unselLabel2.text = "Cameras"
        unselTab2.addSubview(unselIcon2)
        unselTab2.addSubview(unselLabel2)
        contentContainer.addSubview(unselTab1)
        contentContainer.addSubview(unselTab2)

        platter.addSubview(selectedContainer)
        platter.addSubview(lens)
        platter.addSubview(contentContainer)
        platter.addSubview(destOut)
        tabBar.addSubview(platter)

        [barBackground, titleControl, spinner, tinyIcon, zeroInheritedWrapper, tabBar].forEach(window.addSubview)

        let snapshot = try #require(WireframeCapture.capture(
            windows: [window],
            safeLabels: ["Settings", "Monitor", "Cameras"],
            timestampMs: 2000
        ))
        let nodes = flattenNodes(snapshot.roots)

        let navBg = try #require(nodes.first { $0.rect.width == 390 && $0.rect.height == 113 })
        #expect(navBg.role == .container && !navBg.blocked)
        #expect(navBg.style?.backgroundColor == "#2e063d")

        #expect(!nodes.contains { $0.role == .button && $0.rect.approximatelyEquals(WireframeRect(left: 120, top: 70, width: 150, height: 21)) })
        let titleNode = try #require(nodes.first { $0.role == .text && $0.label == "Settings" })
        #expect(titleNode.style?.isHeading == true)

        let spinnerNode = try #require(nodes.first { $0.rect.approximatelyEquals(WireframeRect(left: 176, top: 478, width: 37, height: 37)) })
        #expect(spinnerNode.role == .icon && !spinnerNode.blocked)
        #expect(spinnerNode.icon == "spinner")

        let tinyIconNode = try #require(nodes.first { $0.rect.approximatelyEquals(WireframeRect(left: 20, top: 200, width: 24, height: 24)) })
        #expect(tinyIconNode.role == .icon && !tinyIconNode.blocked)

        let avatarNode = try #require(nodes.first { $0.identifier == "profile-avatar" })
        #expect(avatarNode.role == .image && avatarNode.blocked)

        // Internal dark DestOut mask and liquid lens skipped; overlapping _UITabButton items deduplicated
        #expect(!nodes.contains { $0.style?.backgroundColor == "#000000" && $0.rect.top >= 761 })
        let tabItems = nodes.filter { $0.role == .tab && $0.rect.height == 54 }
        #expect(tabItems.count == 2)
        #expect(tabItems[0].state.contains(.selected))
        #expect(tabItems[0].children.first(where: { $0.role == .icon })?.icon == "monitor")
        #expect(!tabItems[1].state.contains(.selected))
        #expect(tabItems[1].children.first(where: { $0.role == .icon })?.icon == "camera")
    }

    @MainActor
    @Test func symbolImagesAreIconsPhotosStayBlockedAndStatedIconsWin() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let root = UIView(frame: window.bounds)
        window.rootViewController?.view.addSubview(root)

        let symbol = UIImageView(image: UIImage(systemName: "plus"))
        symbol.frame = CGRect(x: 16, y: 40, width: 60, height: 60)
        symbol.accessibilityIdentifier = "add-camera-button"
        let template = UIImageView(image: UIImage(systemName: "star")?.withRenderingMode(.alwaysTemplate))
        template.frame = CGRect(x: 100, y: 40, width: 60, height: 60)
        let photo = UIImageView(frame: CGRect(x: 16, y: 120, width: 60, height: 60))
        photo.image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
        photo.accessibilityIdentifier = "avatar"
        let stated = UIImageView(frame: CGRect(x: 100, y: 120, width: 60, height: 60))
        stated.telemetryReplayIcon("people")
        let invalid = UIImageView(frame: CGRect(x: 180, y: 120, width: 20, height: 20))
        invalid.telemetryReplayIcon("Soak camera")
        [symbol, template, photo, stated, invalid].forEach(root.addSubview)

        let snapshot = try #require(WireframeCapture.capture(windows: [window], timestampMs: 1))
        let nodes = flattenNodes(snapshot.roots)
        let icons = nodes.filter { $0.role == .icon && !$0.blocked }
        #expect(icons.contains { $0.rect.left == 16 && $0.rect.top == 40 && $0.icon == "add" })
        #expect(icons.contains { $0.rect.left == 100 && $0.rect.top == 40 })
        #expect(icons.contains { $0.rect.left == 100 && $0.rect.top == 120 && $0.icon == "people" })
        #expect(nodes.contains { $0.role == .image && $0.blocked && $0.identifier == "avatar" })
        #expect(!nodes.contains { $0.icon == "Soak camera" })
    }

    @MainActor
    @Test func filledButtonKeepsItsTintAsBackground() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let root = UIView(frame: window.bounds)
        window.rootViewController?.view.addSubview(root)
        var config = UIButton.Configuration.filled()
        config.title = "Save"
        config.baseForegroundColor = .white
        let button = UIButton(configuration: config)
        button.tintColor = UIColor(red: 0.2, green: 0.4, blue: 0.9, alpha: 1)
        button.frame = CGRect(x: 16, y: 40, width: 140, height: 44)
        root.addSubview(button)
        let style = WireframeCapture.extractStyle(for: button, role: .button, blocked: false)
        #expect(style?.backgroundColor == "#3366e5")
        let plain = UIButton(type: .system)
        #expect(WireframeCapture.extractStyle(for: plain, role: .button, blocked: false)?.backgroundColor == nil)
    }

    @MainActor
    @Test func activityIndicatorIsASpinnerIconWithoutABox() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.frame = CGRect(x: 100, y: 200, width: 20, height: 20)
        spinner.startAnimating()
        spinner.backgroundColor = UIColor(white: 0, alpha: 0.6)
        spinner.layer.cornerRadius = 8
        spinner.layer.borderWidth = 1
        spinner.layer.borderColor = UIColor.white.cgColor
        window.addSubview(spinner)
        let snapshot = try #require(WireframeCapture.capture(windows: [window], safeLabels: [], timestampMs: 1))
        let node = try #require(flattenNodes(snapshot.roots).first { $0.rect.approximatelyEquals(WireframeRect(left: 100, top: 200, width: 20, height: 20)) })
        #expect(node.role == .icon && node.icon == "spinner" && !node.blocked)
        #expect(node.style?.backgroundColor == nil && node.style?.borderWidth == nil && node.style?.cornerRadius == nil)
    }

    @MainActor
    @Test func aRefreshControlIsARingWhilePulledASpinnerWhileItLoadsAndOtherwiseAbsent() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let list = UIScrollView(frame: window.bounds)
        list.contentInsetAdjustmentBehavior = .never
        list.contentSize = CGSize(width: 390, height: 2000)
        window.addSubview(list)
        let control = UIRefreshControl()
        list.addSubview(control)
        control.frame = CGRect(x: 0, y: -60, width: 390, height: 60)
        func icon() throws -> WireframeNode? {
            let snapshot = try #require(WireframeCapture.capture(windows: [window], safeLabels: [], timestampMs: 1))
            return flattenNodes(snapshot.roots).first { $0.role == .icon }
        }
        #expect(try icon() == nil)
        list.contentOffset.y = -60
        control.frame = CGRect(x: 0, y: -60, width: 390, height: 60)
        let pulled = try #require(try icon())
        #expect(pulled.icon == "progress-ring" && pulled.children.isEmpty)
        #expect(abs(pulled.rect.left - 181) < 1 && abs(pulled.rect.width - 28) < 0.1)
        control.beginRefreshing()
        list.contentOffset.y = -60
        control.frame = CGRect(x: 0, y: -60, width: 390, height: 60)
        #expect(try icon()?.icon == "spinner")
    }

    @MainActor
    @Test func indeterminateProgressElementIsASpinnerButDeterminateIsNot() {
        let context = WireframeCapture.CaptureContext(safeLabels: [], blockedIdentifiers: [])
        func candidate(traits: UIAccessibilityTraits, value: String?) -> WireframeCapture.AccessibilityCandidate {
            let element = UIAccessibilityElement(accessibilityContainer: UIView())
            element.accessibilityTraits = traits
            element.accessibilityLabel = "In progress"
            element.accessibilityValue = value
            element.accessibilityFrame = CGRect(x: 0, y: 0, width: 24, height: 24)
            return WireframeCapture.accessibilityCandidate(for: element, cgRect: element.accessibilityFrame, context: context)
        }
        let spinning = candidate(traits: [.updatesFrequently], value: nil)
        #expect(spinning.role == .icon && spinning.inferredIcon == "spinner" && !spinning.blocked)
        var entries: [WireframeNode] = []
        var z = 0, id = 1
        WireframeCapture.appendNode(for: spinning, into: &entries, nextZIndex: &z, nextID: &id)
        #expect(entries.first?.role == .icon && entries.first?.icon == "spinner")

        let determinate = candidate(traits: [.updatesFrequently], value: "50%")
        #expect(determinate.role != .icon && determinate.inferredIcon == nil)
        let clock = candidate(traits: [.updatesFrequently, .staticText], value: nil)
        #expect(clock.role == .text && clock.inferredIcon == nil)
    }

    @MainActor
    @Test func markedCheckboxAndRadioRowsKeepRoleAndDeclaredState() {
        let rect = WireframeRect(left: 0, top: 100, width: 350, height: 44)
        func buttonNode(selected: Bool) -> WireframeNode {
            WireframeNode(id: 1, role: .button, rect: rect, zIndex: 1, state: selected ? [.selected] : [])
        }
        func merged(_ role: WireframeRole, checked: Bool?, selected: Bool = false) -> WireframeNode {
            var id = 10
            let marker = ReplayMarkerEntry(markerID: 1, role: role, rect: rect, identifier: nil, blocked: false, zIndex: 5, checked: checked)
            return ReplayMarkerTree.merge(uiKitChildren: [buttonNode(selected: selected)], markers: [marker], nextID: &id)[0]
        }
        let on = merged(.checkbox, checked: true)
        #expect(on.role == .checkbox && on.state.contains(.checked) && on.state.contains(.selected))
        let off = merged(.checkbox, checked: false)
        #expect(off.role == .checkbox && !off.state.contains(.checked) && !off.state.contains(.selected))
        let radioOn = merged(.radio, checked: true)
        #expect(radioOn.role == .radio && radioOn.state.contains(.checked))
        let radioOff = merged(.radio, checked: false)
        #expect(radioOff.role == .radio && radioOff.state.isEmpty)
        // nil keeps what accessibility reported
        let undeclared = merged(.checkbox, checked: nil, selected: true)
        #expect(undeclared.role == .checkbox && undeclared.state == [.selected])
        // a marker on a role that is not a checkbox or radio ignores `checked`
        #expect(merged(.button, checked: true).state.isEmpty)

        // no node at that rect: the marker becomes the node
        var id = 10
        let alone = ReplayMarkerEntry(markerID: 2, role: .radio, rect: rect, identifier: nil, blocked: false, zIndex: 5, checked: true)
        let built = ReplayMarkerTree.merge(uiKitChildren: [], markers: [alone], nextID: &id)
        #expect(built.first?.role == .radio && built.first?.state == [.checked, .selected])
    }

    // MARK: - unmaskedIdentifiers

    @MainActor
    @Test func unmaskedIdentifierUnmasksUIKitTextAndDescendantsButNotOthers() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let row = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 44))
        row.accessibilityIdentifier = "language-de"
        let own = UILabel(frame: CGRect(x: 8, y: 8, width: 200, height: 24))
        own.text = "Deutsch"
        row.addSubview(own)
        let other = UILabel(frame: CGRect(x: 0, y: 200, width: 200, height: 24))
        other.text = "Jane Doe"
        let otherRow = UIView(frame: CGRect(x: 0, y: 300, width: 390, height: 44))
        otherRow.accessibilityIdentifier = "profile-name"
        let otherLabel = UILabel(frame: CGRect(x: 8, y: 8, width: 200, height: 24))
        otherLabel.text = "Maria"
        otherRow.addSubview(otherLabel)
        [row, other, otherRow].forEach(window.addSubview)

        let policy = ElementIds.allowList(literals: [], templates: ["language-*"])
        let snapshot = try #require(WireframeCapture.capture(windows: [window], unmaskedIdentifiers: policy, timestampMs: 1))
        let nodes = flattenNodes(snapshot.roots)
        let deutsch = try #require(nodes.first { $0.role == .text && $0.label == "Deutsch" })
        #expect(deutsch.textUnmasked && deutsch.maskedTextLength == 0)
        let jane = try #require(nodes.first { $0.role == .text && $0.rect.top == 200 })
        #expect(jane.label == nil && !jane.textUnmasked)
        let maria = try #require(nodes.first { $0.role == .text && $0.rect.top == 308 })
        #expect(maria.label == nil && !maria.textUnmasked)

        // without the option the same view stays masked
        let plain = try #require(WireframeCapture.capture(windows: [window], timestampMs: 2))
        #expect(flattenNodes(plain.roots).first { $0.rect.top == 108 }?.label == nil)
    }

    @MainActor
    @Test func blockedAlwaysWinsAndTextInputIsNeverUnmasked() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let blockedRow = UIView(frame: CGRect(x: 0, y: 100, width: 390, height: 44))
        blockedRow.accessibilityIdentifier = "language-secret"
        let blockedLabel = UILabel(frame: CGRect(x: 8, y: 8, width: 200, height: 24))
        blockedLabel.text = "Geheim"
        blockedRow.addSubview(blockedLabel)
        let field = UITextField(frame: CGRect(x: 0, y: 200, width: 300, height: 40))
        field.accessibilityIdentifier = "language-field"
        field.text = "typed secret"
        let secure = UITextField(frame: CGRect(x: 0, y: 260, width: 300, height: 40))
        secure.accessibilityIdentifier = "language-secure"
        secure.isSecureTextEntry = true
        secure.text = "hunter2"
        let textView = UITextView(frame: CGRect(x: 0, y: 320, width: 300, height: 60))
        textView.accessibilityIdentifier = "language-notes"
        textView.text = "private notes"
        [blockedRow, field, secure, textView].forEach(window.addSubview)

        let snapshot = try #require(WireframeCapture.capture(
            windows: [window], blockedIdentifiers: ["language-secret"],
            unmaskedIdentifiers: .allowList(literals: [], templates: ["language-*"]), timestampMs: 1))
        let nodes = flattenNodes(snapshot.roots)
        let blocked = try #require(nodes.first { $0.identifier == "language-secret" })
        #expect(blocked.blocked && blocked.children.isEmpty && blocked.label == nil && !blocked.textUnmasked)
        #expect(!nodes.contains { $0.label == "Geheim" })
        let inputs = nodes.filter { $0.role == .input }
        #expect(inputs.count == 3)
        #expect(inputs.allSatisfy { $0.label == nil && !$0.textUnmasked && $0.children.isEmpty })

        // the encoder keeps a blocked node and an input masked even when the node claims its text is unmasked
        let encoder = RrwebEncoder(blockedIdentifiers: ["language-secret"], ids: .automatic,
                                   unmaskedIdentifiers: .allowList(literals: [], templates: ["language-*"]))
        let json = String(decoding: try RrwebEncoder.serialize([encoder.encodeFullSnapshot(snapshot).event]), as: UTF8.self)
        #expect(!json.contains("typed secret") && !json.contains("hunter2") && !json.contains("private notes") && !json.contains("Geheim"))
    }

    /// SwiftUI rows reach capture as accessibility elements (the Simulator exposes none without an accessibility client, so the
    /// merge step is driven with elements here) and as `telemetryReplay` markers, whose frames arrive as `unmaskRects`.
    @MainActor
    @Test func accessibilityElementsAndMarkerFramesUnmaskTheirText() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        func element(_ label: String, id: String?, y: CGFloat, traits: UIAccessibilityTraits = .staticText) -> UIAccessibilityElement {
            let item = UIAccessibilityElement(accessibilityContainer: window)
            item.isAccessibilityElement = true
            item.accessibilityLabel = label
            item.accessibilityIdentifier = id
            item.accessibilityTraits = traits
            item.accessibilityFrame = CGRect(x: 16, y: y, width: 200, height: 30)
            return item
        }
        let elements = [
            element("Deutsch", id: "language-de", y: 100),
            element("Jane Doe", id: "account-name", y: 200),
            element("Geheim", id: "language-secret", y: 300),
            element("typed secret", id: "language-field", y: 400, traits: .searchField),
            element("Marker text", id: nil, y: 500),
            element("Outside marker", id: nil, y: 600),
        ]
        var context = WireframeCapture.CaptureContext(safeLabels: [], blockedIdentifiers: ["language-secret"],
                                                      unmaskedIdentifiers: .allowList(literals: [], templates: ["language-*"]))
        context.unmaskRects = [CGRect(x: 0, y: 490, width: 390, height: 50)] // a matched `telemetryReplay(id: "language-fr")` row
        var entries: [WireframeNode] = []
        var z = 0, nextID = 1
        WireframeCapture.mergeAccessibilityElements(elements, in: window, clipRect: window.bounds, context: context,
                                                    into: &entries, nextZIndex: &z, nextID: &nextID)
        func node(_ top: Double) throws -> WireframeNode { try #require(entries.first { $0.rect.top == top }) }
        let deutsch = try node(100)
        #expect(deutsch.label == "Deutsch" && deutsch.textUnmasked && deutsch.maskedTextLength == 0)
        let jane = try node(200)
        #expect(jane.label == nil && !jane.textUnmasked && jane.maskedTextLength > 0)
        let blocked = try node(300)
        #expect(blocked.blocked && blocked.label == nil && !blocked.textUnmasked)
        let search = try node(400)
        #expect(search.label == nil && !search.textUnmasked)
        let marker = try node(500)
        #expect(marker.label == "Marker text" && marker.textUnmasked)
        let outside = try node(600)
        #expect(outside.label == nil && !outside.textUnmasked)
    }

    #if canImport(SwiftUI)
    @MainActor
    @Test func hostedMarkersWithUnmaskedIdsCaptureWithoutUnmaskingBlockedOnes() throws {
        struct Rows: View {
            var body: some View {
                VStack(spacing: 12) {
                    HStack { Text("Français") }.frame(maxWidth: .infinity, minHeight: 44)
                        .telemetryReplay(.radio, id: "language-fr", checked: false)
                    HStack { Text("Geheim") }.frame(maxWidth: .infinity, minHeight: 44)
                        .telemetryReplay(.radio, id: "language-blocked", blocked: true)
                }
                .frame(width: 300)
            }
        }
        let host = UIHostingController(rootView: Rows())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        let snapshot = try #require(WireframeCapture.capture(
            windows: [window], unmaskedIdentifiers: .allowList(literals: [], templates: ["language-*"]), timestampMs: 1))
        let nodes = flattenNodes(snapshot.roots)
        #expect(nodes.contains { $0.identifier == "language-fr" && $0.role == .radio && !$0.blocked })
        #expect(nodes.contains { $0.identifier == "language-blocked" && $0.blocked && $0.label == nil && !$0.textUnmasked })
        #expect(!nodes.contains { $0.label == "Geheim" })
    }
    #endif

    @MainActor
    @Test func swiftUIMarkerCheckedReachesTheCapturedRow() throws {
        #if canImport(SwiftUI)
        struct Rows: View {
            var body: some View {
                VStack(spacing: 8) {
                    Button {} label: { Text("A").frame(maxWidth: .infinity, minHeight: 44) }
                        .telemetryReplay(.checkbox, checked: true)
                    Button {} label: { Text("B").frame(maxWidth: .infinity, minHeight: 44) }
                        .telemetryReplay(.radio, checked: false)
                    Button {} label: { Text("C").frame(maxWidth: .infinity, minHeight: 44) }
                        .telemetryReplay(.checkbox)
                }
                .frame(width: 300)
            }
        }
        let host = UIHostingController(rootView: Rows())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 600))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        let snapshot = try #require(WireframeCapture.capture(windows: [window], timestampMs: 1))
        let nodes = flattenNodes(snapshot.roots)
        let checkboxes = nodes.filter { $0.role == .checkbox }
        let radios = nodes.filter { $0.role == .radio }
        #expect(checkboxes.count == 2 && radios.count == 1)
        #expect(checkboxes.contains { $0.state.contains(.checked) && $0.state.contains(.selected) })
        #expect(checkboxes.contains { $0.state.isEmpty })
        #expect(radios.first?.state.isEmpty == true)
        #endif
    }

    @MainActor
    @Test func toggleButtonWithoutAMarkerStaysASwitch() {
        let context = WireframeCapture.CaptureContext(safeLabels: [], blockedIdentifiers: [])
        let element = UIAccessibilityElement(accessibilityContainer: UIView())
        element.accessibilityTraits = [.toggleButton, .selected]
        element.accessibilityLabel = "square, Camera A"
        element.accessibilityFrame = CGRect(x: 0, y: 100, width: 350, height: 44)
        let candidate = WireframeCapture.accessibilityCandidate(for: element, cgRect: element.accessibilityFrame, context: context)
        #expect(candidate.role == .switch)
    }

    @MainActor
    @Test func toggleTraitAndValueGiveCheckedState() {
        #expect(WireframeCapture.isOnValue("1"))
        let element = UIAccessibilityElement(accessibilityContainer: UIView())
        element.accessibilityTraits = [.toggleButton]
        element.accessibilityValue = "1"
        element.accessibilityFrame = CGRect(x: 0, y: 0, width: 51, height: 31)
        let candidate = WireframeCapture.accessibilityCandidate(for: element, cgRect: element.accessibilityFrame,
                                                                context: WireframeCapture.CaptureContext(safeLabels: [], blockedIdentifiers: []))
        #expect(candidate.role == .switch)
        #expect(candidate.state.contains(.checked))
    }

    @MainActor
    @Test func iconKeyInferrerCoversAllowlistAndMarkersWithoutLeakingRawLabels() throws {
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Back") == "back")
        #expect(WireframeCapture.inferIconKey(identifier: "how-it-works-close-button", label: nil) == "close")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Add") == "add")
        #expect(WireframeCapture.inferIconKey(identifier: "profile-button", label: nil) == "profile")
        #expect(WireframeCapture.inferIconKey(identifier: "panel-settings", label: nil) == "settings")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Cameras") == "camera")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Monitor") == "monitor")
        #expect(WireframeCapture.inferIconKey(identifier: "delete-account-button", label: nil) == "delete")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Family members") == "people")
        #expect(WireframeCapture.inferIconKey(identifier: "panel-how-it-works", label: nil) == "info")
        #expect(WireframeCapture.inferIconKey(identifier: "settings-privacy-security", label: nil) == "lock")
        #expect(WireframeCapture.inferIconKey(identifier: "settings-monitor-alerting", label: nil) == "bell")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "checkmark") == "check")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "chevron-right") == "chevron-right")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Menu") == "menu")
        #expect(WireframeCapture.inferIconKey(identifier: "add-wifi-button", label: nil) == "wifi")
        #expect(WireframeCapture.inferIconKey(identifier: "upgrade-button", label: nil) == "sparkles")

        // Fails closed for private emails, URLs, long text, or unknown strings
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "Add camera") == "add")
        #expect(WireframeCapture.inferIconKey(identifier: "plus.circle", label: nil) == "add")
        #expect(WireframeCapture.inferIconKey(identifier: "play.circle", label: nil) == nil)
        #expect(WireframeCapture.isOnValue("1") && WireframeCapture.isOnValue("On") && !WireframeCapture.isOnValue("0") && !WireframeCapture.isOnValue(nil))
        #expect(WireframeCapture.isValidIconKey("my-icon_2") && !WireframeCapture.isValidIconKey("Soak camera") && !WireframeCapture.isValidIconKey(""))
        #expect(WireframeCapture.inferIconKey(identifier: "jane@example.com", label: "back") == "back")
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "jane@example.com") == nil)
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "https://example.com/profile") == nil)
        #expect(WireframeCapture.inferIconKey(identifier: nil, label: "My personal nursery room name monitor") == nil)
        #expect(WireframeCapture.inferIconKey(identifier: "custom-secret-id", label: "Jane's Nursery") == nil)

        #if canImport(SwiftUI)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        window.isHidden = false
        let validMarker = ReplayMarkerView(frame: CGRect(x: 20, y: 20, width: 24, height: 24))
        validMarker.role = .icon
        validMarker.identifier = "wifi-marker"
        validMarker.icon = "wifi"
        let invalidMarker = ReplayMarkerView(frame: CGRect(x: 60, y: 20, width: 24, height: 24))
        invalidMarker.role = .icon
        invalidMarker.identifier = "bad-marker"
        invalidMarker.icon = "Bad Icon!"
        window.addSubview(validMarker)
        window.addSubview(invalidMarker)
        defer {
            validMarker.removeFromSuperview()
            invalidMarker.removeFromSuperview()
        }

        let snapshot = try #require(WireframeCapture.capture(windows: [window], timestampMs: 1200))
        let nodes = flattenNodes(snapshot.roots)
        #expect(nodes.first { $0.identifier == "wifi-marker" }?.icon == "wifi")
        #expect(nodes.first { $0.identifier == "bad-marker" }?.icon == nil)

        struct IconMarkerHostView: View {
            var body: some View {
                Text("Wifi").frame(width: 24, height: 24).telemetryReplay(.icon, id: "swiftui-wifi-icon", icon: "wifi")
            }
        }
        let host = UIHostingController(rootView: IconMarkerHostView())
        let hostWindow = UIWindow(frame: CGRect(x: 0, y: 0, width: 200, height: 200))
        hostWindow.rootViewController = host
        hostWindow.makeKeyAndVisible()
        host.view.frame = hostWindow.bounds
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        let hostedSnapshot = try #require(WireframeCapture.capture(windows: [hostWindow], timestampMs: 1250))
        let hostedNodes = flattenNodes(hostedSnapshot.roots)
        #expect(hostedNodes.first { $0.identifier == "swiftui-wifi-icon" }?.icon == "wifi")
        #endif
    }

    @MainActor
    @Test func hostingViewExtractsAccessibilityElementsLayersAndZOrderedBrandLogo() throws {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.isHidden = false
        let hosting = MockHostingView(frame: window.bounds)
        hosting.backgroundColor = .white

        let bgLayer = CALayer()
        bgLayer.frame = window.bounds
        bgLayer.backgroundColor = UIColor(red: 46.0 / 255.0, green: 6.0 / 255.0, blue: 61.0 / 255.0, alpha: 1.0).cgColor
        hosting.layer.addSublayer(bgLayer)

        #if canImport(SwiftUI)
        let logoMarker = ReplayMarkerView(frame: CGRect(x: 115, y: 278, width: 160, height: 160))
        logoMarker.role = .image
        logoMarker.identifier = "brand-logo"
        logoMarker.blocked = true
        hosting.addSubview(logoMarker)
        defer { logoMarker.removeFromSuperview() }
        #endif

        let toggle = UISwitch(frame: CGRect(x: 293, y: 360, width: 63, height: 28))
        toggle.isOn = true
        hosting.addSubview(toggle)

        let headerEl = UIAccessibilityElement(accessibilityContainer: hosting)
        headerEl.accessibilityFrame = CGRect(x: 20, y: 120, width: 200, height: 24)
        headerEl.accessibilityLabel = "Settings"
        headerEl.accessibilityTraits = [.header, .staticText]

        let secretEl = UIAccessibilityElement(accessibilityContainer: hosting)
        secretEl.accessibilityFrame = CGRect(x: 20, y: 160, width: 240, height: 20)
        secretEl.accessibilityLabel = "Secret Nursery Name"
        secretEl.accessibilityTraits = [.staticText]

        let buttonEl = UIAccessibilityElement(accessibilityContainer: hosting)
        buttonEl.accessibilityFrame = CGRect(x: 20, y: 210, width: 160, height: 44)
        buttonEl.accessibilityLabel = "Save"
        buttonEl.accessibilityIdentifier = "save-jane@example.com"
        buttonEl.accessibilityTraits = [.button, .selected]

        let duplicateSwitchEl = UIAccessibilityElement(accessibilityContainer: hosting)
        duplicateSwitchEl.accessibilityFrame = CGRect(x: 293, y: 360, width: 63, height: 28)
        duplicateSwitchEl.accessibilityTraits = [.button]

        let groupContainer = UIAccessibilityElement(accessibilityContainer: hosting)
        groupContainer.isAccessibilityElement = false
        let disabledEl = UIAccessibilityElement(accessibilityContainer: groupContainer)
        disabledEl.accessibilityFrame = CGRect(x: 20, y: 420, width: 140, height: 40)
        disabledEl.accessibilityLabel = "Disabled"
        disabledEl.accessibilityTraits = [.button, .notEnabled]
        groupContainer.accessibilityElements = [disabledEl]

        hosting.mockElements = [headerEl, secretEl, buttonEl, duplicateSwitchEl, groupContainer]
        window.addSubview(hosting)

        let snapshot = try #require(WireframeCapture.capture(
            windows: [window],
            safeLabels: ["Settings", "Save", "Disabled"],
            timestampMs: 3000
        ))
        let nodes = flattenNodes(snapshot.roots)

        let bgNode = try #require(nodes.first { $0.style?.backgroundColor == "#2e063d" && $0.rect.width == 390 })
        #if canImport(SwiftUI)
        let logoNode = try #require(nodes.first { $0.identifier == "brand-logo" })
        #expect(logoNode.zIndex > bgNode.zIndex)
        #expect(logoNode.blocked && logoNode.role == .image)
        #endif

        let headerNode = try #require(nodes.first { $0.label == "Settings" })
        #expect(headerNode.role == .text && headerNode.style?.isHeading == true)

        let secretNode = try #require(nodes.first { $0.rect.approximatelyEquals(WireframeRect(left: 20, top: 160, width: 240, height: 20)) })
        #expect(secretNode.label == nil && secretNode.maskedTextLength == 16)

        let btnNode = try #require(nodes.first { $0.identifier == TelemetryScrub.emailRedacted })
        #expect(btnNode.role == .button && btnNode.label == "Save" && btnNode.state.contains(.selected))

        let disabledNode = try #require(nodes.first { $0.label == "Disabled" })
        #expect(disabledNode.role == .button && disabledNode.state.contains(.disabled))

        // UISwitch is preserved once without duplicating its overlapping accessibility element
        let switchNodes = nodes.filter { $0.rect.approximatelyEquals(WireframeRect(left: 293, top: 360, width: 63, height: 28), tolerance: 4) }
        #expect(switchNodes.count == 1 && switchNodes[0].role == .switch)
    }

    @MainActor
    @Test func coordinatorRecordsTouchesAndRespectsOptOut() async throws {
        let defaults = try #require(UserDefaults(suiteName: "tk-replay-coord-\(UUID().uuidString)"))
        let transport = NullReplayTransport()
        let config = ReplayConfiguration(
            ingestURL: URL(string: "https://monitoring.test/replay/ingest")!,
            accessTokenProvider: { "token" },
            safeLabels: ["Go"],
            captureInterval: 0.5,
            flushDelay: 3600
        )
        let client = ReplayClient(
            configuration: config,
            transport: transport,
            defaults: defaults,
            sessionIDProvider: { "sess-coord-1" },
            metadataProvider: { ReplayMetadata(app: "test", version: "1", platform: "ios", environment: "test") }
        )
        TelemetryReplay.install(client)
        ReplayCaptureCoordinator.install()
        defer {
            ReplayCaptureCoordinator.reset()
            TelemetryReplay.install(nil)
        }

        // Opted out: touch does not record anything
        ReplayCaptureCoordinator.handleTouchEnded(at: CGPoint(x: 40, y: 60))
        #expect(client.bufferedEventCount == 0)

        // Opted in + initial snapshot -> touch produces MouseInteraction events
        client.setOptIn(true)
        client.recordSnapshot(WireframeSnapshot(
            timestampMs: 1000,
            viewportWidth: 390,
            viewportHeight: 844,
            roots: [
                WireframeNode(id: 1, role: .button, rect: WireframeRect(left: 20, top: 40, width: 100, height: 40), label: "Go"),
            ]
        ))
        #expect(client.bufferedEventCount == 2)
        ReplayCaptureCoordinator.handleTouchEnded(at: CGPoint(x: 40, y: 60))
        #expect(client.bufferedEventCount == 5)
        // The touch is recorded at once, its snapshot waits for the UI to settle; leaving for the background does not wait
        ReplayCaptureCoordinator.capturePendingNow()
    }

    @MainActor
    @Test func coordinatorCapturesOnceAfterSettlingAndAtTheCapWhileChangesContinue() async throws {
        let defaults = try #require(UserDefaults(suiteName: "tk-replay-settle-\(UUID().uuidString)"))
        let config = ReplayConfiguration(
            ingestURL: URL(string: "https://monitoring.test/replay/ingest")!,
            optInDefault: true,
            accessTokenProvider: { "token" },
            captureInterval: 0,
            flushDelay: 3600,
            settleDelay: 0.1,
            maxSettleWait: 0.4
        )
        let client = ReplayClient(
            configuration: config,
            transport: NullReplayTransport(),
            defaults: defaults,
            sessionIDProvider: { "sess-settle-1" },
            metadataProvider: { ReplayMetadata(app: "test", version: "1", platform: "ios", environment: "test") }
        )
        client.setOptIn(true)
        TelemetryReplay.install(client)
        ReplayCaptureCoordinator.install()
        defer {
            ReplayCaptureCoordinator.reset()
            TelemetryReplay.install(nil)
        }
        try await Task.sleep(for: .milliseconds(150))
        let installCapture = ReplayCaptureCoordinator.lastCaptureTime

        // A burst of changes: nothing is captured while it lasts, one capture follows once it settles
        for _ in 0..<4 {
            ReplayCaptureCoordinator.scheduleCapture()
            try await Task.sleep(for: .milliseconds(40))
        }
        #expect(ReplayCaptureCoordinator.capturePending)
        #expect(ReplayCaptureCoordinator.lastCaptureTime == installCapture)
        try await Task.sleep(for: .milliseconds(250))
        #expect(!ReplayCaptureCoordinator.capturePending)
        let settled = try #require(ReplayCaptureCoordinator.lastCaptureTime)

        // Changes that never settle: a capture still happens by the cap (0.4 s) although each change comes 40 ms after the last
        for _ in 0..<14 {
            ReplayCaptureCoordinator.scheduleCapture()
            try await Task.sleep(for: .milliseconds(40))
        }
        let capped = try #require(ReplayCaptureCoordinator.lastCaptureTime)
        #expect(capped > settled)
    }

    private func flattenNodes(_ roots: [WireframeNode]) -> [WireframeNode] {
        var out: [WireframeNode] = []
        func walk(_ node: WireframeNode) {
            out.append(node)
            for child in node.children { walk(child) }
        }
        for root in roots { walk(root) }
        return out
    }
    #endif
}

#if canImport(UIKit)
private final class _UIBarBackground: UIView {}
private final class _UINavigationBarTitleControl: UIControl {}
private final class _UITabButton: UIControl {}
private final class _UILiquidLensView: UIView {}
private final class DestOutView: UIView {}
private final class SelectedContentView: UIView {}
private final class ContentView: UIView {}

private final class MockHostingView: UIView {
    var mockElements: [Any] = []
    override var accessibilityElements: [Any]? {
        get { mockElements }
        set { mockElements = newValue ?? [] }
    }
}
#endif

private struct NullReplayTransport: ReplayTransport {
    func post(_ body: Data, to url: URL, headers: [String: String]) async throws -> ReplayHTTPResponse {
        ReplayHTTPResponse(status: 204)
    }
}
