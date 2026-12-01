//
// Copyright 2026 Junchat.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Clocks
import Combine
@testable import ElementX
import Foundation
import MatrixRustSDK
import Testing

@MainActor
struct TimelineReadReceiptTests {
    init() {
        AppSettings.resetAllSettings()
    }

    @Test(arguments: [true, false])
    func visibleEventSendsSelectedReceiptType(sharePresence: Bool) async throws {
        let timeline = try makeTimeline()
        let recorder = ReadReceiptRecorder()
        timeline.sendReadReceiptForTypeClosure = { await recorder.send(eventID: $0, type: $1) }
        ServiceLocator.shared.settings.sharePresence = sharePresence
        let controller = makeController(timeline: timeline)

        await controller.sendReadReceipt(for: itemID)

        #expect(await recorder.types == [sharePresence ? .read : .readPrivate, .fullyRead])
        #expect(await recorder.eventIDs == ["visible", "visible"])
        #expect(!timeline.markAsReadReceiptTypeCalled)
    }

    @Test
    func virtualAndLocalOnlyItemsDoNotSendReceipts() async throws {
        let timeline = try makeTimeline()
        let controller = makeController(timeline: timeline)

        await controller.sendReadReceipt(for: .virtual(uniqueID: .init("virtual")))
        await controller.sendReadReceipt(for: .event(uniqueID: .init("local"), eventOrTransactionID: .transactionID("local")))

        #expect(!timeline.sendReadReceiptForTypeCalled)
    }

    @Test
    func transientFailureRetriesAndDeduplicatesInFlightVisibleEvent() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let controller = makeController(timeline: timeline, clock: clock)
        timeline.sendReadReceiptForTypeReturnValue = .failure(.sdkError(URLError(.notConnectedToInternet)))
        let task = Task { await controller.sendReadReceipt(for: itemID) }
        defer { task.cancel() }

        await clock.advance()
        #expect(timeline.sendReadReceiptForTypeCallsCount == 1)
        #expect(timeline.sendReadReceiptForTypeReceivedArguments?.eventID == "visible")
        await controller.sendReadReceipt(for: itemID)
        #expect(timeline.sendReadReceiptForTypeCallsCount == 1)

        timeline.sendReadReceiptForTypeReturnValue = .success(())
        await clock.advance(by: .seconds(1))
        await task.value
        await clock.run()

        #expect(timeline.sendReadReceiptForTypeCallsCount == 3)
        #expect(timeline.sendReadReceiptForTypeReceivedArguments?.eventID == "visible")
        #expect(timeline.sendReadReceiptForTypeReceivedArguments?.type == .fullyRead)
        #expect(!timeline.markAsReadReceiptTypeCalled)
    }

    @Test
    func persistentFailureStopsAfterThreeAttemptsAndAllowsLaterRequest() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let controller = makeController(timeline: timeline, clock: clock)
        timeline.sendReadReceiptForTypeReturnValue = .failure(.sdkError(URLError(.notConnectedToInternet)))
        let task = Task { await controller.sendReadReceipt(for: itemID) }
        defer { task.cancel() }

        await clock.advance()
        #expect(timeline.sendReadReceiptForTypeCallsCount == 1)
        await clock.advance(by: .seconds(1))
        #expect(timeline.sendReadReceiptForTypeCallsCount == 2)
        await clock.advance(by: .seconds(1))
        #expect(timeline.sendReadReceiptForTypeCallsCount == 2)
        await clock.advance(by: .seconds(1))
        await task.value
        await clock.run()
        #expect(timeline.sendReadReceiptForTypeCallsCount == 3)
        #expect(timeline.sendReadReceiptForTypeReceivedArguments?.type != .fullyRead)

        timeline.sendReadReceiptForTypeReturnValue = .success(())
        await controller.sendReadReceipt(for: itemID)
        #expect(timeline.sendReadReceiptForTypeCallsCount == 5)
    }

    @Test
    func cancellationStopsRetryAndReleasesInFlightRequest() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let controller = makeController(timeline: timeline, clock: clock)
        timeline.sendReadReceiptForTypeReturnValue = .failure(.sdkError(URLError(.notConnectedToInternet)))
        let task = Task { await controller.sendReadReceipt(for: itemID) }

        await clock.advance()
        #expect(timeline.sendReadReceiptForTypeCallsCount == 1)
        task.cancel()
        await task.value
        await clock.run()
        #expect(timeline.sendReadReceiptForTypeCallsCount == 1)

        timeline.sendReadReceiptForTypeReturnValue = .success(())
        await controller.sendReadReceipt(for: itemID)
        #expect(timeline.sendReadReceiptForTypeCallsCount == 3)
    }

    @Test
    func fullyReadFailureRetriesOnlyMarkerOnObservedEvent() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let recorder = ReadReceiptRecorder(fullyReadFailures: 1)
        let completedMarkerAttempts = PassthroughSubject<Void, Never>()
        let initialMarkerAttempt = deferFulfillment(completedMarkerAttempts) { _ in true }
        timeline.sendReadReceiptForTypeClosure = { eventID, type in
            let result = await recorder.send(eventID: eventID, type: type)
            if type == .fullyRead {
                completedMarkerAttempts.send(())
            }
            return result
        }
        ServiceLocator.shared.settings.sharePresence = true
        let controller = makeController(timeline: timeline, clock: clock)
        let task = Task { await controller.sendReadReceipt(for: itemID) }
        defer { task.cancel() }

        try await initialMarkerAttempt.fulfill()
        #expect(await recorder.types == [.read, .fullyRead])
        await controller.sendReadReceipt(for: itemID)
        #expect(await recorder.types == [.read, .fullyRead])
        await clock.advance(by: .seconds(1))
        await task.value

        #expect(await recorder.types == [.read, .fullyRead, .fullyRead])
        #expect(await recorder.eventIDs == ["visible", "visible", "visible"])
        #expect(!timeline.markAsReadReceiptTypeCalled)
    }

    @Test
    func fullyReadFailureIsBoundedAndCancellationStopsMarkerRetry() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let recorder = ReadReceiptRecorder(fullyReadFailures: 10)
        let completedMarkerAttempts = PassthroughSubject<Void, Never>()
        let initialMarkerAttempt = deferFulfillment(completedMarkerAttempts) { _ in true }
        timeline.sendReadReceiptForTypeClosure = { eventID, type in
            let result = await recorder.send(eventID: eventID, type: type)
            if type == .fullyRead {
                completedMarkerAttempts.send(())
            }
            return result
        }
        ServiceLocator.shared.settings.sharePresence = true
        let controller = makeController(timeline: timeline, clock: clock)
        let task = Task { await controller.sendReadReceipt(for: itemID) }
        defer { task.cancel() }

        try await initialMarkerAttempt.fulfill()
        let secondMarkerAttempt = deferFulfillment(completedMarkerAttempts) { _ in true }
        await clock.advance(by: .seconds(1))
        try await secondMarkerAttempt.fulfill()
        await clock.advance(by: .seconds(2))
        await task.value
        #expect(await recorder.types == [.read, .fullyRead, .fullyRead, .fullyRead])

        let markerAttemptBeforeCancellation = deferFulfillment(completedMarkerAttempts) { _ in true }
        let cancelledTask = Task { await controller.sendReadReceipt(for: itemID) }
        defer { cancelledTask.cancel() }
        try await markerAttemptBeforeCancellation.fulfill()
        cancelledTask.cancel()
        await cancelledTask.value
        await clock.run()
        #expect(await recorder.types == [.read, .fullyRead, .fullyRead, .fullyRead, .read, .fullyRead])
    }

    @Test
    func alreadyCancelledRequestDoesNotSend() async throws {
        let timeline = try makeTimeline()
        let controller = makeController(timeline: timeline)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await controller.sendReadReceipt(for: itemID)
        }

        await task.value

        #expect(!timeline.sendReadReceiptForTypeCalled)
    }

    @Test
    func retryKeepsOriginalProviderEventAndReceiptTypeAfterFocusChanges() async throws {
        let clock = TestClock<Duration>()
        let originalTimeline = try makeTimeline()
        let replacementTimeline = try makeTimeline(kind: .detached)
        let room = JoinedRoomProxyMock(.init(name: ""))
        room.timeline = originalTimeline
        room.timelineFocusedOnEventEventIDNumberOfEventsReturnValue = .success(replacementTimeline)
        ServiceLocator.shared.settings.sharePresence = true
        let controller = makeController(timeline: originalTimeline, room: room, clock: clock)
        let recorder = ReadReceiptRecorder(readFailures: 1)
        let completedReadAttempts = PassthroughSubject<Void, Never>()
        let initialReadAttempt = deferFulfillment(completedReadAttempts) { _ in true }
        originalTimeline.sendReadReceiptForTypeClosure = { eventID, type in
            let result = await recorder.send(eventID: eventID, type: type)
            completedReadAttempts.send(())
            return result
        }
        let task = Task { await controller.sendReadReceipt(for: itemID) }
        defer { task.cancel() }

        try await initialReadAttempt.fulfill()
        #expect(originalTimeline.sendReadReceiptForTypeCallsCount == 1)
        #expect(originalTimeline.sendReadReceiptForTypeReceivedArguments?.eventID == "visible")
        #expect(originalTimeline.sendReadReceiptForTypeReceivedArguments?.type == .read)
        let token = try #require(controller.providerMutationToken(ensuringProviderIsConfigured: true))
        guard case .success = await controller.focusOnEvent("other", timelineSize: 10, using: token) else {
            Issue.record("Could not switch the timeline provider")
            return
        }
        // The same event in the new provider is not suppressed by the old provider's pending request.
        await controller.sendReadReceipt(for: itemID)
        ServiceLocator.shared.settings.sharePresence = false
        await clock.advance(by: .seconds(1))
        await task.value

        #expect(await recorder.types == [.read, .read, .fullyRead])
        #expect(await recorder.eventIDs == ["visible", "visible", "visible"])
        #expect(replacementTimeline.sendReadReceiptForTypeCallsCount == 2)
        #expect(!originalTimeline.markAsReadReceiptTypeCalled)
        #expect(!replacementTimeline.markAsReadReceiptTypeCalled)
        #expect(!room.markAsReadReceiptTypeCalled)
    }

    @Test
    func newerObservedEventSupersedesInFlightOlderRetryWithoutRegressing() async throws {
        let clock = TestClock<Duration>()
        let timeline = try makeTimeline()
        let recorder = ReadReceiptRecorder()
        let firstAttemptDone = PassthroughSubject<Void, Never>()
        let waitForFirstAttempt = deferFulfillment(firstAttemptDone) { _ in true }
        timeline.sendReadReceiptForTypeClosure = { eventID, type in
            if eventID == "older" {
                let result = await recorder.recordFailure(eventID: eventID, type: type)
                firstAttemptDone.send(())
                return result
            }
            return await recorder.send(eventID: eventID, type: type)
        }
        ServiceLocator.shared.settings.sharePresence = true
        let controller = makeController(timeline: timeline, clock: clock)

        let olderID = TimelineItemIdentifier.event(uniqueID: .init("older"), eventOrTransactionID: .eventID("older"))
        let newerID = TimelineItemIdentifier.event(uniqueID: .init("newer"), eventOrTransactionID: .eventID("newer"))

        let olderTask = Task { await controller.sendReadReceipt(for: olderID) }
        defer { olderTask.cancel() }
        try await waitForFirstAttempt.fulfill()

        await controller.sendReadReceipt(for: newerID)
        await clock.advance(by: .seconds(5))
        await olderTask.value

        #expect(await recorder.eventIDs == ["older", "newer", "newer"])
        #expect(await recorder.types == [.read, .read, .fullyRead])
    }

    @Test
    func olderEventInTimelineCannotRegressConfirmedNewerReceipt() async throws {
        let timeline = try makeTimeline()
        let provider = try #require(timeline.timelineItemProvider as? TimelineItemProviderMock)
        let olderItem = TextRoomTimelineItem(id: .event(uniqueID: .init("older"), eventOrTransactionID: .eventID("older")),
                                             timestamp: .mock,
                                             isOutgoing: false,
                                             isEditable: false,
                                             canBeRepliedTo: true,
                                             sender: .init(id: "@alice:junchat.yyzs120.cn"),
                                             content: .init(body: "older"))
        let newerItem = TextRoomTimelineItem(id: .event(uniqueID: .init("newer"), eventOrTransactionID: .eventID("newer")),
                                             timestamp: .mock,
                                             isOutgoing: false,
                                             isEditable: false,
                                             canBeRepliedTo: true,
                                             sender: .init(id: "@alice:junchat.yyzs120.cn"),
                                             content: .init(body: "newer"))
        let factory = StaticTimelineItemFactory(itemsByEventID: ["older": olderItem, "newer": newerItem])
        let proxies: [TimelineItemProxy] = [
            .event(.init(item: EventTimelineItem.mockMessage(configuration: .init(eventID: "older")), uniqueID: .init("older"))),
            .event(.init(item: EventTimelineItem.mockMessage(configuration: .init(eventID: "newer")), uniqueID: .init("newer")))
        ]
        provider.itemProxies = proxies
        let updateSubject = CurrentValueSubject<([TimelineItemProxy], TimelinePaginationState), Never>((proxies, .initial))
        provider.underlyingUpdatePublisher = updateSubject.eraseToAnyPublisher()

        let recorder = ReadReceiptRecorder()
        timeline.sendReadReceiptForTypeClosure = { await recorder.send(eventID: $0, type: $1) }
        let room = JoinedRoomProxyMock(.init(name: ""))
        room.timeline = timeline
        let controller = TimelineController(roomProxy: room,
                                            timelineProxy: timeline,
                                            initialFocussedEventID: nil,
                                            timelineItemFactory: factory,
                                            mediaProvider: MediaProviderMock(),
                                            appSettings: ServiceLocator.shared.settings)
        for _ in 0..<200 where controller.timelineItems.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.timelineItems.count == 2)

        await controller.sendReadReceipt(for: newerItem.id)
        await controller.sendReadReceipt(for: olderItem.id)

        #expect(await recorder.eventIDs == ["newer", "newer"])
    }

    @Test
    func mediaVoiceLocationAndPollSendsAwaitPrivacyModeAuthorityBeforeDispatching() async throws {
        let timeline = try makeTimeline()
        let order = SendOrderRecorder()
        timeline.sendAudioUrlAudioInfoCaptionRequestHandleClosure = { _, _, _, _ in
            await order.record("sendAudio")
            return .success(())
        }
        timeline.sendFileUrlFileInfoCaptionRequestHandleClosure = { _, _, _, _ in
            await order.record("sendFile")
            return .success(())
        }
        timeline.sendImageUrlThumbnailURLImageInfoCaptionRequestHandleClosure = { _, _, _, _, _ in
            await order.record("sendImage")
            return .success(())
        }
        timeline.sendVideoUrlThumbnailURLVideoInfoCaptionRequestHandleClosure = { _, _, _, _, _ in
            await order.record("sendVideo")
            return .success(())
        }
        timeline.sendLocationBodyGeoURIDescriptionZoomLevelAssetTypeClosure = { _, _, _, _, _ in
            await order.record("sendLocation")
            return .success(())
        }
        timeline.sendVoiceMessageUrlAudioInfoWaveformRequestHandleClosure = { _, _, _, _ in
            await order.record("sendVoiceMessage")
            return .success(())
        }
        timeline.createPollQuestionAnswersPollKindClosure = { _, _, _ in
            await order.record("createPoll")
            return .success(())
        }

        let room = JoinedRoomProxyMock(.init(id: "!privacy-media:junchat.yyzs120.cn", name: "Privacy"))
        room.timeline = timeline
        let privacyModeService = RecordingPrivacyModeService(order: order)
        let controller = TimelineController(roomProxy: room,
                                            timelineProxy: timeline,
                                            initialFocussedEventID: nil,
                                            timelineItemFactory: ReadReceiptTimelineItemFactory(),
                                            mediaProvider: MediaProviderMock(),
                                            appSettings: ServiceLocator.shared.settings,
                                            privacyModeService: privacyModeService)

        let dummyURL = URL(fileURLWithPath: "/tmp/dummy")
        let audioInfo = AudioInfo(duration: 1, size: 10, mimetype: "audio/ogg")
        let fileInfo = FileInfo(mimetype: "application/pdf", size: 10, thumbnailInfo: nil, thumbnailSource: nil)
        let imageInfo = ImageInfo(height: 10, width: 10, mimetype: "image/png", size: 10, thumbnailInfo: nil, thumbnailSource: nil, blurhash: nil, isAnimated: nil)
        let videoInfo = VideoInfo(duration: 1, height: 10, width: 10, mimetype: "video/mp4", size: 10, thumbnailInfo: nil, thumbnailSource: nil, blurhash: nil)
        let geoURI = GeoURI(latitude: 1.0, longitude: 2.0)

        guard case .success = await controller.sendAudio(url: dummyURL, audioInfo: audioInfo, caption: nil, requestHandle: { _ in }),
              case .success = await controller.sendFile(url: dummyURL, fileInfo: fileInfo, caption: nil, requestHandle: { _ in }),
              case .success = await controller.sendImage(url: dummyURL, thumbnailURL: dummyURL, imageInfo: imageInfo, caption: nil, requestHandle: { _ in }),
              case .success = await controller.sendVideo(url: dummyURL, thumbnailURL: dummyURL, videoInfo: videoInfo, caption: nil, requestHandle: { _ in }),
              case .success = await controller.sendLocation(body: "loc", geoURI: geoURI, description: nil, zoomLevel: nil, assetType: nil),
              case .success = await controller.sendVoiceMessage(url: dummyURL, audioInfo: audioInfo, waveform: [0.5], requestHandle: { _ in }),
              case .success = await controller.createPoll(question: "Q", answers: ["A", "B"], pollKind: .disclosed) else {
            Issue.record("Expected all sends to succeed after privacy mode authority resolves.")
            return
        }

        #expect(await order.events == [
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendAudio",
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendFile",
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendImage",
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendVideo",
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendLocation",
            "privacy:!privacy-media:junchat.yyzs120.cn", "sendVoiceMessage",
            "privacy:!privacy-media:junchat.yyzs120.cn", "createPoll"
        ])

        // Cancelled task fails closed before dispatching to activeTimeline.
        let cancelledResult = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await controller.sendImage(url: dummyURL, thumbnailURL: dummyURL, imageInfo: imageInfo, caption: nil) { _ in }
        }.value
        guard case .failure = cancelledResult else {
            Issue.record("Expected cancelled send to fail before dispatching.")
            return
        }
        #expect(timeline.sendImageUrlThumbnailURLImageInfoCaptionRequestHandleCallsCount == 1)
    }

    @Test
    func redactedTailReadReceiptAdvancesOnlyWhenLiveAndScrolledToBottom() {
        let olderVisibleID = TimelineItemIdentifier.event(uniqueID: .init("older"), eventOrTransactionID: .eventID("older"))
        let latestVisibleID = TimelineItemIdentifier.event(uniqueID: .init("latest-visible"), eventOrTransactionID: .eventID("latest-visible"))
        let redactedTailID = TimelineItemIdentifier.event(uniqueID: .init("redacted-tail"), eventOrTransactionID: .eventID("redacted-tail"))

        #expect(TimelineTableViewController.readReceiptItemIdentifier(in: [latestVisibleID],
                                                                      isTimelineVisible: true,
                                                                      isTimelineContentVisible: true,
                                                                      isFocussedScrollPending: false,
                                                                      isLive: true,
                                                                      isScrolledToBottom: true,
                                                                      latestVisibleEventID: latestVisibleID,
                                                                      latestFilteredTailItemID: redactedTailID) == redactedTailID)

        #expect(TimelineTableViewController.readReceiptItemIdentifier(in: [],
                                                                      isTimelineVisible: true,
                                                                      isTimelineContentVisible: true,
                                                                      isFocussedScrollPending: false,
                                                                      isLive: true,
                                                                      isScrolledToBottom: true,
                                                                      latestVisibleEventID: nil,
                                                                      latestFilteredTailItemID: redactedTailID) == redactedTailID)

        #expect(TimelineTableViewController.readReceiptItemIdentifier(in: [olderVisibleID],
                                                                      isTimelineVisible: true,
                                                                      isTimelineContentVisible: true,
                                                                      isFocussedScrollPending: false,
                                                                      isLive: true,
                                                                      isScrolledToBottom: false,
                                                                      latestVisibleEventID: latestVisibleID,
                                                                      latestFilteredTailItemID: redactedTailID) == olderVisibleID)

        #expect(TimelineTableViewController.readReceiptItemIdentifier(in: [latestVisibleID],
                                                                      isTimelineVisible: true,
                                                                      isTimelineContentVisible: true,
                                                                      isFocussedScrollPending: false,
                                                                      isLive: false,
                                                                      isScrolledToBottom: true,
                                                                      latestVisibleEventID: latestVisibleID,
                                                                      latestFilteredTailItemID: redactedTailID) == latestVisibleID)
    }

    @Test
    func timelineStateTracksFilteredRedactedTailEventAfterLastVisibleItem() {
        let visibleItem = TextRoomTimelineItem(id: .event(uniqueID: .init("visible-1"), eventOrTransactionID: .eventID("visible-1")),
                                               timestamp: .mock,
                                               isOutgoing: false,
                                               isEditable: false,
                                               canBeRepliedTo: true,
                                               sender: .init(id: "@alice:junchat.yyzs120.cn"),
                                               content: .init(body: "hello"))
        let redactedTail = RedactedRoomTimelineItem(id: .event(uniqueID: .init("redacted-2"), eventOrTransactionID: .eventID("redacted-2")),
                                                    body: "Message removed",
                                                    timestamp: .mock,
                                                    isOutgoing: false,
                                                    isEditable: false,
                                                    canBeRepliedTo: false,
                                                    sender: .init(id: "@alice:junchat.yyzs120.cn"))
        let timelineController = MockTimelineController(timelineItems: [visibleItem, redactedTail])
        let viewModel = TimelineViewModel(roomProxy: JoinedRoomProxyMock(.init(name: "")),
                                          focussedEventID: nil,
                                          timelineController: timelineController,
                                          userSession: UserSessionMock(.init(privacyModeService: PrivacyModeServiceMock())),
                                          mediaPlayerProvider: MediaPlayerProviderMock(),
                                          userIndicatorController: UserIndicatorControllerMock(),
                                          appMediator: AppMediatorMock.default,
                                          appSettings: ServiceLocator.shared.settings,
                                          analyticsService: ServiceLocator.shared.analytics,
                                          emojiProvider: EmojiProvider(appSettings: ServiceLocator.shared.settings),
                                          linkMetadataProvider: LinkMetadataProvider(),
                                          timelineControllerFactory: TimelineControllerFactoryMock(.init()))

        #expect(viewModel.state.timelineState.itemsDictionary.count == 1)
        #expect(viewModel.state.timelineState.latestVisibleEventID == visibleItem.id)
        #expect(viewModel.state.timelineState.latestFilteredTailItemID == redactedTail.id)
    }

    private var itemID: TimelineItemIdentifier {
        .event(uniqueID: .init("visible"), eventOrTransactionID: .eventID("visible"))
    }

    private func makeTimeline(kind: TimelineKind = .live) throws -> TimelineProxyMock {
        let timeline = TimelineProxyMock(.init())
        let provider = try #require(timeline.timelineItemProvider as? TimelineItemProviderMock)
        provider.kind = kind
        provider.underlyingUpdatePublisher = Empty().eraseToAnyPublisher()
        return timeline
    }

    private func makeController(timeline: TimelineProxyMock,
                                room: JoinedRoomProxyMock? = nil,
                                clock: any Clock<Duration> = ContinuousClock()) -> TimelineController {
        let room = room ?? JoinedRoomProxyMock(.init(name: ""))
        room.timeline = timeline
        return TimelineController(roomProxy: room,
                                  timelineProxy: timeline,
                                  initialFocussedEventID: nil,
                                  timelineItemFactory: ReadReceiptTimelineItemFactory(),
                                  mediaProvider: MediaProviderMock(),
                                  appSettings: ServiceLocator.shared.settings,
                                  readReceiptRetryClock: clock)
    }
}

actor ReadReceiptRecorder {
    private(set) var types = [ReceiptType]()
    private(set) var eventIDs = [String]()
    private var readFailures: Int
    private var fullyReadFailures: Int

    init(readFailures: Int = 0, fullyReadFailures: Int = 0) {
        self.readFailures = readFailures
        self.fullyReadFailures = fullyReadFailures
    }

    func send(eventID: String, type: ReceiptType) -> Result<Void, TimelineProxyError> {
        types.append(type)
        eventIDs.append(eventID)
        if type == .fullyRead, fullyReadFailures > 0 {
            fullyReadFailures -= 1
            return .failure(.sdkError(URLError(.notConnectedToInternet)))
        }
        if type != .fullyRead, readFailures > 0 {
            readFailures -= 1
            return .failure(.sdkError(URLError(.notConnectedToInternet)))
        }
        return .success(())
    }

    func recordFailure(eventID: String, type: ReceiptType) -> Result<Void, TimelineProxyError> {
        types.append(type)
        eventIDs.append(eventID)
        return .failure(.sdkError(URLError(.notConnectedToInternet)))
    }
}

private struct ReadReceiptTimelineItemFactory: RoomTimelineItemFactoryProtocol {
    func buildTimelineItem(for eventItemProxy: EventTimelineItemProxy, isDM: Bool) -> RoomTimelineItemProtocol? {
        nil
    }

    func buildTimelineItemReply(_ details: InReplyToDetails) -> TimelineItemReply {
        fatalError("Not used by read receipt tests.")
    }
}

private struct StaticTimelineItemFactory: RoomTimelineItemFactoryProtocol {
    let itemsByEventID: [String: RoomTimelineItemProtocol]

    func buildTimelineItem(for eventItemProxy: EventTimelineItemProxy, isDM: Bool) -> RoomTimelineItemProtocol? {
        guard let eventID = eventItemProxy.id.eventID else { return nil }
        return itemsByEventID[eventID]
    }

    func buildTimelineItemReply(_ details: InReplyToDetails) -> TimelineItemReply {
        fatalError("Not used by read receipt tests.")
    }
}

private actor SendOrderRecorder {
    private(set) var events = [String]()

    func record(_ event: String) {
        events.append(event)
    }
}

private actor RecordingPrivacyModeService: PrivacyModeServiceProtocol {
    private let order: SendOrderRecorder

    init(order: SendOrderRecorder) {
        self.order = order
    }

    func load(roomID: String) async -> Result<Bool, PrivacyModeServiceError> {
        await order.record("privacy:\(roomID)")
        return .success(true)
    }

    func cancelLoadAndWait(roomID: String) async { }

    func toggle(roomID: String) async -> Result<Bool, PrivacyModeServiceError> {
        .success(false)
    }

    func cachedValue(roomID: String) async -> Bool? {
        nil
    }
}
