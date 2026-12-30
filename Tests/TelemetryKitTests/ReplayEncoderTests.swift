import Foundation
import Testing
@testable import TelemetryKit

struct ReplayEncoderTests {
    // MARK: - Gzip (RFC 1952)

    @Test func gzipRoundTripsEmptyShortLargeAndBinaryPayloads() throws {
        let samples = [
            Data(),
            Data("hello world".utf8),
            Data(String(repeating: "{\"type\":2,\"timestamp\":1765570000000},", count: 4000).utf8),
            Data((0..<4096).map { UInt8(($0 * 73 + 19) & 0xff) }),
        ]

        for original in samples {
            let compressed = try ReplayGzip.compress(original)
            #expect(compressed.count >= 18)
            #expect(compressed[0] == 0x1f)
            #expect(compressed[1] == 0x8b)
            #expect(compressed[2] == 0x08)

            let expectedCRC = ReplayGzip.crc32(original)
            let trailer = Array(compressed.suffix(8))
            let actualCRC = UInt32(trailer[0]) | (UInt32(trailer[1]) << 8) | (UInt32(trailer[2]) << 16) | (UInt32(trailer[3]) << 24)
            let actualSize = UInt32(trailer[4]) | (UInt32(trailer[5]) << 8) | (UInt32(trailer[6]) << 16) | (UInt32(trailer[7]) << 24)
            #expect(actualCRC == expectedCRC)
            #expect(actualSize == UInt32(truncatingIfNeeded: original.count))

            let inflated = try ReplayGzip.decompress(compressed)
            #expect(inflated == original)
        }
    }

    @Test func gzipDecompressRejectsInvalidHeadersAndCorruptTrailers() throws {
        let valid = try ReplayGzip.compress(Data("test payload".utf8))
        #expect(throws: ReplayGzip.Error.invalidHeader) {
            try ReplayGzip.decompress(Data("not gzip at all!!".utf8))
        }
        var badCRC = valid
        badCRC[badCRC.count - 8] ^= 0xff
        #expect(throws: ReplayGzip.Error.checksumMismatch) {
            try ReplayGzip.decompress(badCRC)
        }
        var badSize = valid
        badSize[badSize.count - 1] ^= 0x01
        // Corrupting ISIZE or CRC: CRC is checked first, so ensure CRC still matches to test size mismatch if needed;
        // corrupting the size byte triggers checksum or size mismatch.
        #expect(throws: (any Error).self) {
            try ReplayGzip.decompress(badSize)
        }
    }

    // MARK: - Privacy masking and rrweb v2 structure

    @Test func encodesValidRrwebV2MetaFullSnapshotAndPrivacyRules() throws {
        let encoder = RrwebEncoder(safeLabels: ["Save", "Settings"], blockedIdentifiers: ["secret-panel"], ids: .automatic)
        let snapshot = WireframeSnapshot(
            timestampMs: 1_765_570_000_000,
            viewportWidth: 390,
            viewportHeight: 844,
            screenName: "settings?token=abc",
            roots: [
                WireframeNode(
                    id: 1,
                    role: .container,
                    rect: WireframeRect(left: 0, top: 0, width: 390, height: 844),
                    zIndex: 0,
                    children: [
                        WireframeNode(
                            id: 2,
                            role: .text,
                            rect: WireframeRect(left: 16, top: 60, width: 200, height: 24),
                            zIndex: 1,
                            label: "Jane Doe", // NOT in safeLabels: must fail closed and mask!
                            maskedTextLength: 8
                        ),
                        WireframeNode(
                            id: 3,
                            role: .button,
                            rect: WireframeRect(left: 16, top: 100, width: 120, height: 44),
                            zIndex: 2,
                            identifier: "save-btn-jane@example.com",
                            label: "Save",
                            state: [.selected]
                        ),
                        WireframeNode(
                            id: 4,
                            role: .input,
                            rect: WireframeRect(left: 16, top: 160, width: 300, height: 44),
                            zIndex: 3,
                            identifier: "email-field",
                            label: "user-secret-input-value",
                            maskedTextLength: 16,
                            state: [.focused]
                        ),
                        WireframeNode(
                            id: 5,
                            role: .video,
                            rect: WireframeRect(left: 16, top: 220, width: 358, height: 200),
                            zIndex: 4,
                            identifier: "camera-stream",
                            label: "Nursery Camera",
                            maskedTextLength: 16,
                            blocked: true,
                            children: [
                                WireframeNode(id: 6, role: .text, rect: WireframeRect(left: 20, top: 230, width: 80, height: 20), label: "Secret Child")
                            ]
                        ),
                        WireframeNode(
                            id: 7,
                            role: .container,
                            rect: WireframeRect(left: 16, top: 440, width: 200, height: 40),
                            zIndex: 5,
                            identifier: "secret-panel",
                            label: "Save",
                            children: [
                                WireframeNode(id: 8, role: .text, rect: WireframeRect(left: 20, top: 445, width: 80, height: 20), label: "Settings")
                            ]
                        ),
                    ]
                )
            ]
        )

        let meta = encoder.encodeMeta(timestampMs: snapshot.timestampMs, width: snapshot.viewportWidth,
                                      height: snapshot.viewportHeight, screenName: snapshot.screenName)
        let full = encoder.encodeFullSnapshot(snapshot)
        let data = try RrwebEncoder.serialize([meta, full.event])
        let jsonString = try #require(String(data: data, encoding: .utf8))

        #expect(ReplayTripwire.isValidChunkJSON(jsonString))
        #expect(!jsonString.contains("Jane Doe"))
        #expect(!jsonString.contains("jane@example.com"))
        #expect(!jsonString.contains("user-secret-input-value"))
        #expect(!jsonString.contains("Nursery Camera"))
        #expect(!jsonString.contains("Secret Child"))
        #expect(!jsonString.contains("token=abc"))

        let decoded = try #require(try JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        #expect(decoded.count == 2)
        #expect(decoded[0]["type"] as? Int == 4)
        let metaData = try #require(decoded[0]["data"] as? [String: Any])
        #expect(metaData["width"] as? Int == 390)
        #expect(metaData["height"] as? Int == 844)
        #expect(metaData["href"] as? String == "app://main")  // a screen name that is not a constant is dropped

        #expect(decoded[1]["type"] as? Int == 2)
        let fullData = try #require(decoded[1]["data"] as? [String: Any])
        #expect((fullData["initialOffset"] as? [String: Int]) == ["top": 0, "left": 0])

        let flatNodes = flattenElements(full.event)
        // Non-safe label masked to bucketed 8 asterisks
        #expect(jsonString.contains("\"textContent\":\"********\""))
        // Safe label preserved
        #expect(jsonString.contains("\"textContent\":\"Save\""))
        // Input always emits fixed 6 asterisks
        #expect(jsonString.contains("\"textContent\":\"******\""))
        // Identifier scrubbed and exposed on both data-tk-id and title (without always-on ::after badge overlays)
        #expect(!RrwebEncoder.stylesheet.contains("data-tk-id]::after"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-icon"))
        // An identifier with an email in it is not written at all
        #expect(!jsonString.contains(TelemetryScrub.emailRedacted))
        #expect(!jsonString.contains("example.com"))
        // Blocked media node has rr_width / rr_height and zero children
        let cameraNode = try #require(flatNodes.first { $0.attributes?["data-tk-id"] == "camera-stream" })
        #expect(cameraNode.attributes?["rr_width"] == "358px")
        #expect(cameraNode.attributes?["rr_height"] == "200px")
        #expect(cameraNode.childNodes?.isEmpty == true)
        // blockedIdentifiers blocks node & drops children
        let secretPanel = try #require(flatNodes.first { $0.attributes?["data-tk-id"] == "secret-panel" })
        #expect(secretPanel.attributes?["rr_width"] == "200px")
        #expect(secretPanel.childNodes?.isEmpty == true)
    }

    @Test func unmaskedNodeTextIsRecordedOnlyWhenTheConfigurationListsIdentifiers() throws {
        let nodes = [
            WireframeNode(id: 2, role: .text, rect: WireframeRect(left: 0, top: 0, width: 100, height: 20), identifier: "language-de",
                          label: "Deutsch", maskedTextLength: 8, textUnmasked: true),
            WireframeNode(id: 3, role: .text, rect: WireframeRect(left: 0, top: 30, width: 100, height: 20),
                          label: "Jane Doe", maskedTextLength: 8),
            WireframeNode(id: 4, role: .text, rect: WireframeRect(left: 0, top: 60, width: 100, height: 20), identifier: "language-x",
                          label: "Geheim", maskedTextLength: 8, textUnmasked: true, blocked: true),
        ]
        let snapshot = WireframeSnapshot(timestampMs: 1, viewportWidth: 390, viewportHeight: 844, roots: nodes)
        let listed = RrwebEncoder(ids: .automatic, unmaskedIdentifiers: .allowList(literals: [], templates: ["language-*"]))
        let json = String(decoding: try RrwebEncoder.serialize([listed.encodeFullSnapshot(snapshot).event]), as: UTF8.self)
        #expect(json.contains("\"textContent\":\"Deutsch\""))
        #expect(!json.contains("Jane Doe") && !json.contains("Geheim"))
        // no allow-list configured: the flag alone unmasks nothing
        let plain = RrwebEncoder(ids: .automatic)
        let plainJSON = String(decoding: try RrwebEncoder.serialize([plain.encodeFullSnapshot(snapshot).event]), as: UTF8.self)
        #expect(!plainJSON.contains("Deutsch"))
    }

    @Test func elementIdsMatchesOnlyAllowListEntries() {
        let policy = ElementIds.allowList(literals: ["a-b"], templates: ["language-*"])
        #expect(policy.matches("a-b") && policy.matches("language-de") && policy.matches("language-"))
        #expect(!policy.matches("a-c") && !policy.matches(nil) && !policy.matches(""))
        #expect(!ElementIds.automatic.matches("a-b") && !ElementIds.none.matches("a-b"))
    }

    @Test func encodesNonBlockedIconsAndMatchesWhitespaceNormalizedSafeLabels() throws {
        let encoder = RrwebEncoder(safeLabels: ["Privacy & Security"], ids: .automatic)
        let snapshot = WireframeSnapshot(
            timestampMs: 1_500,
            viewportWidth: 390,
            viewportHeight: 844,
            roots: [
                WireframeNode(
                    id: 1,
                    role: .icon,
                    rect: WireframeRect(left: 16, top: 64, width: 24, height: 24),
                    zIndex: 1,
                    identifier: "nav-icon",
                    icon: "wifi"
                ),
                WireframeNode(
                    id: 2,
                    role: .text,
                    rect: WireframeRect(left: 60, top: 64, width: 200, height: 24),
                    zIndex: 2,
                    label: "Privacy  &\n  Security"
                ),
                WireframeNode(
                    id: 3,
                    role: .icon,
                    rect: WireframeRect(left: 48, top: 64, width: 24, height: 24),
                    zIndex: 3,
                    identifier: "bad-icon-val",
                    icon: "Secret@Email.com"
                ),
                WireframeNode(
                    id: 4,
                    role: .icon,
                    rect: WireframeRect(left: 80, top: 64, width: 24, height: 24),
                    zIndex: 4,
                    identifier: "blocked-icon",
                    blocked: true,
                    icon: "camera"
                ),
            ]
        )

        #expect(RrwebEncoder.stylesheet.contains(".tk-icon.tk-has-icon::before{display:none;}"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-icon::before{"))

        let full = encoder.encodeFullSnapshot(snapshot)
        let elements = flattenElements(full.event)
        let icon = try #require(elements.first { $0.attributes?["data-tk-id"] == "nav-icon" })
        let iconClasses = (icon.attributes?["class"] ?? "").split(separator: " ")
        #expect(iconClasses.contains("tk-icon"))
        #expect(!iconClasses.contains("tk-blocked"))
        #expect(icon.attributes?["rr_width"] == nil)
        #expect(icon.attributes?["title"] == "nav-icon")
        #expect(icon.attributes?["data-tk-icon"] == "wifi")
        #expect(flattenTextNodes(full.event).contains("Privacy  &\n  Security"))

        let invalidIcon = try #require(elements.first { $0.attributes?["data-tk-id"] == "bad-icon-val" })
        #expect(invalidIcon.attributes?["data-tk-icon"] == nil)

        let blockedIcon = try #require(elements.first { $0.attributes?["data-tk-id"] == "blocked-icon" })
        #expect(blockedIcon.attributes?["data-tk-icon"] == nil)

        // Fingerprint distinguishes different icons
        let baseFp = WireframeFingerprint(WireframeSnapshot(
            timestampMs: 1, viewportWidth: 390, viewportHeight: 844,
            roots: [WireframeNode(id: 1, role: .icon, rect: .zero, icon: "wifi")]
        ))
        let otherFp = WireframeFingerprint(WireframeSnapshot(
            timestampMs: 1, viewportWidth: 390, viewportHeight: 844,
            roots: [WireframeNode(id: 1, role: .icon, rect: .zero, icon: "camera")]
        ))
        #expect(baseFp != otherFp)
    }

    @Test func bucketedTextMaskingHidesExactLengths() throws {
        #expect(WireframeNode.bucketLength(0) == 0)
        #expect(WireframeNode.bucketLength(1) == 4)
        #expect(WireframeNode.bucketLength(4) == 4)
        #expect(WireframeNode.bucketLength(5) == 8)
        #expect(WireframeNode.bucketLength(8) == 8)
        #expect(WireframeNode.bucketLength(9) == 16)
        #expect(WireframeNode.bucketLength(120) == 16)

        let encoder = RrwebEncoder(safeLabels: [], ids: .automatic)
        let snapshot = WireframeSnapshot(
            timestampMs: 1000,
            viewportWidth: 320,
            viewportHeight: 640,
            roots: [
                WireframeNode(id: 1, role: .text, rect: WireframeRect(left: 0, top: 0, width: 100, height: 20), maskedTextLength: 2),
                WireframeNode(id: 2, role: .text, rect: WireframeRect(left: 0, top: 30, width: 100, height: 20), label: "123456"),
                WireframeNode(id: 3, role: .text, rect: WireframeRect(left: 0, top: 60, width: 100, height: 20), label: "longer personal message here"),
            ]
        )
        let full = encoder.encodeFullSnapshot(snapshot)
        let textContents = flattenTextNodes(full.event)
        #expect(textContents == ["****", "********", "****************"])
    }

    @Test func occludingContainerKeepsItsOpaqueBackgroundInline() throws {
        let encoder = RrwebEncoder(ids: .automatic)
        let snapshot = WireframeSnapshot(
            timestampMs: 1,
            viewportWidth: 320,
            viewportHeight: 640,
            roots: [
                WireframeNode(id: 1, role: .container, rect: WireframeRect(left: 0, top: 0, width: 320, height: 640), zIndex: 7,
                              identifier: "shield", style: WireframeStyle(backgroundColor: "#2e053d")),
            ]
        )
        let full = encoder.encodeFullSnapshot(snapshot)
        let shield = try #require(flattenElements(full.event).first { $0.attributes?["data-tk-id"] == "shield" })
        let style = try #require(shield.attributes?["style"])
        #expect(style.contains("background:#2e053d"))
        #expect(style.contains("z-index:7"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-container{background:transparent"))
    }

    @Test func touchEventsResolveUniqueNodeIDsAndFallbackToBody() {
        let encoder = RrwebEncoder(ids: .automatic)
        let snapshot = WireframeSnapshot(
            timestampMs: 1000,
            viewportWidth: 390,
            viewportHeight: 844,
            roots: [
                WireframeNode(
                    id: 1,
                    role: .container,
                    rect: WireframeRect(left: 0, top: 0, width: 390, height: 844),
                    zIndex: 0,
                    children: [
                        WireframeNode(id: 1, role: .button, rect: WireframeRect(left: 20, top: 20, width: 100, height: 40), zIndex: 1),
                        WireframeNode(id: 2, role: .button, rect: WireframeRect(left: 20, top: 80, width: 100, height: 40), zIndex: 2),
                    ]
                )
            ]
        )
        let full = encoder.encodeFullSnapshot(snapshot)
        let allIDs = collectAllIDs(full.event)
        #expect(Set(allIDs).count == allIDs.count) // zero ID collisions even when WireframeNode IDs match skeleton IDs

        let hitEvents = encoder.encodeTouch(WireframeTouch(timestampMs: 1200, x: 50, y: 100, targetNodeID: 2),
                                            nodeIDMap: full.nodeIDMap, fallbackNodeID: full.bodyNodeID)
        #expect(hitEvents.count == 3)
        if case let .mouseInteraction(source, type, id, x, y, pointerType) = hitEvents[0].data {
            #expect(source == 2 && type == 7 && id == full.nodeIDMap[2] && x == 50 && y == 100 && pointerType == 2)
        } else {
            Issue.record("expected TouchStart mouseInteraction")
        }
        if case let .mouseInteraction(_, type, id, _, _, _) = hitEvents[1].data {
            #expect(type == 2 && id == full.nodeIDMap[2])
        } else {
            Issue.record("expected Click mouseInteraction")
        }

        let missedEvents = encoder.encodeTouch(WireframeTouch(timestampMs: 1250, x: 300, y: 700, targetNodeID: nil),
                                               nodeIDMap: full.nodeIDMap, fallbackNodeID: full.bodyNodeID)
        if case let .mouseInteraction(_, _, id, _, _, _) = missedEvents[0].data {
            #expect(id == full.bodyNodeID)
        } else {
            Issue.record("expected fallback bodyNodeID")
        }
    }

    @Test func fingersAreEncodedAsRrwebTouchEventsWithTheirNumber() throws {
        let encoder = RrwebEncoder()
        let path = WireframePointerEvent(pointer: 1, path: [WireframeTouchPoint(timestampMs: 1000, x: 10.04, y: 20), WireframeTouchPoint(timestampMs: 1050, x: 30, y: 40)])
        let move = try #require(encoder.encodePointer(path, nodeID: 7))
        let json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(move)) as? [String: Any])
        #expect(json["type"] as? Int == 3 && json["timestamp"] as? Int == 1050)
        let data = try #require(json["data"] as? [String: Any])
        #expect(data["source"] as? Int == 6 && data["pointer"] as? Int == 1)
        let positions = try #require(data["positions"] as? [[String: Double]])
        #expect(positions == [["x": 10, "y": 20, "id": 7, "timeOffset": -50], ["x": 30, "y": 40, "id": 7, "timeOffset": 0]])
        #expect(encoder.encodePointer(WireframePointerEvent(pointer: 0, path: []), nodeID: 7) == nil)

        let point = WireframeTouchPoint(timestampMs: 5, x: 1, y: 2)
        for (action, type) in [(WireframePointerEvent.Action.start, 7), (.click, 2), (.end, 9), (.cancel, 10)] {
            let event = try #require(encoder.encodePointer(WireframePointerEvent(pointer: 0, action: action, point: point), nodeID: 3))
            #expect(event.data == .touch(type: type, id: 3, x: 1, y: 2, pointer: 0))
            #expect(try JSONDecoder().decode(RrwebEvent.self, from: JSONEncoder().encode(event)) == event)
        }
        #expect(try JSONDecoder().decode(RrwebEvent.self, from: JSONEncoder().encode(move)) == move)
    }

    @Test func tripwireRejectsTokensMediaAndCustomPluginEvents() {
        let valid = "[{\"type\":4,\"timestamp\":1,\"data\":{\"href\":\"app://home\",\"width\":390,\"height\":844}}]"
        #expect(ReplayTripwire.isValidChunkJSON(valid))
        let jwt = "eyJhbGciOiJSUzI1NiJ9.eyJzdWIiOiJ1c2VyLTEifQ.signature"
        #expect(ReplayTripwire.containsForbiddenContent(jwt))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":3,\"timestamp\":1,\"data\":{\"t\":\"\(jwt)\"}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":3,\"timestamp\":1,\"data\":{\"src\":\"data:image/png;base64,AAAA\"}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":3,\"timestamp\":1,\"data\":{\"src\":\"data:video/mp4;base64,AAAA\"}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":3,\"timestamp\":1,\"data\":{\"src\":\"data:audio/wav;base64,AAAA\"}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":5,\"timestamp\":1,\"data\":{}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("[{\"type\":6,\"timestamp\":1,\"data\":{}}]"))
        #expect(!ReplayTripwire.isValidChunkJSON("{}"))
    }

    @Test func encodesStylesHeadingsTransparentContainersAndSanitizesCSS() throws {
        let encoder = RrwebEncoder(safeLabels: ["Title", "Action"], ids: .automatic)
        let headingStyle = WireframeStyle(
            backgroundColor: "#ffffff",
            borderColor: "#cbd5e1",
            borderWidth: 1,
            cornerRadius: 12,
            textColor: "#0f172a",
            fontSize: 18,
            fontWeight: 700,
            textAlign: "left",
            isHeading: true
        )
        let unsafeStyle = WireframeStyle(
            backgroundColor: "red;background:url(data:image/png;base64,AAAA)",
            borderColor: "expression(alert(1))",
            textColor: "rgba(30, 41, 59, 0.85)",
            textAlign: "right;position:absolute"
        )
        let snapshot = WireframeSnapshot(
            timestampMs: 2000,
            viewportWidth: 390,
            viewportHeight: 844,
            roots: [
                WireframeNode(id: 1, role: .container, rect: WireframeRect(left: 0, top: 0, width: 390, height: 844), zIndex: 0),
                WireframeNode(id: 2, role: .text, rect: WireframeRect(left: 16, top: 20, width: 200, height: 28),
                              zIndex: 1, label: "Title", style: headingStyle),
                WireframeNode(id: 3, role: .button, rect: WireframeRect(left: 16, top: 60, width: 120, height: 40),
                              zIndex: 2, label: "Action", style: unsafeStyle),
                WireframeNode(id: 4, role: .switch, rect: WireframeRect(left: 16, top: 120, width: 51, height: 31),
                              zIndex: 3, state: [.checked]),
                WireframeNode(id: 5, role: .checkbox, rect: WireframeRect(left: 0, top: 200, width: 350, height: 44), zIndex: 4, state: [.checked, .selected]),
                WireframeNode(id: 6, role: .radio, rect: WireframeRect(left: 0, top: 250, width: 350, height: 44), zIndex: 5),
                WireframeNode(id: 7, role: .checkbox, rect: WireframeRect(left: 0, top: 300, width: 22, height: 22), zIndex: 6, state: [.checked]),
            ]
        )

        #expect(RrwebEncoder.stylesheet.contains(".tk-container{background:transparent;border:none;}"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-switch::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-switch.tk-checked::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-checkbox.tk-checked::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-radio.tk-checked::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-row.tk-checkbox.tk-checked::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-row.tk-radio.tk-checked::before"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-tab.tk-selected"))
        #expect(RrwebEncoder.stylesheet.contains(".tk-heading"))

        let encoded = encoder.encodeFullSnapshot(snapshot)
        let jsonString = try #require(String(data: try RrwebEncoder.serialize([encoded.event]), encoding: .utf8))
        #expect(ReplayTripwire.isValidChunkJSON(jsonString))
        #expect(jsonString.contains("tk-node tk-checkbox tk-row tk-checked tk-selected"))
        #expect(jsonString.contains("tk-node tk-radio tk-row"))
        #expect(jsonString.contains("tk-node tk-checkbox tk-checked"))

        let elements = flattenElements(encoded.event)
        let body = try #require(elements.first { $0.tagName == "body" })
        #expect(body.attributes?["style"]?.contains("background:#f1f5f9;") == true)

        let heading = try #require(elements.first { $0.attributes?["class"]?.contains("tk-heading") == true })
        let headingCSS = try #require(heading.attributes?["style"])
        #expect(headingCSS.contains("background:#ffffff"))
        #expect(headingCSS.contains("border:1px solid #cbd5e1"))
        #expect(headingCSS.contains("border-radius:12px"))
        #expect(headingCSS.contains("color:#0f172a"))
        #expect(headingCSS.contains("font-size:18px"))
        #expect(headingCSS.contains("font-weight:700"))
        #expect(headingCSS.contains("text-align:left;justify-content:flex-start"))

        let button = try #require(elements.first { $0.attributes?["class"]?.contains("tk-button") == true })
        let buttonCSS = try #require(button.attributes?["style"])
        #expect(buttonCSS.contains("color:rgba(30, 41, 59, 0.85)"))
        #expect(!buttonCSS.contains("data:image"))
        #expect(!buttonCSS.contains("expression("))
        #expect(!buttonCSS.contains("text-align:right;position:absolute"))
    }

    @Test func fingerprintTracksMaterialStyleChangesAndIgnoresSubHalfPointJitter() {
        let baseNode = WireframeNode(
            id: 1,
            role: .text,
            rect: WireframeRect(left: 10, top: 20, width: 100, height: 30),
            label: "Save",
            style: WireframeStyle(backgroundColor: "#ffffff", cornerRadius: 8.1, fontSize: 14.0, isHeading: false)
        )
        let jitteredNode = WireframeNode(
            id: 1,
            role: .text,
            rect: WireframeRect(left: 10, top: 20, width: 100, height: 30),
            label: "Save",
            style: WireframeStyle(backgroundColor: "#ffffff", cornerRadius: 8.2, fontSize: 14.1, isHeading: false)
        )
        let recoloredNode = WireframeNode(
            id: 1,
            role: .text,
            rect: WireframeRect(left: 10, top: 20, width: 100, height: 30),
            label: "Save",
            style: WireframeStyle(backgroundColor: "#2563eb", cornerRadius: 8.1, fontSize: 14.0, isHeading: true)
        )

        let fpBase = WireframeFingerprint(WireframeSnapshot(timestampMs: 1, viewportWidth: 390, viewportHeight: 844, roots: [baseNode]))
        let fpJitter = WireframeFingerprint(WireframeSnapshot(timestampMs: 2, viewportWidth: 390, viewportHeight: 844, roots: [jitteredNode]))
        let fpRecolored = WireframeFingerprint(WireframeSnapshot(timestampMs: 3, viewportWidth: 390, viewportHeight: 844, roots: [recoloredNode]))

        #expect(fpBase == fpJitter)
        #expect(fpBase != fpRecolored)
    }

    // MARK: - Helpers

    private func flattenElements(_ event: RrwebEvent) -> [RrwebNode] {
        guard case let .fullSnapshot(root, _) = event.data else { return [] }
        var out: [RrwebNode] = []
        func walk(_ node: RrwebNode) {
            if node.type == 2 { out.append(node) }
            for child in node.childNodes ?? [] { walk(child) }
        }
        walk(root)
        return out
    }

    private func flattenTextNodes(_ event: RrwebEvent) -> [String] {
        guard case let .fullSnapshot(root, _) = event.data else { return [] }
        var out: [String] = []
        func walk(_ node: RrwebNode) {
            if node.type == 3, let text = node.textContent { out.append(text) }
            for child in node.childNodes ?? [] { walk(child) }
        }
        walk(root)
        return out
    }

    private func collectAllIDs(_ event: RrwebEvent) -> [Int] {
        guard case let .fullSnapshot(root, _) = event.data else { return [] }
        var out: [Int] = []
        func walk(_ node: RrwebNode) {
            out.append(node.id)
            for child in node.childNodes ?? [] { walk(child) }
        }
        walk(root)
        return out
    }

    // MARK: - Theme

    @Test func bodyCarriesThemeAttributeAndCanvasFollowsIt() throws {
        let encoder = RrwebEncoder(ids: .automatic)
        func body(_ snapshot: WireframeSnapshot, theme: ReplayTheme? = nil) throws -> RrwebNode {
            let encoded = encoder.encodeFullSnapshot(snapshot, theme: theme)
            return try #require(flattenElements(encoded.event).first { $0.tagName == "body" })
        }
        let plain = WireframeSnapshot(timestampMs: 1, viewportWidth: 100, viewportHeight: 200)
        let light = try body(plain)
        #expect(light.attributes?["data-tk-theme"] == "light")
        #expect(light.attributes?["style"]?.contains("background:#f1f5f9;") == true)

        let detectedDark = try body(WireframeSnapshot(timestampMs: 1, viewportWidth: 100, viewportHeight: 200, theme: .dark))
        #expect(detectedDark.attributes?["data-tk-theme"] == "dark")
        #expect(detectedDark.attributes?["style"]?.contains("background:#111217;") == true)

        let overridden = try body(WireframeSnapshot(timestampMs: 1, viewportWidth: 100, viewportHeight: 200, theme: .dark), theme: .light)
        #expect(overridden.attributes?["data-tk-theme"] == "light")
    }

    @Test func themeResolutionOrderIsProviderThenDefaultThenDetectedThenLight() {
        func config(_ mode: ReplayThemeMode, provider: (@Sendable () -> ReplayTheme?)? = nil) -> ReplayConfiguration {
            ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil },
                                defaultTheme: mode, themeProvider: provider)
        }
        #expect(config(.system, provider: { .dark }).resolveTheme(detected: .light) == .dark)
        #expect(config(.light, provider: { .dark }).resolveTheme(detected: .light) == .dark)
        #expect(config(.dark, provider: { nil }).resolveTheme(detected: .light) == .dark)
        #expect(config(.light, provider: { nil }).resolveTheme(detected: .dark) == .light)
        #expect(config(.system, provider: { nil }).resolveTheme(detected: .dark) == .dark)
        #expect(config(.system).resolveTheme(detected: .dark) == .dark)
        #expect(config(.system).resolveTheme(detected: nil) == .light)
        #expect(ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil }).defaultTheme == .system)
    }

    // MARK: - Replay identifiers (privacy)

    private func idsInEncoded(_ ids: [String?], encoder: RrwebEncoder) throws -> [String] {
        let nodes = ids.enumerated().map { index, id in
            WireframeNode(id: index + 1, role: .button, rect: WireframeRect(left: 0, top: Double(index) * 50, width: 100, height: 40), identifier: id)
        }
        let snapshot = WireframeSnapshot(timestampMs: 1, viewportWidth: 390, viewportHeight: 844, roots: nodes)
        let json = String(decoding: try RrwebEncoder.serialize([encoder.encodeFullSnapshot(snapshot).event]), as: UTF8.self)
        let regex = try NSRegularExpression(pattern: "\"data-tk-id\":\"([^\"]*)\"")
        return regex.matches(in: json, range: NSRange(json.startIndex..., in: json)).compactMap { Range($0.range(at: 1), in: json).map { String(json[$0]) } }
    }

    @Test func replayIdsDefaultMasksEverything() throws {
        let leaky = ["sign-in-button", "monitor-camera-Soak camera", "alert-camera-14362eaf-1b2c-4d3e-8f9a-0123456789ab",
                     "member-jane@example.com", "tile-1234567", "alert-cry-Nursery"]
        let emitted = try idsInEncoded(leaky, encoder: RrwebEncoder())
        #expect(emitted == Array(repeating: "[masked]", count: leaky.count))
        let json = String(decoding: try RrwebEncoder.serialize([RrwebEncoder().encodeFullSnapshot(WireframeSnapshot(
            timestampMs: 1, viewportWidth: 10, viewportHeight: 10,
            roots: [WireframeNode(id: 1, role: .button, rect: WireframeRect(left: 0, top: 0, width: 5, height: 5), identifier: "monitor-camera-Soak camera")])).event]), as: UTF8.self)
        #expect(!json.contains("Soak"))
        #expect(!json.contains("title"))
        #expect(ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil }).replayIds == .none)
    }

    @Test func replayIdsLiteralsPassAndTemplatesCollapse() throws {
        let policy = ElementIds.allowList(literals: ["sign-in-button"], templates: ["alert-cry-*", "monitor-camera-*"])
        let listed = try idsInEncoded(["sign-in-button", "alert-cry-Nursery", "alert-cry-14362eaf-1b2c", "monitor-camera-Soak camera", "other-Thing"],
                                      encoder: RrwebEncoder(ids: policy))
        #expect(listed == ["sign-in-button", "alert-cry-*", "alert-cry-*", "monitor-camera-*", "[masked]"])
        let json = String(decoding: try RrwebEncoder.serialize([RrwebEncoder(ids: policy).encodeFullSnapshot(WireframeSnapshot(
            timestampMs: 1, viewportWidth: 10, viewportHeight: 10,
            roots: [WireframeNode(id: 1, role: .button, rect: WireframeRect(left: 0, top: 0, width: 5, height: 5), identifier: "sign-in-button")])).event]), as: UTF8.self)
        #expect(json.contains("\"title\":\"sign-in-button\""))
    }

    @Test func automaticPassesWordLikeNamesWhichIsWhyItIsNotTheDefault() throws {
        let automatic = try idsInEncoded(["sign-in-button", "alert-cry-Nursery", "alert-cry-Nursery Cam"], encoder: RrwebEncoder(ids: .automatic))
        #expect(automatic == ["sign-in-button", "alert-cry-Nursery", "[masked]"])
    }

    @Test func tapIdsStaysSourceCompatible() {
        let tap: TapIds = .allowList(literals: ["a"], templates: ["b-*"])
        let element: ElementIds = tap
        #expect(element.resolve("b-x") == "b-*")
        #expect(TapIds.automatic.resolve("nav-monitor") == "nav-monitor")
        #expect(TapIds.none.resolve("nav-monitor") == TapIds.masked)
        let config = ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil }, replayIds: tap)
        #expect(config.replayIds == element)
    }

    @Test func replayIdsPolicyComesFromConfigurationAndKeepsBlockedIdentifiers() throws {
        let config = ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil })
        #expect(config.replayIds == .none)
        let custom = ReplayConfiguration(ingestURL: URL(string: "https://x.test")!, accessTokenProvider: { nil }, replayIds: .allowList(literals: ["a"]))
        #expect(custom.replayIds == .allowList(literals: ["a"], templates: []))

        let encoder = RrwebEncoder(blockedIdentifiers: ["secret-panel"])
        let node = WireframeNode(id: 1, role: .container, rect: WireframeRect(left: 0, top: 0, width: 5, height: 5), identifier: "secret-panel")
        let snapshot = WireframeSnapshot(timestampMs: 1, viewportWidth: 10, viewportHeight: 10, roots: [node])
        let json = String(decoding: try RrwebEncoder.serialize([encoder.encodeFullSnapshot(snapshot).event]), as: UTF8.self)
        #expect(json.contains("tk-blocked"))
    }

    @Test func screenNamesThatAreNotConstantsAreDropped() {
        let encoder = RrwebEncoder(ids: .automatic)
        func href(_ name: String?) -> String? {
            if case let .meta(href, _, _) = encoder.encodeMeta(timestampMs: 1, width: 1, height: 1, screenName: name).data { return href }
            return nil
        }
        #expect(href("monitor") == "app://monitor")
        #expect(href("Camera Soak camera") == "app://main")
        #expect(href("camera-14362eaf") == "app://main")
    }
}
