//
// Copyright 2025 Element Creations Ltd.
// Copyright 2022-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Combine
import Foundation
import IntentsUI
import MatrixRustSDK
import UIKit

class TimelineController: TimelineControllerProtocol {
    private let roomProxy: JoinedRoomProxyProtocol
    private let liveTimelineItemProvider: TimelineItemProviderProtocol
    private let timelineItemFactory: RoomTimelineItemFactoryProtocol
    private let mediaProvider: MediaProviderProtocol
    private let appSettings: AppSettings
    private let privacyModeService: PrivacyModeServiceProtocol?
    private let privacyModeAuthorityTimeout: Duration
    private let readReceiptRetryClock: any Clock<Duration>

    private struct ReadReceiptLane: Hashable {
        let providerGeneration: UInt
        let isPublic: Bool
    }

    private struct ReadReceiptLaneState {
        var generation: UInt = 0
        var activeEventID: String?
        var activeSleepTask: Task<Void, Error>?
        var latestConfirmedEventID: String?
    }

    private var readReceiptLanes = [ReadReceiptLane: ReadReceiptLaneState]()
    
    let callbacks = PassthroughSubject<TimelineControllerCallback, Never>()
    
    private var activeTimeline: TimelineProxyProtocol
    private var activeTimelineItemProvider: TimelineItemProviderProtocol {
        didSet {
            configureActiveTimelineItemProvider()
        }
    }

    private var providerMutationGeneration: UInt = 0
    private(set) var activeProviderGeneration: UInt = 0
    private var isProviderMutationLocked = false
    private var activeProviderLease: TimelineProviderLease?
    private var hasConfiguredActiveTimelineItemProvider = false
    
    private(set) var timelineItems = [RoomTimelineItemProtocol]()
    private(set) var timelineItemsProviderGeneration: UInt = 0
    private(set) var timelineItemsGeneration: UInt = 0
    private(set) var settledTimelineItemsGeneration: UInt = 0

    var isTimelineItemsBuildInProgress: Bool {
        timelineItemsGeneration != settledTimelineItemsGeneration
    }
    
    private(set) var paginationState: TimelinePaginationState = .initial {
        didSet {
            callbacks.send(.paginationState(paginationState))
        }
    }

    var roomID: String {
        roomProxy.id
    }
    
    var timelineKind: TimelineKind {
        activeTimelineItemProvider.kind
    }
    
    init(roomProxy: JoinedRoomProxyProtocol,
         timelineProxy: TimelineProxyProtocol,
         initialFocussedEventID: String?,
         timelineItemFactory: RoomTimelineItemFactoryProtocol,
         mediaProvider: MediaProviderProtocol,
         appSettings: AppSettings,
         privacyModeService: PrivacyModeServiceProtocol? = nil,
         privacyModeAuthorityTimeout: Duration = PrivacyModeSendAuthorityGate.defaultTimeout,
         readReceiptRetryClock: any Clock<Duration> = ContinuousClock()) {
        self.roomProxy = roomProxy
        liveTimelineItemProvider = timelineProxy.timelineItemProvider
        self.timelineItemFactory = timelineItemFactory
        self.mediaProvider = mediaProvider
        self.appSettings = appSettings
        self.privacyModeService = privacyModeService
        self.privacyModeAuthorityTimeout = privacyModeAuthorityTimeout
        self.readReceiptRetryClock = readReceiptRetryClock
        
        activeTimeline = timelineProxy
        activeTimelineItemProvider = liveTimelineItemProvider
        
        guard let initialFocussedEventID else {
            configureActiveTimelineItemProvider()
            return
        }
        
        providerMutationGeneration &+= 1
        let providerMutationToken = TimelineProviderMutationToken(generation: providerMutationGeneration)
        Task {
            paginationState = TimelinePaginationState(backward: .paginating, forward: .paginating)
            
            switch await focusOnEvent(initialFocussedEventID, timelineSize: 100, using: providerMutationToken) {
            case .success:
                break
            case .failure(.providerMutationInvalidated):
                break
            case .failure:
                // Setup the live timeline as a fallback.
                configureActiveTimelineItemProvider()
            }
        }
    }
    
    func providerMutationToken(ensuringProviderIsConfigured: Bool) -> TimelineProviderMutationToken? {
        guard !isProviderMutationLocked else { return nil }
        if ensuringProviderIsConfigured, !hasConfiguredActiveTimelineItemProvider {
            configureActiveTimelineItemProvider()
        }
        providerMutationGeneration &+= 1
        return .init(generation: providerMutationGeneration)
    }

    func isProviderMutationTokenValid(_ token: TimelineProviderMutationToken) -> Bool {
        canMutateProvider(using: token)
    }

    func setProviderMutationLocked(_ isLocked: Bool) {
        guard activeProviderLease == nil else { return }
        guard isProviderMutationLocked != isLocked else { return }
        isProviderMutationLocked = isLocked
        if isLocked {
            providerMutationGeneration &+= 1
        }
    }

    func acquireProviderLease() -> TimelineProviderLease? {
        guard !isProviderMutationLocked,
              timelineItemsProviderGeneration == activeProviderGeneration else { return nil }
        providerMutationGeneration &+= 1
        isProviderMutationLocked = true
        let lease = TimelineProviderLease(mutationGeneration: providerMutationGeneration,
                                          providerGeneration: activeProviderGeneration,
                                          timelineItemsGeneration: timelineItemsGeneration)
        activeProviderLease = lease
        return lease
    }

    func isProviderLeaseValid(_ lease: TimelineProviderLease) -> Bool {
        ownsProviderLease(lease) &&
            lease.timelineItemsGeneration == timelineItemsGeneration &&
            !isTimelineItemsBuildInProgress
    }

    func releaseProviderLease(_ lease: TimelineProviderLease) {
        guard activeProviderLease == lease else { return }
        activeProviderLease = nil
        isProviderMutationLocked = false
    }

    private func ownsProviderLease(_ lease: TimelineProviderLease) -> Bool {
        isProviderMutationLocked &&
            activeProviderLease == lease &&
            lease.providerGeneration == activeProviderGeneration
    }

    func focusOnEvent(_ eventID: String,
                      timelineSize: UInt16,
                      using providerMutationToken: TimelineProviderMutationToken) async -> Result<Void, TimelineControllerError> {
        guard canMutateProvider(using: providerMutationToken) else {
            return .failure(.providerMutationInvalidated)
        }

        let result = await roomProxy.timelineFocusedOnEvent(eventID: eventID, numberOfEvents: timelineSize)
        guard canMutateProvider(using: providerMutationToken) else {
            return .failure(.providerMutationInvalidated)
        }

        switch result {
        case .success(let timeline):
            await timeline.subscribeForUpdates()
            guard canMutateProvider(using: providerMutationToken) else {
                return .failure(.providerMutationInvalidated)
            }
            activeTimeline = timeline
            activeTimelineItemProvider = timeline.timelineItemProvider
            return .success(())
        case .failure(let error):
            if case .eventNotFound = error {
                return .failure(.eventNotFound)
            } else {
                return .failure(.generic)
            }
        }
    }
    
    func focusLive(using providerMutationToken: TimelineProviderMutationToken) -> Bool {
        guard canMutateProvider(using: providerMutationToken) else { return false }
        activeTimeline = roomProxy.timeline
        activeTimelineItemProvider = liveTimelineItemProvider
        return true
    }
    
    func paginateBackwards(requestSize: UInt16) async -> Result<Void, TimelineControllerError> {
        MXLog.info("Started back pagination request")
        switch await activeTimeline.paginateBackwards(requestSize: requestSize) {
        case .success:
            MXLog.info("Finished back pagination request")
            return .success(())
        case .failure(let error):
            MXLog.error("Failed back pagination request with error: \(error)")
            return .failure(.generic)
        }
    }
    
    func paginateForwards(requestSize: UInt16) async -> Result<Void, TimelineControllerError> {
        MXLog.info("Started forward pagination request")
        switch await activeTimeline.paginateForwards(requestSize: requestSize) {
        case .success:
            MXLog.info("Finished forward pagination request")
            return .success(())
        case .failure(let error):
            MXLog.error("Failed forward pagination request with error: \(error)")
            return .failure(.generic)
        }
    }
    
    func sendReadReceipt(for itemID: TimelineItemIdentifier) async {
        guard !Task.isCancelled, let eventID = itemID.eventID else { return }

        let lane = ReadReceiptLane(providerGeneration: activeProviderGeneration,
                                   isPublic: appSettings.sharePresence)
        var laneState = readReceiptLanes[lane] ?? ReadReceiptLaneState()
        if laneState.activeEventID == eventID {
            return
        }
        if let latestConfirmedEventID = laneState.latestConfirmedEventID,
           isEvent(eventID, olderThan: latestConfirmedEventID, inProviderGeneration: lane.providerGeneration) {
            return
        }
        if let activeEventID = laneState.activeEventID,
           isEvent(eventID, olderThan: activeEventID, inProviderGeneration: lane.providerGeneration) {
            return
        }

        // Cancel any superseded older retry on this lane so out-of-order wakeups cannot regress m.read / m.fully_read.
        laneState.activeSleepTask?.cancel()
        laneState.activeSleepTask = nil
        laneState.generation &+= 1
        let generation = laneState.generation
        laneState.activeEventID = eventID
        readReceiptLanes[lane] = laneState

        defer {
            if readReceiptLanes[lane]?.generation == generation {
                readReceiptLanes[lane]?.activeEventID = nil
                readReceiptLanes[lane]?.activeSleepTask = nil
            }
        }

        // Retry only the observed event on its original timeline, even if the user navigates away.
        let timeline = activeTimeline
        let receiptType: MatrixRustSDK.ReceiptType = lane.isPublic ? .read : .readPrivate
        // Advance the unread divider only after the read receipt succeeds, never to the room tip.
        for type in [receiptType, .fullyRead] {
            guard await sendReceiptWithRetries(for: eventID,
                                               type: type,
                                               on: timeline,
                                               lane: lane,
                                               generation: generation) else {
                return
            }
            if type == .fullyRead, readReceiptLanes[lane]?.generation == generation {
                readReceiptLanes[lane]?.latestConfirmedEventID = eventID
            }
        }
    }

    private func sendReceiptWithRetries(for eventID: String,
                                        type: MatrixRustSDK.ReceiptType,
                                        on timeline: TimelineProxyProtocol,
                                        lane: ReadReceiptLane,
                                        generation: UInt) async -> Bool {
        for attempt in 0..<3 {
            guard isCurrentReadReceiptRequest(lane: lane, generation: generation) else { return false }
            if attempt > 0 {
                guard await sleepForReadReceiptRetry(attempt: attempt, lane: lane, generation: generation) else {
                    return false
                }
            }
            guard isCurrentReadReceiptRequest(lane: lane, generation: generation) else { return false }
            if case .success = await timeline.sendReadReceipt(for: eventID, type: type) {
                return isCurrentReadReceiptRequest(lane: lane, generation: generation)
            }
        }
        return false
    }

    private func sleepForReadReceiptRetry(attempt: Int, lane: ReadReceiptLane, generation: UInt) async -> Bool {
        let sleepTask = Task {
            try await readReceiptRetryClock.sleep(for: .seconds(attempt))
        }
        readReceiptLanes[lane]?.activeSleepTask = sleepTask
        defer {
            if readReceiptLanes[lane]?.generation == generation {
                readReceiptLanes[lane]?.activeSleepTask = nil
            }
        }
        do {
            try await withTaskCancellationHandler {
                try await sleepTask.value
            } onCancel: {
                sleepTask.cancel()
            }
            return true
        } catch {
            return false
        }
    }

    private func isCurrentReadReceiptRequest(lane: ReadReceiptLane, generation: UInt) -> Bool {
        !Task.isCancelled && readReceiptLanes[lane]?.generation == generation
    }

    private func isEvent(_ candidateEventID: String, olderThan referenceEventID: String, inProviderGeneration providerGeneration: UInt) -> Bool {
        guard timelineItemsProviderGeneration == providerGeneration,
              let candidateIndex = timelineItems.firstIndex(where: { $0.id.eventID == candidateEventID }),
              let referenceIndex = timelineItems.firstIndex(where: { $0.id.eventID == referenceEventID }) else {
            return false
        }
        return candidateIndex < referenceIndex
    }
    
    func processItemAppearance(_ itemID: TimelineItemIdentifier) async {
        guard let timelineItem = timelineItems.firstUsingStableID(itemID) else {
            return
        }
        
        if let messageTimelineItem = timelineItem as? EventBasedMessageTimelineItemProtocol {
            fetchEventDetails(for: messageTimelineItem,
                              refetchOnError: true,
                              activeTimeline: activeTimeline)
        }
    }
    
    func processItemDisappearance(_ itemID: TimelineItemIdentifier) { }
    
    func toggleReaction(_ reaction: String, to eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID) async {
        MXLog.info("Toggle reaction \(reaction) to \(eventOrTransactionID)")
        
        switch await activeTimeline.toggleReaction(reaction, to: eventOrTransactionID) {
        case .success:
            MXLog.info("Finished toggling reaction")
        case .failure(let error):
            MXLog.error("Failed toggling reaction with error: \(error)")
        }
    }
    
    func edit(_ eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID,
              message: String,
              html: String?,
              intentionalMentions: IntentionalMentions) async {
        MXLog.info("Edit message in \(roomID)")
        MXLog.info("Editing timeline item: \(eventOrTransactionID)")
        
        let messageContent = activeTimeline.buildMessageContentFor(message,
                                                                   html: html,
                                                                   intentionalMentions: intentionalMentions.toRustMentions())
        
        switch await activeTimeline.edit(eventOrTransactionID, newContent: .roomMessage(content: messageContent)) {
        case .success:
            MXLog.info("Finished editing message by event")
        case let .failure(error):
            MXLog.error("Failed editing message by event with error: \(error)")
        }
    }
    
    func editCaption(_ eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID,
                     message: String,
                     html: String?,
                     intentionalMentions: IntentionalMentions) async {
        MXLog.info("Editing timeline item caption: \(eventOrTransactionID) in \(roomID)")
        
        // When formattedCaption is nil, caption will be parsed as markdown and generate the HTML for us.
        let newContent = createCaptionEdit(caption: message,
                                           formattedCaption: html.map { .init(format: .html, body: $0) },
                                           mentions: intentionalMentions.toRustMentions())
        switch await activeTimeline.edit(eventOrTransactionID, newContent: newContent) {
        case .success:
            MXLog.info("Finished editing caption")
        case let .failure(error):
            MXLog.error("Failed editing caption with error: \(error)")
        }
    }
    
    func removeCaption(_ eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID) async {
        // Set a `nil` caption to remove it from the event.
        let newContent = createCaptionEdit(caption: nil, formattedCaption: nil, mentions: nil)
        switch await activeTimeline.edit(eventOrTransactionID, newContent: newContent) {
        case .success:
            MXLog.info("Finished removing caption.")
        case let .failure(error):
            MXLog.error("Failed removing caption with error: \(error)")
        }
    }
    
    func redact(_ eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID) async {
        _ = await redact(eventOrTransactionID, on: activeTimeline)
    }

    func redact(_ eventOrTransactionIDs: [TimelineItemIdentifier.EventOrTransactionID],
                using providerLease: TimelineProviderLease) async -> Result<Void, TimelineControllerError> {
        guard ownsProviderLease(providerLease) else {
            return .failure(.providerMutationInvalidated)
        }
        let timeline = activeTimeline
        var failedCount = 0
        var firstError: TimelineControllerError?

        for eventOrTransactionID in eventOrTransactionIDs {
            guard !Task.isCancelled, ownsProviderLease(providerLease) else {
                return .failure(.providerMutationInvalidated)
            }

            let result = await redact(eventOrTransactionID, on: timeline)
            if case .failure(let error) = result {
                failedCount += 1
                if firstError == nil {
                    firstError = error
                }
            }
        }

        if failedCount > 0 {
            if failedCount < eventOrTransactionIDs.count {
                return .failure(.partialRedactionFailure(failedCount: failedCount, totalCount: eventOrTransactionIDs.count))
            }
            return .failure(firstError ?? .generic)
        }

        return .success(())
    }

    private func redact(_ eventOrTransactionID: TimelineItemIdentifier.EventOrTransactionID,
                        on timeline: TimelineProxyProtocol) async -> Result<Void, TimelineControllerError> {
        MXLog.info("Send redaction in \(roomID)")
        
        switch await timeline.redact(eventOrTransactionID, reason: nil) {
        case .success:
            MXLog.info("Finished redacting message")
            return .success(())
        case .failure(let error):
            MXLog.error("Failed redacting message with error: \(error)")
            return .failure(.timelineProxyError(error))
        }
    }
    
    func pin(eventID: String) async {
        MXLog.info("Pinning event \(eventID) in \(roomID)")
        
        switch await activeTimeline.pin(eventID: eventID) {
        case .success(let value):
            if value {
                MXLog.info("Finished pinning event \(eventID)")
            } else {
                MXLog.error("Failed pinning event \(eventID) because is already pinned")
            }
        case .failure(let error):
            MXLog.error("Failed pinning event \(eventID) with error: \(error)")
        }
    }
    
    func unpin(eventID: String) async {
        MXLog.info("Unpinning event \(eventID) in \(roomID)")
        
        switch await activeTimeline.unpin(eventID: eventID) {
        case .success(let value):
            if value {
                MXLog.info("Finished unpinning event \(eventID)")
            } else {
                MXLog.error("Failed unpinning event \(eventID) because is not pinned")
            }
        case .failure(let error):
            MXLog.error("Failed unpinning event \(eventID) with error: \(error)")
        }
    }
    
    func messageEventContent(for timelineItemID: TimelineItemIdentifier) async -> RoomMessageEventContentWithoutRelation? {
        await activeTimeline.messageEventContent(for: timelineItemID)
    }

    func messageEventContent(for timelineItemID: TimelineItemIdentifier,
                             using providerLease: TimelineProviderLease) async -> RoomMessageEventContentWithoutRelation? {
        guard isProviderLeaseValid(providerLease) else { return nil }
        let timeline = activeTimeline
        let content = await timeline.messageEventContent(for: timelineItemID)
        guard isProviderLeaseValid(providerLease) else { return nil }
        return content
    }
    
    /// Handle this parallel to the timeline items so we're not forced
    /// to bundle the Rust side objects within them
    func debugInfo(for itemID: TimelineItemIdentifier) -> TimelineItemDebugInfo {
        for timelineItemProxy in activeTimelineItemProvider.itemProxies {
            switch timelineItemProxy {
            case .event(let item):
                if item.id == itemID {
                    return item.debugInfo
                }
            default:
                continue
            }
        }
        
        return .init(model: "Unknown item", originalJSON: nil, latestEditJSON: nil)
    }
    
    func sendHandle(for itemID: TimelineItemIdentifier) -> SendHandleProxy? {
        for timelineItemProxy in activeTimelineItemProvider.itemProxies {
            switch timelineItemProxy {
            case .event(let item):
                if item.id == itemID {
                    return item.sendHandle.map { .init(itemID: itemID, underlyingHandle: $0) }
                }
            default:
                continue
            }
        }
        
        return nil
    }
    
    // MARK: - Sending
    
    func sendMessage(_ message: String,
                     html: String?,
                     inReplyToEventID: String?,
                     intentionalMentions: IntentionalMentions) async {
        MXLog.info("Send message in \(roomID)")
        
        switch await activeTimeline.sendMessage(message,
                                                html: html,
                                                inReplyToEventID: inReplyToEventID,
                                                intentionalMentions: intentionalMentions) {
        case .success:
            MXLog.info("Finished sending message")
            await donateSendMessageIntent()
        case .failure(let error):
            MXLog.error("Failed sending message with error: \(error)")
        }
    }
    
    func sendAudio(url: URL,
                   audioInfo: MatrixRustSDK.AudioInfo,
                   caption: String?,
                   requestHandle: @MainActor (SendAttachmentJoinHandleProtocol) -> Void) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendAudio(url: url,
                                              audioInfo: audioInfo,
                                              caption: caption,
                                              requestHandle: requestHandle).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendFile(url: URL,
                  fileInfo: MatrixRustSDK.FileInfo,
                  caption: String?,
                  requestHandle: @MainActor (SendAttachmentJoinHandleProtocol) -> Void) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendFile(url: url,
                                             fileInfo: fileInfo,
                                             caption: caption,
                                             requestHandle: requestHandle).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendImage(url: URL,
                   thumbnailURL: URL,
                   imageInfo: MatrixRustSDK.ImageInfo,
                   caption: String?,
                   requestHandle: @MainActor (SendAttachmentJoinHandleProtocol) -> Void) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendImage(url: url,
                                              thumbnailURL: thumbnailURL,
                                              imageInfo: imageInfo,
                                              caption: caption,
                                              requestHandle: requestHandle).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendVideo(url: URL,
                   thumbnailURL: URL,
                   videoInfo: MatrixRustSDK.VideoInfo,
                   caption: String?,
                   requestHandle: @MainActor (SendAttachmentJoinHandleProtocol) -> Void) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendVideo(url: url,
                                              thumbnailURL: thumbnailURL,
                                              videoInfo: videoInfo,
                                              caption: caption,
                                              requestHandle: requestHandle).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendLocation(body: String,
                      geoURI: GeoURI,
                      description: String?,
                      zoomLevel: UInt8?,
                      assetType: AssetType?) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendLocation(body: body, geoURI: geoURI, description: description, zoomLevel: zoomLevel, assetType: assetType).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendVoiceMessage(url: URL,
                          audioInfo: MatrixRustSDK.AudioInfo,
                          waveform: [Float],
                          requestHandle: @MainActor (SendAttachmentJoinHandleProtocol) -> Void) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.sendVoiceMessage(url: url,
                                                     audioInfo: audioInfo,
                                                     waveform: waveform, requestHandle: requestHandle).mapError(TimelineControllerError.timelineProxyError)
    }
    
    // MARK: - Polls
    
    func createPoll(question: String, answers: [String], pollKind: Poll.Kind) async -> Result<Void, TimelineControllerError> {
        guard await ensurePrivacyModeAuthorityBeforeSend() else { return .failure(.generic) }
        return await activeTimeline.createPoll(question: question, answers: answers, pollKind: pollKind).mapError(TimelineControllerError.timelineProxyError)
    }

    private func ensurePrivacyModeAuthorityBeforeSend() async -> Bool {
        guard let privacyModeService else { return true }
        return await PrivacyModeSendAuthorityGate.resolve(privacyModeService: privacyModeService,
                                                          roomID: roomID,
                                                          authorityTimeout: privacyModeAuthorityTimeout) != nil
    }
    
    func editPoll(original eventID: String, question: String, answers: [String], pollKind: Poll.Kind) async -> Result<Void, TimelineControllerError> {
        await activeTimeline.editPoll(original: eventID, question: question, answers: answers, pollKind: pollKind).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func sendPollResponse(pollStartID: String, answers: [String]) async -> Result<Void, TimelineControllerError> {
        await activeTimeline.sendPollResponse(pollStartID: pollStartID, answers: answers).mapError(TimelineControllerError.timelineProxyError)
    }
    
    func endPoll(pollStartID: String, text: String) async -> Result<Void, TimelineControllerError> {
        await activeTimeline.endPoll(pollStartID: pollStartID, text: text).mapError(TimelineControllerError.timelineProxyError)
    }
    
    // MARK: - Private

    private func canMutateProvider(using token: TimelineProviderMutationToken) -> Bool {
        !isProviderMutationLocked && token.generation == providerMutationGeneration
    }

    /// The cancellable used to update the timeline items.
    private var updateTimelineItemsCancellable: AnyCancellable?
    /// The controller is switching the `activeTimelineItemProvider`.
    private var isSwitchingTimelines = false
    
    /// Configures the controller to listen to `activeTimeline` for events.
    /// - Parameter clearExistingItems: Whether or not to clear any existing items before loading the timeline's contents.
    private func configureActiveTimelineItemProvider() {
        updateTimelineItemsCancellable = nil
        hasConfiguredActiveTimelineItemProvider = true
        activeProviderGeneration &+= 1
        let providerGeneration = activeProviderGeneration
        let timeline = activeTimeline
        let timelineItemProvider = activeTimelineItemProvider
        
        isSwitchingTimelines = true
        
        // Inform the world that the initial items are loading from the store
        paginationState = TimelinePaginationState(backward: .paginating, forward: .paginating)
        callbacks.send(.isLive(timelineItemProvider.kind == .live))
        
        let contentSizeChangePublisher = NotificationCenter.default.publisher(for: UIContentSizeCategory.didChangeNotification)
        let timelineUpdates = timelineItemProvider.updatePublisher.merge(with: contentSizeChangePublisher.map { _ in
            (timelineItemProvider.itemProxies, timelineItemProvider.paginationState)
        })
        
        updateTimelineItemsCancellable = Task { [weak self] in
            for await (items, paginationState) in timelineUpdates.values {
                await self?.updateTimelineItems(itemProxies: items,
                                                paginationState: paginationState,
                                                timeline: timeline,
                                                providerGeneration: providerGeneration)
            }
        }.asCancellable()
    }
    
    private func updateTimelineItems(itemProxies: [TimelineItemProxy],
                                     paginationState: TimelinePaginationState,
                                     timeline: TimelineProxyProtocol,
                                     providerGeneration: UInt) async {
        guard providerGeneration == activeProviderGeneration else { return }
        timelineItemsGeneration &+= 1
        let timelineItemsBuildGeneration = timelineItemsGeneration
        let isNewTimeline = isSwitchingTimelines
        isSwitchingTimelines = false
        
        let isDM = roomProxy.isDirectOneToOneRoom
        let displayName = roomProxy.infoPublisher.value.displayName
        let hasPredecessor = roomProxy.predecessorRoom != nil
        
        var newTimelineItems = await Task.detached { [timelineItemFactory] in
            var newTimelineItems = [RoomTimelineItemProtocol]()
            
            let collapsibleChunks = itemProxies.groupBy { $0.isItemCollapsible }
            
            for (index, collapsibleChunk) in collapsibleChunks.enumerated() {
                let isLastItem = index == collapsibleChunks.indices.last
                
                let items = collapsibleChunk.compactMap { itemProxy in
                    self.buildTimelineItem(for: itemProxy,
                                           isDM: isDM,
                                           hasPredecessor: hasPredecessor,
                                           roomDisplayName: displayName,
                                           timelineItemFactory: timelineItemFactory,
                                           activeTimeline: timeline)
                }
                
                if items.isEmpty {
                    continue
                }
                
                if items.count == 1, let timelineItem = items.first {
                    // Don't show the read marker if it's the last item in the timeline
                    // https://github.com/matrix-org/matrix-rust-sdk/issues/1546
                    guard !(timelineItem is ReadMarkerRoomTimelineItem && isLastItem) else {
                        continue
                    }
                    
                    newTimelineItems.append(timelineItem)
                } else {
                    newTimelineItems.append(CollapsibleTimelineItem(items: items))
                }
            }
            
            return newTimelineItems
        }.value

        guard providerGeneration == activeProviderGeneration,
              timelineItemsBuildGeneration == timelineItemsGeneration else { return }
        
        // Check if we need to add anything to the top of the timeline.
        switch paginationState.backward {
        case .paginating:
            newTimelineItems.insert(PaginationIndicatorRoomTimelineItem(position: .start), at: 0)
        case .idle, .endReached:
            break
        }
        
        switch paginationState.forward {
        case .paginating:
            newTimelineItems.insert(PaginationIndicatorRoomTimelineItem(position: .end), at: newTimelineItems.count)
        case .idle, .endReached:
            break
        }
        
        timelineItems = newTimelineItems
        timelineItemsProviderGeneration = providerGeneration
        settledTimelineItemsGeneration = timelineItemsBuildGeneration

        callbacks.send(.updatedTimelineItems(timelineItems: newTimelineItems,
                                             isSwitchingTimelines: isNewTimeline,
                                             providerGeneration: providerGeneration,
                                             timelineItemsGeneration: timelineItemsBuildGeneration))
        guard providerGeneration == activeProviderGeneration else { return }
        self.paginationState = paginationState
    }
    
    private nonisolated func buildTimelineItem(for itemProxy: TimelineItemProxy,
                                               isDM: Bool,
                                               hasPredecessor: Bool,
                                               roomDisplayName: String?,
                                               timelineItemFactory: RoomTimelineItemFactoryProtocol,
                                               activeTimeline: TimelineProxyProtocol) -> RoomTimelineItemProtocol? {
        switch itemProxy {
        case .event(let eventTimelineItem):
            let timelineItem = timelineItemFactory.buildTimelineItem(for: eventTimelineItem, isDM: isDM)
            
            if let messageTimelineItem = timelineItem as? EventBasedMessageTimelineItemProtocol {
                // Avoid fetching this over and over again as it changes states if it keeps failing to load
                // Errors will be handled again on appearance
                fetchEventDetails(for: messageTimelineItem,
                                  refetchOnError: false,
                                  activeTimeline: activeTimeline)
            }
            
            return timelineItem
        case .virtual(let virtualItem, let uniqueID):
            switch virtualItem {
            case .dateDivider(let timestamp):
                let date = Date(timeIntervalSince1970: TimeInterval(timestamp / 1000))
                return SeparatorRoomTimelineItem(id: .virtual(uniqueID: uniqueID), timestamp: date)
            case .readMarker:
                return ReadMarkerRoomTimelineItem(id: .virtual(uniqueID: uniqueID))
            case .timelineStart:
                // We always display the timeline start item, if there is a predecessor room.
                guard !hasPredecessor else {
                    return TimelineStartRoomTimelineItem(name: roomDisplayName)
                }
                // If not we only display the timeline start item if this is not a DM.
                return isDM ? nil : TimelineStartRoomTimelineItem(name: roomDisplayName)
            }
        case .unknown:
            return nil
        }
    }
    
    private nonisolated func fetchEventDetails(for timelineItem: EventBasedMessageTimelineItemProtocol,
                                               refetchOnError: Bool,
                                               activeTimeline: TimelineProxyProtocol) {
        guard let eventID = timelineItem.id.eventID else {
            return
        }

        switch timelineItem.properties.replyDetails {
        case .notLoaded:
            activeTimeline.fetchDetails(for: eventID)
        case .error:
            if refetchOnError {
                activeTimeline.fetchDetails(for: eventID)
            }
        default:
            break
        }
    }
    
    func eventTimestamp(for itemID: TimelineItemIdentifier) -> Date? {
        for itemProxy in activeTimelineItemProvider.itemProxies {
            switch itemProxy {
            case .event(let eventTimelineItemProxy):
                if eventTimelineItemProxy.id == itemID {
                    return eventTimelineItemProxy.timestamp
                }
            case .virtual:
                break
            case .unknown:
                break
            }
        }
        return nil
    }
    
    private func donateSendMessageIntent() async {
        guard let displayName = roomProxy.details.name ?? roomProxy.details.canonicalAlias, !displayName.isEmpty else {
            MXLog.error("Failed donating send message intent, room missing name or alias.")
            return
        }
        
        let groupName = INSpeakableString(spokenPhrase: displayName)
        
        let sendMessageIntent = INSendMessageIntent(recipients: nil,
                                                    outgoingMessageType: .outgoingMessageText,
                                                    content: nil,
                                                    speakableGroupName: groupName,
                                                    conversationIdentifier: roomProxy.id,
                                                    serviceName: nil,
                                                    sender: nil,
                                                    attachments: nil)
        
        let avatarURL: URL? = switch roomProxy.details.avatar {
        case .room(_, _, let avatarURL),
             .space(_, _, let avatarURL):
            avatarURL
        case .heroes(let userProfiles):
            userProfiles.first?.avatarURL
        case .tombstoned:
            nil
        }
        
        func addPlacehoder() {
            if let imageData = Avatars.generatePlaceholderAvatarImageData(name: displayName, id: roomProxy.id, size: .init(width: 100, height: 100)) {
                sendMessageIntent.setImage(INImage(imageData: imageData), forParameterNamed: \.speakableGroupName)
            }
        }
        
        if let avatarURL, let mediaSource = try? MediaSourceProxy(url: avatarURL, mimeType: nil) {
            if case let .success(avatarData) = await mediaProvider.loadThumbnailForSource(source: mediaSource, size: .init(width: 100, height: 100)) {
                sendMessageIntent.setImage(INImage(imageData: avatarData), forParameterNamed: \.speakableGroupName)
            } else {
                addPlacehoder()
            }
        } else {
            addPlacehoder()
        }
        
        let interaction = INInteraction(intent: sendMessageIntent, response: nil)
        
        do {
            try await interaction.donate()
        } catch {
            MXLog.error("Failed donating send message intent with error: \(error)")
        }
    }
}

private extension TimelineItemProxy {
    var isItemCollapsible: Bool {
        if case let .event(eventItem) = self {
            switch eventItem.content {
            case .profileChange, .roomMembership, .state:
                return true
            default:
                return false
            }
        }
        
        return false
    }
}
