import Foundation
import Testing
import UIKit

@testable import Omarchik

extension TranscriptDeviceLayoutTests {
    @MainActor
    private struct UserCellHandle {
        let cell: TranscriptUserCell
        let path: IndexPath
        let cellID: ChatTranscriptViewController.CellID
    }

    private struct MidFlightTarget {
        let fromHeight, toHeight, expectedBubbleMinY, lockedWidth: CGFloat
    }

    @MainActor
    private func mount(
        _ messages: [ChatMessage], state: ChatTranscriptUIState, controller: ChatTranscriptViewController,
        reduceMotion: Bool = true, isConnected: Bool = true, onSelectText: @escaping (String) -> Void = { _ in }
    ) async throws {
        let chat = Chat(messages: messages, hasCompletedInitialLoad: true)
        controller.apply(
            ChatTranscriptCollectionView(
                scopeKey: "c1::s1", chat: chat, isConnected: isConnected, hasMeasuredComposerInset: true,
                composerInset: 60, pendingLocalSendIntent: nil,
                reduceMotion: reduceMotion, uiState: state, loadImage: { _, _, _ in Data() },
                onOpenImage: { _ in }, onSelectText: onSelectText, onLoadEarlier: {},
                onRefresh: {}, onConsumeLocalSendIntent: { _ in }
            )
        )
        try await TranscriptTestHost.awaitSettled(controller)
    }

    @MainActor
    private func userCell(for rowID: String, in controller: ChatTranscriptViewController) throws -> UserCellHandle {
        let listView = try #require(controller.collectionView)
        listView.layoutIfNeeded()
        let cellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: rowID)
        let path = try #require(controller.dataSource?.indexPath(for: cellID))
        let cell = try #require(listView.cellForItem(at: path) as? TranscriptUserCell)
        return UserCellHandle(cell: cell, path: path, cellID: cellID)
    }

    @MainActor
    private func sampleMidFlight(
        cell: TranscriptUserCell, siblingCell: UICollectionViewCell?,
        listView: UICollectionView, target: MidFlightTarget
    ) async throws -> Int {
        let (low, high) = (min(target.fromHeight, target.toHeight) + 10, max(target.fromHeight, target.toHeight) - 10)
        var (midFlightCount, verifiedDuration) = (0, false)
        let deadline = ContinuousClock.now + .milliseconds(320)
        while ContinuousClock.now < deadline {
            CATransaction.flush()
            let cellLayer = cell.layer.presentation() ?? cell.layer
            let contentLayer = cell.contentView.layer.presentation() ?? cell.contentView.layer
            let bubbleLayer = cell.bubbleView.layer.presentation() ?? cell.bubbleView.layer
            let clipLayer = cell.bubbleView.textClipView.layer.presentation() ?? cell.bubbleView.textClipView.layer
            let bubbleRect = bubbleLayer.convert(bubbleLayer.bounds, to: contentLayer)
            let cellHeight = cellLayer.bounds.height
            let minYDrift = abs(bubbleRect.minY - target.expectedBubbleMinY)
            let widthDrift = abs(bubbleRect.width - target.lockedWidth)
            #expect(minYDrift <= 0.5 && bubbleRect.maxY <= cellHeight + 0.5 && widthDrift <= 0.5)
            #expect(abs(clipLayer.frame.minX - 14) <= 0.5 && abs(clipLayer.frame.minY - 10) <= 0.5)
            if let siblingCell {
                let listLayer = listView.layer.presentation() ?? listView.layer
                let cellInList = cellLayer.convert(cellLayer.bounds, to: listLayer)
                let siblingLayer = siblingCell.layer.presentation() ?? siblingCell.layer
                let siblingInList = siblingLayer.convert(siblingLayer.bounds, to: listLayer)
                #expect(abs((siblingInList.minY - cellInList.maxY) - 18) <= 0.5)
            }
            if !verifiedDuration, cellHeight > low, cellHeight < high {
                verifiedDuration = true
                let cellDur = cell.layer.animation(forKey: "bounds.size")?.duration
                let bubbleDur = cell.bubbleView.layer.animation(forKey: "bounds.size")?.duration
                let clipDur = cell.bubbleView.textClipView.layer.animation(forKey: "bounds.size")?.duration
                #expect(cellDur != nil && cellDur == bubbleDur && bubbleDur == clipDur)
            }
            if cellHeight > low && cellHeight < high { midFlightCount += 1 }
            try await Task.sleep(for: .milliseconds(16))
        }
        return midFlightCount
    }

    private func userMsg(_ id: String, _ text: String) -> ChatMessage {
        ChatMessage(role: "user", id: id, content: [.text(text)])
    }

    private func assistantMsg(_ id: String, _ runId: String, _ text: String) -> ChatMessage {
        ChatMessage(role: "assistant", id: id, content: [.text(text)], runId: runId, stopReason: "stop")
    }

    private func longUserText(lines: Int) -> String {
        (1...lines).map { idx in
            idx % 5 == 0
                ? "Line \(idx) of the user message with extra trailing prose to exercise full width."
                : "Line \(idx) of the user message."
        }.joined(separator: "\n")
    }

    private func paragraphs(_ prefix: String, count: Int) -> String {
        (0..<count).map { "\(prefix) block \($0) with enough trailing filler words to span multiple wrapped lines." }
            .joined(separator: "\n\n")
    }

    private func tinyPNGData() -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
    }

    @Test @MainActor func shortBubbleImageOnlySizingAndTeardownContainment() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        var tornDown = false
        defer { if !tornDown { host.tearDown() } }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let png = tinyPNGData()

        try await mount(
            [
                userMsg("u-short", "Hi"),
                ChatMessage(role: "user", id: "u-img-only", content: [.image(png), .image(png)])
            ],
            state: state, controller: controller, reduceMotion: true
        )
        let short = try userCell(for: controller.lastItemIDs[0], in: controller)
        let shortHeight = try #require(listView.layoutAttributesForItem(at: short.path)?.frame.height)
        #expect(shortHeight > 30 && shortHeight < 70 && short.cell.imageHostingController == nil)
        #expect(!short.cell.bubbleView.isCollapsible && short.cell.bubbleView.chevronView.isHidden)
        #expect(short.cell.bubbleView.bounds.width < floor(short.cell.bounds.width * 0.75) - 100)
        #expect(short.cell.bubbleView.isAccessibilityElement && !short.cell.bubbleView.accessibilityActivate())
        #expect(!short.cell.bubbleView.accessibilityTraits.contains(.button))

        let img = try userCell(for: controller.lastItemIDs[1], in: controller)
        let imgHeight = try #require(listView.layoutAttributesForItem(at: img.path)?.frame.height)
        #expect(img.cell.imageHostingController != nil && img.cell.bubbleView.isHidden && imgHeight >= 135)
        #expect(controller.children.contains { $0 === img.cell.imageHostingController })

        host.tearDown()
        tornDown = true
        #expect(controller.children.isEmpty && img.cell.imageHostingController == nil)
    }

    @Test @MainActor func twentyTwoLineBubblePresentationLockstepAcrossExpandAndCollapse() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        try await mount(
            [
                userMsg("u1", "Turn one"), assistantMsg("a1", "r1", "Reply one"),
                userMsg("u2", longUserText(lines: 22)), assistantMsg("a2", "r2", "Reply two")
            ],
            state: state, controller: controller, reduceMotion: false
        )
        let handle = try userCell(for: controller.lastItemIDs[2], in: controller)
        let siblingPath = try #require(
            controller.dataSource?.indexPath(for: .row(scope: "c1::s1", id: controller.lastItemIDs[3])))
        let siblingCell = listView.cellForItem(at: siblingPath)
        let collapsedHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        let (bubble, lockedWidth) = (handle.cell.bubbleView, handle.cell.bubbleView.bounds.width)
        #expect(collapsedHeight > 85 && collapsedHeight < 180)
        #expect(!handle.cell.clipsToBounds && !handle.cell.contentView.clipsToBounds)
        #expect(bubble.clipsToBounds && bubble.textClipView.clipsToBounds)
        #expect(bubble.layer.cornerRadius == 22 && bubble.layer.cornerCurve == .continuous)
        #expect(bubble.collapsedLabel.alpha == 1 && bubble.expandedLabel.alpha == 0)
        #expect(bubble.collapsedLabel.frame.origin == .zero && bubble.expandedLabel.frame.origin == .zero)
        #expect(bubble.collapsedLabel.frame.width == bubble.expandedLabel.frame.width)

        bubble.triggerToggle()
        let expandedHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        #expect(expandedHeight > collapsedHeight + 200)
        let expandSamples = try await sampleMidFlight(
            cell: handle.cell, siblingCell: siblingCell, listView: listView,
            target: MidFlightTarget(
                fromHeight: collapsedHeight, toHeight: expandedHeight, expectedBubbleMinY: 0, lockedWidth: lockedWidth)
        )
        #expect(expandSamples > 0)
        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: handle.cellID) }
        #expect(bubble.collapsedLabel.alpha == 0 && bubble.expandedLabel.alpha == 1)
        #expect(abs(bubble.chevronView.transform.a + 1) < 0.01 && abs(bubble.bounds.width - lockedWidth) <= 0.5)

        bubble.triggerToggle()
        let collapseSamples = try await sampleMidFlight(
            cell: handle.cell, siblingCell: siblingCell, listView: listView,
            target: MidFlightTarget(
                fromHeight: expandedHeight, toHeight: collapsedHeight, expectedBubbleMinY: 0, lockedWidth: lockedWidth)
        )
        #expect(collapseSamples > 0)
        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: handle.cellID) }
        try await Task.sleep(for: .milliseconds(220))
        CATransaction.flush()
        let settledHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        #expect(abs(settledHeight - collapsedHeight) <= 2.0 && abs(bubble.bounds.width - lockedWidth) <= 0.5)
        #expect(bubble.collapsedLabel.alpha == 1 && bubble.expandedLabel.alpha == 0)
        #expect(bubble.chevronView.transform == .identity)
    }

    @Test @MainActor func rapidReversalReduceMotionAndDetachedGuard() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        try await mount(
            [userMsg("u1", longUserText(lines: 22))], state: state, controller: controller, reduceMotion: false
        )
        let userRowID = controller.lastItemIDs[0]
        let handle = try userCell(for: userRowID, in: controller)
        let collapsedHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        let lockedWidth = handle.cell.bubbleView.bounds.width

        handle.cell.bubbleView.triggerToggle()
        try await Task.sleep(for: .milliseconds(35))
        handle.cell.bubbleView.triggerToggle()
        try await Task.sleep(for: .milliseconds(35))
        handle.cell.bubbleView.triggerToggle()
        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: handle.cellID) }
        let finalHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        #expect(state.isUserBubbleExpanded(rowID: userRowID) && finalHeight > collapsedHeight + 200)
        #expect(abs(handle.cell.bubbleView.bounds.width - lockedWidth) <= 0.5)

        try await mount(
            [userMsg("u1", longUserText(lines: 22))], state: state, controller: controller, reduceMotion: true
        )
        handle.cell.bubbleView.triggerToggle()
        #expect(!state.isUserBubbleExpanded(rowID: userRowID))
        #expect(!controller.isAnimatingExplicitResize(rowID: handle.cellID))
        #expect((handle.cell.bubbleView.layer.animationKeys() ?? []).isEmpty)

        let detachedState = ChatTranscriptUIState()
        let detached = ChatTranscriptViewController(uiState: detachedState)
        detached.loadViewIfNeeded()
        defer { detached.teardown() }
        try await mount(
            [userMsg("u1", longUserText(lines: 10))], state: detachedState, controller: detached, reduceMotion: false
        )
        let detachedRowID = try #require(detached.lastItemIDs.first)
        detached.animateUserBubbleResize(rowID: .row(scope: "c1::s1", id: detachedRowID))
        #expect(detachedState.isUserBubbleExpanded(rowID: detachedRowID))
    }

    @Test @MainActor func dynamicTypeVoiceOverContextMenuAndDisclosureCompatibility() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        var selected: [String] = []
        let text = (1...5).map { "Line \($0) for dynamic type and voiceover checks." }.joined(separator: "\n")
        let assistant = ChatMessage(
            role: "assistant", id: "a1", content: [.thinking("Work step"), .text("Final")],
            runId: "r1", stopReason: "stop"
        )
        try await mount(
            [userMsg("u-a11y", text), assistant], state: state, controller: controller,
            reduceMotion: true, onSelectText: { selected.append($0) }
        )
        let (rowID, handle) = (controller.lastItemIDs[0], try userCell(for: controller.lastItemIDs[0], in: controller))
        let bubble = handle.cell.bubbleView
        let baseHeight = try #require(listView.layoutAttributesForItem(at: handle.path)?.frame.height)
        #expect(bubble.isAccessibilityElement && bubble.accessibilityLabel == text)
        #expect(bubble.accessibilityTraits.contains(.button) && bubble.accessibilityHint == "Double tap to expand")
        #expect(bubble.textClipView.accessibilityElementsHidden && bubble.chevronView.accessibilityElementsHidden)
        #expect(bubble.accessibilityActivate() && state.isUserBubbleExpanded(rowID: rowID))
        let action = try #require(bubble.accessibilityCustomActions?.first)
        #expect(action.name == "Collapse" && action.actionHandler?(action) == true)
        #expect(!state.isUserBubbleExpanded(rowID: rowID))

        let interaction = try #require(bubble.interactions.compactMap { $0 as? UIContextMenuInteraction }.first)
        let config = try #require(bubble.contextMenuInteraction(interaction, configurationForMenuAtLocation: .zero))
        let preview = try #require(
            bubble.contextMenuInteraction(
                interaction, configuration: config, highlightPreviewForItemWithIdentifier: NSString(string: "p"))
        )
        #expect(preview.parameters.visiblePath != nil && preview.parameters.shadowPath != nil)
        #expect(preview.parameters.backgroundColor?.resolvedColor(with: bubble.traitCollection).cgColor.alpha == 1)
        bubble.onSelectText?(text)
        #expect(selected == [text])

        bubble.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraLarge
        bubble.updateTraitsIfNeeded()
        try await TranscriptTestHost.waitUntil {
            listView.layoutIfNeeded()
            return (listView.layoutAttributesForItem(at: handle.path)?.frame.height ?? 0) > baseHeight + 30
        }
        let turnID = try #require(controller.lastItemIDs.last)
        let turnCellID = ChatTranscriptViewController.CellID.row(scope: "c1::s1", id: turnID)
        let turnPath = try #require(controller.dataSource?.indexPath(for: turnCellID))
        let (offsetBefore, heightBefore) = (
            listView.contentOffset.y, try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        )
        controller.animateRowResize(rowID: turnCellID) { state.toggleCompletedExpanded(turnID: turnID) }
        let heightAfter = try #require(listView.layoutAttributesForItem(at: turnPath)?.frame.height)
        #expect(heightAfter > heightBefore && abs(listView.contentOffset.y - offsetBefore) <= 1.0)
    }

    @Test @MainActor func pillClearanceOffTopRevealAndImageStripOffset() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let listView = try #require(controller.collectionView)
        let png = tinyPNGData()
        try await mount(
            [
                userMsg("u1", "Lead"), assistantMsg("a1", "r1", paragraphs("Intro", count: 8)),
                ChatMessage(
                    role: "user", id: "u-img", content: [.image(png), .image(png), .text(longUserText(lines: 10))]
                ),
                userMsg("u-huge", longUserText(lines: 36)), assistantMsg("a2", "r2", paragraphs("Trail", count: 10))
            ],
            state: state, controller: controller, reduceMotion: true
        )
        let topInset = listView.adjustedContentInset.top
        let usable = listView.bounds.height - topInset - listView.adjustedContentInset.bottom
        let img = try userCell(for: controller.lastItemIDs[2], in: controller)
        let imgBefore = try #require(listView.layoutAttributesForItem(at: img.path)?.frame)
        #expect(imgBefore.height > 220)
        host.drag(to: max(-topInset, imgBefore.maxY - usable * 0.78 - topInset))
        listView.layoutIfNeeded()
        controller.updateReturnButtonVisibility()
        let offsetBeforeExpand = listView.contentOffset.y
        img.cell.bubbleView.triggerToggle()
        let imgAfter = try #require(listView.layoutAttributesForItem(at: img.path)?.frame)
        let imgUnobscured = controller.unobscuredRect(in: listView)
        #expect(listView.contentOffset.y > offsetBeforeExpand + 20)
        #expect(imgAfter.minY + 144 >= imgUnobscured.minY + 10 && imgAfter.maxY <= imgUnobscured.maxY - 68 + 1.5)

        let offsetBeforeCollapse = listView.contentOffset.y
        img.cell.bubbleView.triggerToggle()
        #expect(abs(listView.contentOffset.y - offsetBeforeCollapse) <= 1.0)

        host.drag(to: imgBefore.minY + 110 - topInset)
        listView.layoutIfNeeded()
        img.cell.bubbleView.triggerToggle()
        let frameAfterOffTop = try #require(listView.layoutAttributesForItem(at: img.path)?.frame)
        #expect(frameAfterOffTop.minY + 144 >= controller.unobscuredRect(in: listView).minY + 10)

        let huge = try userCell(for: controller.lastItemIDs[3], in: controller)
        let hugeBefore = try #require(listView.layoutAttributesForItem(at: huge.path)?.frame)
        host.drag(to: hugeBefore.minY - 200 - topInset)
        listView.layoutIfNeeded()
        huge.cell.bubbleView.triggerToggle()
        let hugeAfter = try #require(listView.layoutAttributesForItem(at: huge.path)?.frame)
        let hugeUnobscured = controller.unobscuredRect(in: listView)
        #expect(hugeAfter.height > hugeUnobscured.height && abs(hugeAfter.minY - (hugeUnobscured.minY + 12)) <= 1.5)
    }

    @Test @MainActor func sameIDEchoUpdatesDuringAnimationAndAfterReuse() async throws {
        let host = TranscriptTestHost.make(makeKey: true)
        defer { host.tearDown() }
        let (state, controller) = (host.state, host.controller)
        let png = tinyPNGData()

        try await mount(
            [userMsg("u-echo", longUserText(lines: 18))], state: state, controller: controller,
            reduceMotion: false, isConnected: true
        )
        let echo = try userCell(for: try #require(controller.lastItemIDs.first), in: controller)
        echo.cell.bubbleView.triggerToggle()
        CATransaction.flush()
        let keysBefore = Set(echo.cell.bubbleView.layer.animationKeys() ?? [])
        #expect(!keysBefore.isEmpty)

        try await mount(
            [userMsg("u-echo", longUserText(lines: 18))], state: state, controller: controller,
            reduceMotion: false, isConnected: true
        )
        #expect(Set(echo.cell.bubbleView.layer.animationKeys() ?? []).isSuperset(of: keysBefore))

        let updatedText = longUserText(lines: 14) + "\nEdited echo line."
        try await mount(
            [userMsg("u-echo", updatedText)], state: state, controller: controller,
            reduceMotion: false, isConnected: false
        )
        #expect(echo.cell.bubbleView.text == updatedText && !echo.cell.configuredIsConnected)
        try await TranscriptTestHost.waitUntil { !controller.isAnimatingExplicitResize(rowID: echo.cellID) }

        echo.cell.prepareForReuse()
        #expect(echo.cell.imageHostingController == nil && echo.cell.cellID == nil)
        try await mount(
            [ChatMessage(role: "user", id: "u-img-reuse", content: [.image(png), .text("With image")])],
            state: state, controller: controller, reduceMotion: true, isConnected: true
        )
        let withImg = try userCell(for: try #require(controller.lastItemIDs.first), in: controller)
        #expect(withImg.cell.imageHostingController != nil && withImg.cell.configuredIsConnected)
        try await mount(
            [userMsg("u-img-reuse", "Text only after update")],
            state: state, controller: controller, reduceMotion: true, isConnected: false
        )
        #expect(withImg.cell.imageHostingController == nil && !withImg.cell.configuredIsConnected)
        #expect(withImg.cell.bubbleView.text == "Text only after update")
    }
}
