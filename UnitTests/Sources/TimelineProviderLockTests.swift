//
// Copyright 2026 Junchat.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Combine
@testable import ElementX
import Foundation
import MatrixRustSDK
import Testing

@MainActor
extension TimelineViewModelTests {
    @Test
    func forwardPaginationResumingDuringPreparationKeepsTheSelectedProvider() async throws {
        let items = [
            makeProviderLockItem(eventID: "pagination-race-1"),
            makeProviderLockItem(eventID: "pagination-race-2")
        ]
        let timelineController = ProviderRaceTimelineController(timelineItems: items)
        let viewModel = makeProviderLockViewModel(timelineController: timelineController)
        viewModel.state.timelineState.isLive = false
        viewModel.state.timelineState.paginationState = .init(backward: .idle, forward: .endReached)

        let paginationStarted = deferFulfillment(timelineController.paginationGate.started) { _ in true }
        viewModel.process(viewAction: .paginateForwards)
        try await paginationStarted.fulfill()

        viewModel.process(viewAction: .handleTimelineItemMenuAction(itemID: items[0].id, action: .selectMessages))
        viewModel.process(viewAction: .toggleMessageSelection(itemID: items[1].id))
        let contentStarted = deferFulfillment(timelineController.contentGate.started) { _ in true }
        let forwarded = forwardingFulfillment(viewModel: viewModel, itemIDs: items.map(\.id))
        viewModel.process(viewAction: .forwardMessageSelection)
        try await contentStarted.fulfill()

        let focusLiveAttempted = deferFulfillment(timelineController.focusLiveAttempts) { _ in true }
        timelineController.paginationGate.resume()
        try await focusLiveAttempted.fulfill()
        timelineController.contentGate.resume()
        try await forwarded.fulfill()

        #expect(timelineController.source == .exact)
        #expect(timelineController.contentSources == [.exact, .exact])
        #expect(!viewModel.state.timelineState.isLive)
    }

    @Test
    func sendCompletionResumingDuringPreparationKeepsTheSelectedProvider() async throws {
        let items = [
            makeProviderLockItem(eventID: "send-race-1"),
            makeProviderLockItem(eventID: "send-race-2")
        ]
        let timelineController = ProviderRaceTimelineController(timelineItems: items)
        let viewModel = makeProviderLockViewModel(timelineController: timelineController)
        viewModel.state.timelineState.isLive = false

        let sendStarted = deferFulfillment(timelineController.sendGate.started) { _ in true }
        viewModel.process(composerAction: .sendMessage(plain: "message",
                                                       html: nil,
                                                       mode: .default,
                                                       intentionalMentions: .init(userIDs: [], atRoom: false)))
        try await sendStarted.fulfill()

        viewModel.process(viewAction: .handleTimelineItemMenuAction(itemID: items[0].id, action: .selectMessages))
        viewModel.process(viewAction: .toggleMessageSelection(itemID: items[1].id))
        let contentStarted = deferFulfillment(timelineController.contentGate.started) { _ in true }
        let forwarded = forwardingFulfillment(viewModel: viewModel, itemIDs: items.map(\.id))
        viewModel.process(viewAction: .forwardMessageSelection)
        try await contentStarted.fulfill()

        let focusLiveAttempted = deferFulfillment(timelineController.focusLiveAttempts) { _ in true }
        timelineController.sendGate.resume()
        try await focusLiveAttempted.fulfill()
        timelineController.contentGate.resume()
        try await forwarded.fulfill()

        #expect(timelineController.source == .exact)
        #expect(timelineController.contentSources == [.exact, .exact])
        #expect(!viewModel.state.timelineState.isLive)
    }

    @Test
    func directFocusResumingDuringPreparationKeepsTheSelectedProvider() async throws {
        let items = [
            makeProviderLockItem(eventID: "focus-race-1"),
            makeProviderLockItem(eventID: "focus-race-2")
        ]
        let timelineController = ProviderRaceTimelineController(timelineItems: items)
        let viewModel = makeProviderLockViewModel(timelineController: timelineController)
        viewModel.state.timelineState.isLive = false

        let focusStarted = deferFulfillment(timelineController.focusGate.started) { _ in true }
        let focusTask = Task { await viewModel.focusOnEvent(eventID: "coordinator-focus") }
        try await focusStarted.fulfill()

        viewModel.process(viewAction: .handleTimelineItemMenuAction(itemID: items[0].id, action: .selectMessages))
        viewModel.process(viewAction: .toggleMessageSelection(itemID: items[1].id))
        let contentStarted = deferFulfillment(timelineController.contentGate.started) { _ in true }
        let forwarded = forwardingFulfillment(viewModel: viewModel, itemIDs: items.map(\.id))
        viewModel.process(viewAction: .forwardMessageSelection)
        try await contentStarted.fulfill()

        let focusCompleted = deferFulfillment(timelineController.focusCompletions) { _ in true }
        timelineController.focusGate.resume()
        try await focusCompleted.fulfill()
        timelineController.contentGate.resume()
        try await forwarded.fulfill()
        await focusTask.value

        #expect(timelineController.source == .exact)
        #expect(timelineController.contentSources == [.exact, .exact])
    }

    @Test
    func coordinatorDirectFocusIsIgnoredDuringMessageSelection() async {
        let item = makeProviderLockItem(eventID: "direct-focus-lock")
        let timelineController = MockTimelineController(timelineItems: [item])
        let viewModel = makeProviderLockViewModel(timelineController: timelineController)
        viewModel.process(viewAction: .handleTimelineItemMenuAction(itemID: item.id, action: .selectMessages))

        await viewModel.focusOnEvent(eventID: "coordinator-focus")

        #expect(timelineController.focusOnEventCallCount == 0)
        #expect(viewModel.state.messageSelectionState.selectedIDs == [item.id.eventOrTransactionID])
    }

    @Test
    func timelineControllerRejectsFocusSubscribedBeforeProviderLock() async throws {
        let liveTimeline = try makeTimelineProxy(kind: .live)
        let focussedTimeline = try makeTimelineProxy(kind: .detached)
        let roomProxy = JoinedRoomProxyMock(.init(name: ""))
        roomProxy.timeline = liveTimeline
        roomProxy.timelineFocusedOnEventEventIDNumberOfEventsReturnValue = .success(focussedTimeline)
        let subscriptionGate = TimelineOperationGate()
        focussedTimeline.subscribeForUpdatesClosure = {
            await subscriptionGate.wait()
        }
        let timelineController = makeTimelineController(roomProxy: roomProxy, timelineProxy: liveTimeline)
        let providerMutationToken = try #require(timelineController.providerMutationToken())

        let subscriptionStarted = deferFulfillment(subscriptionGate.started) { _ in true }
        let focusTask = Task {
            await timelineController.focusOnEvent("target", timelineSize: 100, using: providerMutationToken)
        }
        try await subscriptionStarted.fulfill()
        timelineController.setProviderMutationLocked(true)
        subscriptionGate.resume()

        switch await focusTask.value {
        case .failure(.providerMutationInvalidated):
            break
        default:
            Issue.record("A focus resolved after provider locking should be invalidated.")
        }
        #expect(timelineController.timelineKind == .live)
    }

    @Test
    func timelineControllerRejectsStaleFocusLiveAfterProviderUnlocks() async throws {
        let liveTimeline = try makeTimelineProxy(kind: .live)
        let focussedTimeline = try makeTimelineProxy(kind: .detached)
        let roomProxy = JoinedRoomProxyMock(.init(name: ""))
        roomProxy.timeline = liveTimeline
        roomProxy.timelineFocusedOnEventEventIDNumberOfEventsReturnValue = .success(focussedTimeline)
        let timelineController = makeTimelineController(roomProxy: roomProxy, timelineProxy: liveTimeline)
        let focusToken = try #require(timelineController.providerMutationToken())
        _ = await timelineController.focusOnEvent("target", timelineSize: 100, using: focusToken)
        #expect(timelineController.timelineKind == .detached)

        let staleToken = try #require(timelineController.providerMutationToken())
        timelineController.setProviderMutationLocked(true)
        timelineController.setProviderMutationLocked(false)

        #expect(!timelineController.focusLive(using: staleToken))
        #expect(timelineController.timelineKind == .detached)
        let currentToken = try #require(timelineController.providerMutationToken())
        #expect(timelineController.focusLive(using: currentToken))
        #expect(timelineController.timelineKind == .live)
    }

    private func makeProviderLockViewModel(timelineController: TimelineControllerProtocol) -> TimelineViewModel {
        TimelineViewModel(roomProxy: JoinedRoomProxyMock(.init(name: "")),
                          timelineController: timelineController,
                          userSession: UserSessionMock(.init()),
                          mediaPlayerProvider: MediaPlayerProviderMock(),
                          userIndicatorController: userIndicatorControllerMock,
                          appMediator: AppMediatorMock.default,
                          appSettings: ServiceLocator.shared.settings,
                          analyticsService: ServiceLocator.shared.analytics,
                          emojiProvider: EmojiProvider(appSettings: ServiceLocator.shared.settings),
                          linkMetadataProvider: LinkMetadataProvider(),
                          timelineControllerFactory: TimelineControllerFactoryMock(.init()))
    }

    private func forwardingFulfillment(viewModel: TimelineViewModel,
                                       itemIDs: [TimelineItemIdentifier]) -> DeferredFulfillment<TimelineViewModelAction> {
        deferFulfillment(viewModel.actions) { action in
            guard case .displayMessageForwarding(let forwardingBatch) = action else { return false }
            return forwardingBatch.items.map(\.id) == itemIDs
        }
    }

    private func makeProviderLockItem(eventID: String) -> TextRoomTimelineItem {
        TextRoomTimelineItem(id: .event(uniqueID: .init(UUID().uuidString), eventOrTransactionID: .eventID(eventID)),
                             timestamp: .mock,
                             isOutgoing: false,
                             isEditable: false,
                             canBeRepliedTo: true,
                             sender: .init(id: "@alice:server.com", displayName: "alice"),
                             content: .init(body: "Hello, World!"))
    }

    private func makeTimelineProxy(kind: TimelineKind) throws -> TimelineProxyMock {
        let timelineProxy = TimelineProxyMock(.init())
        let timelineItemProvider = try #require(timelineProxy.timelineItemProvider as? TimelineItemProviderMock)
        timelineItemProvider.kind = kind
        timelineItemProvider.underlyingUpdatePublisher = Empty().eraseToAnyPublisher()
        return timelineProxy
    }

    private func makeTimelineController(roomProxy: JoinedRoomProxyProtocol,
                                        timelineProxy: TimelineProxyProtocol) -> TimelineController {
        TimelineController(roomProxy: roomProxy,
                           timelineProxy: timelineProxy,
                           initialFocussedEventID: nil,
                           timelineItemFactory: ProviderLockRoomTimelineItemFactoryStub(),
                           mediaProvider: MediaProviderMock(),
                           appSettings: ServiceLocator.shared.settings)
    }
}

private struct ProviderLockRoomTimelineItemFactoryStub: RoomTimelineItemFactoryProtocol {
    func buildTimelineItem(for eventItemProxy: EventTimelineItemProxy, isDM: Bool) -> RoomTimelineItemProtocol? {
        nil
    }

    func buildTimelineItemReply(_ details: InReplyToDetails) -> TimelineItemReply {
        fatalError("Not used by provider lock tests.")
    }
}

@MainActor
private final class TimelineOperationGate {
    let started = PassthroughSubject<Void, Never>()
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            started.send()
        }
    }

    func resume() {
        let continuation = continuation
        self.continuation = nil
        continuation?.resume()
    }
}

@MainActor
private final class ProviderRaceTimelineController: MockTimelineController {
    enum Source: Equatable {
        case exact
        case live
        case focussed
    }

    let paginationGate = TimelineOperationGate()
    let sendGate = TimelineOperationGate()
    let focusGate = TimelineOperationGate()
    let contentGate = TimelineOperationGate()
    let focusLiveAttempts = PassthroughSubject<Void, Never>()
    let focusCompletions = PassthroughSubject<Void, Never>()

    private(set) var source = Source.exact
    private(set) var contentSources = [Source]()

    init(timelineItems: [RoomTimelineItemProtocol]) {
        super.init(timelineKind: .detached, timelineItems: timelineItems)
    }

    override func paginateForwards(requestSize: UInt16) async -> Result<Void, TimelineControllerError> {
        await paginationGate.wait()
        return .success(())
    }

    override func sendMessage(_ message: String,
                              html: String?,
                              inReplyToEventID: String?,
                              intentionalMentions: IntentionalMentions) async {
        await sendGate.wait()
    }

    override func focusOnEvent(_ eventID: String,
                               timelineSize: UInt16,
                               using providerMutationToken: TimelineProviderMutationToken) async -> Result<Void, TimelineControllerError> {
        await focusGate.wait()
        let result = await super.focusOnEvent(eventID,
                                              timelineSize: timelineSize,
                                              using: providerMutationToken)
        if case .success = result {
            source = .focussed
        }
        focusCompletions.send()
        return result
    }

    override func focusLive(using providerMutationToken: TimelineProviderMutationToken) -> Bool {
        let didFocusLive = super.focusLive(using: providerMutationToken)
        if didFocusLive {
            source = .live
        }
        focusLiveAttempts.send()
        return didFocusLive
    }

    override func messageEventContent(for itemID: TimelineItemIdentifier) async -> RoomMessageEventContentWithoutRelation? {
        contentSources.append(source)
        if contentSources.count == 1 {
            await contentGate.wait()
        }
        return .init(noHandle: .init())
    }
}
