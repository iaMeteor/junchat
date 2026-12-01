//
// Copyright 2025 Element Creations Ltd.
// Copyright 2024-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import AVFoundation
import CallKit
import Combine
import Foundation
import MatrixRustSDK
import PushKit
import UIKit

/// Keep this class testable
struct TimeProvider {
    var clock: any Clock<Duration>
    var now: () -> Date
}

protocol CXCallControllerProtocol {
    func request(_ transaction: CXTransaction) async throws
    func request(_ transaction: CXTransaction, completion: @escaping @Sendable (Error?) -> Void)
}

extension CXCallController: CXCallControllerProtocol { }

#if targetEnvironment(simulator)
private let ignoresCallKitEndActionsByDefault = true
#else
private let ignoresCallKitEndActionsByDefault = false
#endif

@MainActor
class ElementCallService: NSObject, ElementCallServiceProtocol, @preconcurrency PKPushRegistryDelegate, @preconcurrency CXProviderDelegate {
    private struct CallID: Equatable {
        let callKitID: UUID
        let roomID: String
        let rtcNotificationID: String?
        let isVoiceCall: Bool

        var incomingCallIdentity: ElementCallIncomingCallIdentity {
            .init(callKitID: callKitID, roomID: roomID, isVoiceCall: isVoiceCall)
        }
    }

    private struct IncomingCallIdentity: Equatable {
        let callID: CallID
        let generation: UUID
    }

    private struct IncomingPushDetails {
        let roomID: String
        let rtcNotificationID: String
        let roomDisplayName: String?
        let isVoiceCall: Bool
        let ringDuration: Duration
    }

    private struct CallProviderAudioSessionDeactivationWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let timeoutTask: Task<Void, Never>
    }

    private struct ApplicationActiveWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
        let observer: NSObjectProtocol
        let timeoutTask: Task<Void, Never>
    }

    static let lockscreenUnlockTimeout: Duration = .seconds(60)

    private let pushRegistry: PKPushRegistry
    private let callController: any CXCallControllerProtocol
    private var callProvider: CXProviderProtocol
    private let timeProvider: TimeProvider
    private let ignoresCallKitEndActions: Bool
    private let fulfillCallKitAction: @MainActor (CXAction) -> Void
    private let applicationStateProvider: @MainActor () -> UIApplication.State
    private let notificationCenter: NotificationCenter

    private weak var clientProxy: ClientProxyProtocol? {
        didSet {
            // There's a race condition where a call starts when the app has been killed and the
            // observation set in `incomingCallID` occurs *before* the user session is restored.
            // So observe when the client proxy is set to fix this (the method guards for the call).
            restartIncomingCallObservation()
        }
    }

    private var incomingCallRoomInfoCancellable: AnyCancellable?
    private var incomingCallObservationTask: Task<Void, Never>?
    private var incomingCallObservationRequestID = UUID()
    private var incomingCallGeneration = UUID()
    private var reportedIncomingCallKitIDs = Set<UUID>()
    private var callRingtoneCancellable: AnyCancellable?
    private var pendingRingtoneSoundName: String?
    private var ringtoneUpdateTask: Task<Void, Never>?
    private var acceptedIncomingCallID: CallID? {
        didSet { schedulePendingRingtoneUpdate() }
    }

    private var incomingCallID: CallID? {
        didSet {
            if let oldValue,
               let incomingCallID,
               oldValue.callKitID != incomingCallID.callKitID,
               reportedIncomingCallKitIDs.remove(oldValue.callKitID) != nil {
                callProvider.reportCall(with: oldValue.callKitID, endedAt: nil, reason: .remoteEnded)
            }
            if let oldValue,
               oldValue.callKitID != incomingCallID?.callKitID,
               oldValue.callKitID != acceptedIncomingCallID?.callKitID,
               oldValue.callKitID != ongoingCallID?.callKitID {
                endCallKitCall(oldValue.callKitID)
            }

            incomingCallGeneration = UUID()
            endUnansweredCallTask?.cancel()
            endUnansweredCallTask = nil
            cancelAnswerCallHandoff()
            MXLog.info("[JunchatCall] incomingCallID changed present=\(incomingCallID != nil) voice=\(incomingCallID?.isVoiceCall.description ?? "nil")")
            incomingCallRoomIDSubject.send(incomingCallID?.roomID)
            incomingCallIdentitySubject.send(incomingCallID?.incomingCallIdentity)
            restartIncomingCallObservation()
            schedulePendingRingtoneUpdate()
        }
    }

    private var endUnansweredCallTask: Task<Void, Never>?
    private var answerCallTask: Task<Void, Never>?
    private var answerCallHandoffIdentity: IncomingCallIdentity?
    private var applicationActiveWaiter: ApplicationActiveWaiter?
    private var callProviderAudioSessionDeactivationGeneration = UUID()
    private var callProviderAudioSessionDeactivationWaiter: CallProviderAudioSessionDeactivationWaiter?
    private var activeCallKitIDs = Set<UUID>() {
        didSet { schedulePendingRingtoneUpdate() }
    }

    private var locallyEndingCallKitIDs = Set<UUID>() {
        didSet { schedulePendingRingtoneUpdate() }
    }

    private var latestCallSessionGeneration: ElementCallSessionGeneration?
    private var ongoingCallSessionGeneration: ElementCallSessionGeneration?

    private var ongoingCallID: CallID? {
        didSet {
            MXLog.info("[JunchatCall] ongoingCallID changed present=\(ongoingCallID != nil) voice=\(ongoingCallID?.isVoiceCall.description ?? "nil")")
            ongoingCallRoomIDSubject.send(ongoingCallID?.roomID)
            schedulePendingRingtoneUpdate()
        }
    }

    let ongoingCallRoomIDSubject = CurrentValueSubject<String?, Never>(nil)
    var ongoingCallRoomIDPublisher: CurrentValuePublisher<String?, Never> {
        ongoingCallRoomIDSubject.asCurrentValuePublisher()
    }

    let incomingCallRoomIDSubject = CurrentValueSubject<String?, Never>(nil)
    var incomingCallRoomIDPublisher: CurrentValuePublisher<String?, Never> {
        incomingCallRoomIDSubject.asCurrentValuePublisher()
    }

    let incomingCallIdentitySubject = CurrentValueSubject<ElementCallIncomingCallIdentity?, Never>(nil)
    var incomingCallIdentityPublisher: CurrentValuePublisher<ElementCallIncomingCallIdentity?, Never> {
        incomingCallIdentitySubject.asCurrentValuePublisher()
    }

    var acceptedIncomingCallIdentity: ElementCallIncomingCallIdentity? {
        acceptedIncomingCallID?.incomingCallIdentity
    }

    var hasPendingAnswerCallHandoff: Bool {
        answerCallHandoffIdentity != nil ||
            answerCallTask != nil ||
            applicationActiveWaiter != nil ||
            callProviderAudioSessionDeactivationWaiter != nil
    }

    var isWaitingForApplicationActive: Bool {
        applicationActiveWaiter != nil
    }

    private let actionsSubject: PassthroughSubject<ElementCallServiceAction, Never> = .init()
    var actions: AnyPublisher<ElementCallServiceAction, Never> {
        actionsSubject.eraseToAnyPublisher()
    }

    private var declineListenerHandle: TaskHandle?

    init(callProvider: CXProviderProtocol? = nil,
         callController: (any CXCallControllerProtocol)? = nil,
         timeProvider: TimeProvider? = nil,
         appSettings: AppSettings? = nil,
         ignoresCallKitEndActions: Bool = ignoresCallKitEndActionsByDefault,
         fulfillCallKitAction: @escaping @MainActor (CXAction) -> Void = { $0.fulfill() },
         applicationStateProvider: @escaping @MainActor () -> UIApplication.State = { UIApplication.shared.applicationState },
         notificationCenter: NotificationCenter = .default) {
        pushRegistry = PKPushRegistry(queue: nil)

        self.timeProvider = timeProvider ?? TimeProvider(clock: ContinuousClock(), now: Date.init)
        self.callController = callController ?? CXCallController()
        self.ignoresCallKitEndActions = ignoresCallKitEndActions
        self.fulfillCallKitAction = fulfillCallKitAction
        self.applicationStateProvider = applicationStateProvider
        self.notificationCenter = notificationCenter

        if let callProvider {
            self.callProvider = callProvider
        } else {
            self.callProvider = CXProvider(configuration: Self.makeProviderConfiguration(ringtoneSoundName: appSettings?.callRingtoneSoundName ?? JunchatCallRingtone.classic.rawValue))
        }

        super.init()

        pushRegistry.delegate = self
        pushRegistry.desiredPushTypes = [.voIP]

        self.callProvider.setDelegate(self, queue: nil)

        callRingtoneCancellable = appSettings?.$callRingtoneSoundName
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] ringtoneSoundName in
                self?.updateCallProvider(ringtoneSoundName: ringtoneSoundName)
            }
    }

    static func makeProviderConfiguration(ringtoneSoundName: String) -> CXProviderConfiguration {
        let configuration = CXProviderConfiguration()
        configuration.supportsVideo = true
        configuration.includesCallsInRecents = true
        configuration.ringtoneSound = JunchatCallRingtone.ringtone(for: ringtoneSoundName).soundName

        if let callKitIcon = UIImage(named: "images/app-logo") {
            configuration.iconTemplateImageData = callKitIcon.pngData()
        }

        // https://stackoverflow.com/a/46077628/730924
        configuration.supportedHandleTypes = [.generic]

        return configuration
    }

    func setClientProxy(_ clientProxy: any ClientProxyProtocol) {
        self.clientProxy = clientProxy
    }

    func registerCallSession(generation: ElementCallSessionGeneration) {
        latestCallSessionGeneration = generation
    }

    func setupCallSession(roomID: String,
                          roomDisplayName: String,
                          isVoiceCall: Bool = false,
                          incomingCallIdentity: ElementCallIncomingCallIdentity?,
                          generation: ElementCallSessionGeneration) async {
        guard latestCallSessionGeneration == generation else {
            MXLog.info("[JunchatCall] ignoring superseded call session setup")
            return
        }

        let callID: CallID
        if let incomingCallIdentity {
            guard let acceptedIncomingCallID,
                  acceptedIncomingCallID.incomingCallIdentity == incomingCallIdentity,
                  acceptedIncomingCallID.roomID == roomID else {
                MXLog.info("[JunchatCall] ignoring setup for a superseded accepted call")
                return
            }
            callID = acceptedIncomingCallID
        } else {
            callID = CallID(callKitID: UUID(), roomID: roomID, rtcNotificationID: nil, isVoiceCall: isVoiceCall)
        }

        MXLog.info("[JunchatCall] setupCallSession accepted=\(incomingCallIdentity != nil) hasOngoing=\(ongoingCallID != nil)")

        // Drop any ongoing calls when starting a new one
        if ongoingCallID != nil {
            ongoingCallSessionGeneration = nil
            tearDownOngoingCallSession(sendEndCallAction: true)
        }

        if incomingCallIdentity != nil {
            acceptedIncomingCallID = nil
        }
        guard latestCallSessionGeneration == generation else {
            return
        }
        ongoingCallSessionGeneration = generation
        ongoingCallID = callID

        // An active CallKit session owns media in the app process. Element Call captures media in
        // WebKit's process, so keeping CallKit active prevents the remote participant hearing us.
        // Incoming calls use CallKit only until answer; outgoing web calls must not start one.
        _ = roomDisplayName
    }

    func tearDownCallSession() {
        latestCallSessionGeneration = nil
        ongoingCallSessionGeneration = nil
        tearDownCallSession(sendEndCallAction: true)
    }

    func tearDownCallSession(generation: ElementCallSessionGeneration) {
        if latestCallSessionGeneration == generation {
            latestCallSessionGeneration = nil
            ongoingCallSessionGeneration = nil
            tearDownCallSession(sendEndCallAction: true)
            return
        }

        guard ongoingCallSessionGeneration == generation else {
            return
        }

        ongoingCallSessionGeneration = nil
        tearDownOngoingCallSession(sendEndCallAction: true)
    }

    func acceptIncomingCall(roomID: String,
                            isVoiceCall: Bool,
                            incomingCallIdentity: ElementCallIncomingCallIdentity?) async -> ElementCallIncomingCallIdentity? {
        guard let incomingCallIdentity else {
            guard incomingCallID == nil else {
                MXLog.info("[JunchatCall] refusing foreground accept while a push-backed call is tracked")
                return nil
            }

            MXLog.info("[JunchatCall] accepting foreground synced call voice=\(isVoiceCall)")
            let acceptedCallID = CallID(callKitID: UUID(), roomID: roomID, rtcNotificationID: nil, isVoiceCall: isVoiceCall)
            acceptedIncomingCallID = acceptedCallID
            return acceptedCallID.incomingCallIdentity
        }

        guard let trackedIncomingCallIdentity = currentIncomingCallIdentity,
              trackedIncomingCallIdentity.callID.incomingCallIdentity == incomingCallIdentity,
              trackedIncomingCallIdentity.callID.roomID == roomID else {
            MXLog.info("Incoming call identity does not match accept request")
            return nil
        }

        guard answerCallHandoffIdentity != trackedIncomingCallIdentity else {
            MXLog.info("Ignoring in-app accept while the matching CallKit answer is in progress")
            return nil
        }

        let incomingCallID = trackedIncomingCallIdentity.callID
        endUnansweredCallTask?.cancel()
        endUnansweredCallTask = nil
        declineListenerHandle?.cancel()
        declineListenerHandle = nil
        acceptedIncomingCallID = incomingCallID
        MXLog.info("[JunchatCall] acceptIncomingCall releasing CallKit media ownership")
        reportedIncomingCallKitIDs.remove(incomingCallID.callKitID)
        activeCallKitIDs.remove(incomingCallID.callKitID)
        callProvider.reportCall(with: incomingCallID.callKitID, endedAt: nil, reason: .remoteEnded)
        clearIncomingCall(ifMatches: trackedIncomingCallIdentity)
        return incomingCallID.incomingCallIdentity
    }

    func declineIncomingCall(roomID: String) async {
        guard let incomingCallIdentity = currentIncomingCallIdentity else {
            MXLog.info("No incoming call to decline.")
            return
        }

        let incomingCallID = incomingCallIdentity.callID
        guard incomingCallID.roomID == roomID else {
            MXLog.info("Incoming call room does not match decline request")
            return
        }

        await sendDeclineCallEvent(incomingCallID)
        reportEndedCall(incomingCallIdentity: incomingCallIdentity, reason: .declinedElsewhere)
    }

    func declineIncomingCall(incomingCallIdentity: ElementCallIncomingCallIdentity) async {
        guard let trackedIncomingCallIdentity = currentIncomingCallIdentity,
              trackedIncomingCallIdentity.callID.incomingCallIdentity == incomingCallIdentity else {
            MXLog.info("Incoming call identity does not match decline request")
            return
        }

        await sendDeclineCallEvent(trackedIncomingCallIdentity.callID)
        reportEndedCall(incomingCallIdentity: trackedIncomingCallIdentity, reason: .declinedElsewhere)
    }

    func clearAcceptedIncomingCall(incomingCallIdentity: ElementCallIncomingCallIdentity) {
        guard let acceptedIncomingCallID,
              acceptedIncomingCallID.incomingCallIdentity == incomingCallIdentity else { return }
        self.acceptedIncomingCallID = nil
        guard ongoingCallID?.callKitID != acceptedIncomingCallID.callKitID else { return }
        endCallKitCall(acceptedIncomingCallID.callKitID)
    }

    func setAudioEnabled(_ enabled: Bool, roomID: String) {
        guard let ongoingCallID else {
            MXLog.error("Failed toggling call microphone, no calls running")
            return
        }

        guard ongoingCallID.roomID == roomID else {
            MXLog.error("Failed toggling call microphone, rooms don't match")
            return
        }

        guard activeCallKitIDs.contains(ongoingCallID.callKitID) else { return }

        let transaction = CXTransaction(action: CXSetMutedCallAction(call: ongoingCallID.callKitID, muted: !enabled))
        callController.request(transaction) { error in
            if let error {
                MXLog.error("Failed toggling call microphone: \(CallDiagnostics.errorSummary(error))")
            }
        }
    }

    // MARK: - PKPushRegistryDelegate

    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) { }

    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        guard let details = incomingPushDetails(from: payload) else {
            reportIgnoredIncomingPush(reason: .failed, completion: completion)
            return
        }

        guard ongoingCallID?.roomID != details.roomID else {
            MXLog.warning("Call already ongoing, ignoring incoming push")
            reportIgnoredIncomingPush(reason: .answeredElsewhere, completion: completion)
            return
        }

        if let existingIncomingCallID = incomingCallID,
           existingIncomingCallID.roomID == details.roomID,
           existingIncomingCallID.rtcNotificationID == details.rtcNotificationID {
            MXLog.warning("Duplicate incoming push for active ringing call, ignoring incoming push")
            reportIgnoredIncomingPush(reason: .answeredElsewhere, completion: completion)
            return
        }

        let callID = CallID(callKitID: UUID(),
                            roomID: details.roomID,
                            rtcNotificationID: details.rtcNotificationID,
                            isVoiceCall: details.isVoiceCall)
        if let acceptedIncomingCallID,
           ongoingCallID?.callKitID != acceptedIncomingCallID.callKitID {
            endCallKitCall(acceptedIncomingCallID.callKitID)
        }
        acceptedIncomingCallID = nil
        incomingCallID = callID
        guard let incomingCallIdentity = currentIncomingCallIdentity else {
            reportIgnoredIncomingPush(reason: .failed, completion: completion)
            return
        }

        let update = CXCallUpdate()
        // Work Around: Always set video to true! https://github.com/element-hq/element-x-ios/issues/5335
        // If not for audio call the app will not be put to foreground and the webview won't be able to handle the call...
        // Consequence: The call will be presented to the user as a video call in CallKit UI,
        // but once Element Call is launched it will correctly route to a voice-only call.
        update.hasVideo = true
        update.localizedCallerName = details.roomDisplayName
        // https://stackoverflow.com/a/41230020/730924
        update.remoteHandle = .init(type: .generic, value: details.roomID)

        endUnansweredCallTask = Task { [weak self] in
            try? await self?.timeProvider.clock.sleep(for: details.ringDuration)

            guard let self, !Task.isCancelled else {
                return
            }

            reportEndedCall(incomingCallIdentity: incomingCallIdentity, reason: .unanswered)
        }

        callProvider.reportNewIncomingCall(with: callID.callKitID, update: update) { [weak self] error in
            completion()
            Task { @MainActor [weak self] in
                guard let self else {
                    return
                }

                guard isCurrentIncomingCall(incomingCallIdentity) else {
                    if error == nil {
                        callProvider.reportCall(with: callID.callKitID, endedAt: nil, reason: .remoteEnded)
                    }
                    return
                }

                if let error {
                    MXLog.error("Failed reporting new incoming call: \(CallDiagnostics.errorSummary(error))")
                    reportedIncomingCallKitIDs.remove(callID.callKitID)
                    clearIncomingCall(ifMatches: incomingCallIdentity)
                    return
                }

                reportedIncomingCallKitIDs.insert(callID.callKitID)
                actionsSubject.send(.receivedIncomingCallRequest)
            }
        }
    }

    // MARK: - CXProviderDelegate

    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MXLog.info("Call provider did activate audio session")
    }

    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MXLog.info("Call provider did deactivate audio session")
        callProviderAudioSessionDeactivationGeneration = UUID()
        resumeCallProviderAudioSessionDeactivationWaiter(result: true)
    }

    func providerDidReset(_ provider: CXProvider) {
        MXLog.info("Call provider did reset")
        let incomingCallIdentity = currentIncomingCallIdentity
        cancelAnswerCallHandoff()
        activeCallKitIDs.removeAll()
        locallyEndingCallKitIDs.removeAll()

        if let ongoingCallID {
            actionsSubject.send(.endCall(roomID: ongoingCallID.roomID))
            latestCallSessionGeneration = nil
            ongoingCallSessionGeneration = nil
            self.ongoingCallID = nil
        }

        guard let incomingCallIdentity else { return }
        reportedIncomingCallKitIDs.remove(incomingCallIdentity.callID.callKitID)
        clearIncomingCall(ifMatches: incomingCallIdentity)
    }

    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard let ongoingCallID, ongoingCallID.callKitID == action.callUUID else {
            MXLog.warning("Ignoring CallKit start for a superseded call")
            fulfillCallKitAction(action)
            return
        }

        fulfillCallKitAction(action)
        markOutgoingCallKitCallActive(ongoingCallID.callKitID)
    }

    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard let incomingCallIdentity = currentIncomingCallIdentity,
              incomingCallIdentity.callID.callKitID == action.callUUID else {
            MXLog.warning("Ignoring CallKit answer for a superseded call")
            fulfillCallKitAction(action)
            return
        }

        endUnansweredCallTask?.cancel()
        endUnansweredCallTask = nil

        let incomingCallID = incomingCallIdentity.callID
        MXLog.info("[JunchatCall] CallKit answer voice=\(incomingCallID.isVoiceCall)")
        fulfillCallKitAction(action)

        guard answerCallHandoffIdentity != incomingCallIdentity else {
            MXLog.info("Ignoring duplicate CallKit answer while its handoff is in progress")
            return
        }

        cancelAnswerCallHandoff()
        answerCallHandoffIdentity = incomingCallIdentity
        activeCallKitIDs.insert(incomingCallID.callKitID)
        reportedIncomingCallKitIDs.remove(incomingCallID.callKitID)
        answerCallTask = Task { @MainActor [weak self] in
            try? await self?.timeProvider.clock.sleep(for: .seconds(1))

            guard let self,
                  !Task.isCancelled,
                  answerCallHandoffIdentity == incomingCallIdentity,
                  isCurrentIncomingCall(incomingCallIdentity) else {
                return
            }

            let didBecomeActive = await waitForApplicationToBecomeActive()
            guard !Task.isCancelled,
                  answerCallHandoffIdentity == incomingCallIdentity,
                  isCurrentIncomingCall(incomingCallIdentity) else {
                return
            }

            guard didBecomeActive || applicationStateProvider() == .active else {
                MXLog.warning("[JunchatCall] Timed out waiting for app to become active during CallKit answer handoff; ending call cleanly")
                answerCallHandoffIdentity = nil
                answerCallTask = nil
                activeCallKitIDs.remove(incomingCallID.callKitID)
                callProvider.reportCall(with: incomingCallID.callKitID, endedAt: nil, reason: .failed)
                clearIncomingCall(ifMatches: incomingCallIdentity)
                await sendDeclineCallEvent(incomingCallID)
                return
            }

            let audioSessionDeactivationGeneration = callProviderAudioSessionDeactivationGeneration
            activeCallKitIDs.remove(incomingCallID.callKitID)
            callProvider.reportCall(with: incomingCallID.callKitID, endedAt: nil, reason: .remoteEnded)

            let didDeactivate = await waitForCallProviderAudioSessionDeactivation(after: audioSessionDeactivationGeneration)
            guard !Task.isCancelled,
                  answerCallHandoffIdentity == incomingCallIdentity,
                  isCurrentIncomingCall(incomingCallIdentity) else {
                return
            }

            if !didDeactivate {
                MXLog.warning("[JunchatCall] CallKit audio session deactivation timed out")
            }

            answerCallHandoffIdentity = nil
            answerCallTask = nil
            acceptedIncomingCallID = incomingCallID
            clearIncomingCall(ifMatches: incomingCallIdentity)
            actionsSubject.send(.startCall(roomID: incomingCallID.roomID,
                                           isVoiceCall: incomingCallID.isVoiceCall,
                                           incomingCallIdentity: incomingCallID.incomingCallIdentity))
        }
    }

    private func cancelAnswerCallHandoff() {
        answerCallHandoffIdentity = nil
        let task = answerCallTask
        answerCallTask = nil
        task?.cancel()
        resumeApplicationActiveWaiter(result: false)
        resumeCallProviderAudioSessionDeactivationWaiter(result: false)
        schedulePendingRingtoneUpdate()
    }

    private func waitForApplicationToBecomeActive() async -> Bool {
        guard applicationStateProvider() != .active else {
            return true
        }

        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }

                guard applicationStateProvider() != .active else {
                    continuation.resume(returning: true)
                    return
                }

                let observer = notificationCenter.addObserver(forName: UIApplication.didBecomeActiveNotification,
                                                              object: nil,
                                                              queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        self?.resumeApplicationActiveWaiter(id: waiterID, result: true)
                    }
                }
                let timeoutTask = Task { @MainActor [weak self] in
                    try? await self?.timeProvider.clock.sleep(for: Self.lockscreenUnlockTimeout)
                    guard let self, !Task.isCancelled else { return }
                    resumeApplicationActiveWaiter(id: waiterID, result: false)
                }
                applicationActiveWaiter = .init(id: waiterID,
                                                continuation: continuation,
                                                observer: observer,
                                                timeoutTask: timeoutTask)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeApplicationActiveWaiter(id: waiterID, result: false)
            }
        }
    }

    private func resumeApplicationActiveWaiter(id: UUID? = nil, result: Bool) {
        guard let waiter = applicationActiveWaiter,
              id == nil || waiter.id == id else {
            return
        }

        applicationActiveWaiter = nil
        notificationCenter.removeObserver(waiter.observer)
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: result)
    }

    private func waitForCallProviderAudioSessionDeactivation(after generation: UUID) async -> Bool {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }

                guard callProviderAudioSessionDeactivationGeneration == generation else {
                    continuation.resume(returning: true)
                    return
                }

                let timeoutTask = Task { @MainActor [weak self] in
                    try? await self?.timeProvider.clock.sleep(for: .seconds(2))
                    guard let self, !Task.isCancelled else { return }
                    resumeCallProviderAudioSessionDeactivationWaiter(id: waiterID, result: false)
                }
                callProviderAudioSessionDeactivationWaiter = .init(id: waiterID,
                                                                   continuation: continuation,
                                                                   timeoutTask: timeoutTask)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeCallProviderAudioSessionDeactivationWaiter(id: waiterID, result: false)
            }
        }
    }

    private func resumeCallProviderAudioSessionDeactivationWaiter(id: UUID? = nil, result: Bool) {
        guard let waiter = callProviderAudioSessionDeactivationWaiter,
              id == nil || waiter.id == id else {
            return
        }

        callProviderAudioSessionDeactivationWaiter = nil
        waiter.timeoutTask.cancel()
        waiter.continuation.resume(returning: result)
        schedulePendingRingtoneUpdate()
    }

    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        if let ongoingCallID, ongoingCallID.callKitID == action.callUUID {
            actionsSubject.send(.setAudioEnabled(!action.isMuted, roomID: ongoingCallID.roomID))
        } else if ongoingCallID != nil {
            MXLog.warning("Ignoring CallKit mute for a superseded call")
        } else {
            MXLog.error("Failed muting/unmuting call, missing ongoingCallID")
        }

        fulfillCallKitAction(action)
    }

    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if locallyEndingCallKitIDs.remove(action.callUUID) != nil {
            activeCallKitIDs.remove(action.callUUID)
            fulfillCallKitAction(action)
            return
        }

        if let ongoingCallID, ongoingCallID.callKitID == action.callUUID {
            guard !ignoresCallKitEndActions else {
                fulfillCallKitAction(action)
                return
            }

            actionsSubject.send(.endCall(roomID: ongoingCallID.roomID))
            activeCallKitIDs.remove(ongoingCallID.callKitID)
            if latestCallSessionGeneration == ongoingCallSessionGeneration {
                latestCallSessionGeneration = nil
            }
            ongoingCallSessionGeneration = nil
            tearDownOngoingCallSession(sendEndCallAction: false)
            fulfillCallKitAction(action)
            return
        }

        if let incomingCallIdentity = currentIncomingCallIdentity,
           incomingCallIdentity.callID.callKitID == action.callUUID {
            guard !ignoresCallKitEndActions else {
                fulfillCallKitAction(action)
                return
            }

            clearIncomingCall(ifMatches: incomingCallIdentity)
            reportedIncomingCallKitIDs.remove(incomingCallIdentity.callID.callKitID)
            activeCallKitIDs.remove(incomingCallIdentity.callID.callKitID)
            Task {
                await sendDeclineCallEvent(incomingCallIdentity.callID)
            }
            fulfillCallKitAction(action)
            return
        }

        if let acceptedIncomingCallID, acceptedIncomingCallID.callKitID == action.callUUID {
            guard !ignoresCallKitEndActions else {
                fulfillCallKitAction(action)
                return
            }

            self.acceptedIncomingCallID = nil
            activeCallKitIDs.remove(acceptedIncomingCallID.callKitID)
            Task {
                await sendDeclineCallEvent(acceptedIncomingCallID)
            }
            fulfillCallKitAction(action)
            return
        }

        MXLog.warning("Ignoring CallKit end for a superseded call")
        fulfillCallKitAction(action)
    }

    // MARK: - Private

    private func incomingPushDetails(from payload: PKPushPayload) -> IncomingPushDetails? {
        let dictionary = payload.dictionaryPayload
        guard let roomID = dictionary[ElementCallServiceNotificationKey.roomID.rawValue] as? String,
              !roomID.isEmpty else {
            MXLog.error("Missing room identifier for incoming voip call: \(CallDiagnostics.dictionarySummary(dictionary))")
            return nil
        }

        guard let rtcNotificationID = dictionary[ElementCallServiceNotificationKey.rtcNotifyEventID.rawValue] as? String,
              !rtcNotificationID.isEmpty else {
            MXLog.error("Missing rtc notification event identifier for incoming voip call: \(CallDiagnostics.dictionarySummary(dictionary))")
            return nil
        }

        guard let expirationDate = dictionary[ElementCallServiceNotificationKey.expirationDate.rawValue] as? Date else {
            MXLog.error("Missing expiration timestamp for incoming voip call: \(CallDiagnostics.dictionarySummary(dictionary))")
            return nil
        }

        let now = timeProvider.now()
        guard now < expirationDate else {
            MXLog.warning("Call expired, ignoring incoming push")
            return nil
        }

        return IncomingPushDetails(roomID: roomID,
                                   rtcNotificationID: rtcNotificationID,
                                   roomDisplayName: dictionary[ElementCallServiceNotificationKey.roomDisplayName.rawValue] as? String,
                                   isVoiceCall: dictionary[ElementCallServiceNotificationKey.isVoiceCall.rawValue] as? Bool ?? true,
                                   ringDuration: .seconds(min(expirationDate.timeIntervalSince1970 - now.timeIntervalSince1970, 90)))
    }

    private var currentIncomingCallIdentity: IncomingCallIdentity? {
        guard let incomingCallID else { return nil }
        return IncomingCallIdentity(callID: incomingCallID, generation: incomingCallGeneration)
    }

    private func isCurrentIncomingCall(_ identity: IncomingCallIdentity) -> Bool {
        currentIncomingCallIdentity == identity
    }

    private func restartIncomingCallObservation() {
        incomingCallObservationRequestID = UUID()
        let requestID = incomingCallObservationRequestID

        incomingCallObservationTask?.cancel()
        incomingCallObservationTask = nil
        incomingCallRoomInfoCancellable = nil
        declineListenerHandle?.cancel()
        declineListenerHandle = nil

        guard let incomingCallIdentity = currentIncomingCallIdentity else {
            return
        }

        incomingCallObservationTask = Task { [weak self] in
            await self?.observeIncomingCall(incomingCallIdentity: incomingCallIdentity, requestID: requestID)
        }
    }

    private func tearDownCallSession(sendEndCallAction: Bool = true) {
        MXLog.info("[JunchatCall] tearDownCallSession sendEndCallAction=\(sendEndCallAction) hasOngoing=\(ongoingCallID != nil) hasIncoming=\(incomingCallID != nil)")

        tearDownOngoingCallSession(sendEndCallAction: sendEndCallAction)
    }

    private func markOutgoingCallKitCallActive(_ callKitID: UUID) {
        guard activeCallKitIDs.insert(callKitID).inserted else { return }
        callProvider.reportOutgoingCall(with: callKitID, startedConnectingAt: nil)
        callProvider.reportOutgoingCall(with: callKitID, connectedAt: nil)
    }

    private func endCallKitCall(_ callKitID: UUID) {
        guard activeCallKitIDs.remove(callKitID) != nil else { return }
        locallyEndingCallKitIDs.insert(callKitID)
        let transaction = CXTransaction(action: CXEndCallAction(call: callKitID))
        callController.request(transaction) { [weak self] error in
            guard let error else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                locallyEndingCallKitIDs.remove(callKitID)
                MXLog.error("Failed transaction: \(CallDiagnostics.errorSummary(error))")
                callProvider.reportCall(with: callKitID, endedAt: nil, reason: .failed)
            }
        }
    }

    private func tearDownOngoingCallSession(sendEndCallAction: Bool) {
        if sendEndCallAction, let ongoingCallID {
            endCallKitCall(ongoingCallID.callKitID)
        }

        ongoingCallID = nil
    }

    private func sendDeclineCallEvent(_ incomingCallID: CallID) async {
        guard let rtcNotificationID = incomingCallID.rtcNotificationID else {
            MXLog.info("No rtc notification event to decline.")
            return
        }

        guard let clientProxy else {
            MXLog.warning("A ClientProxy is needed to fetch the room.")
            return
        }

        guard case let .joined(roomProxy) = await clientProxy.roomForIdentifier(incomingCallID.roomID) else {
            MXLog.warning("Failed to fetch a joined room for the incoming call.")
            return
        }

        _ = await roomProxy.declineCall(notificationID: rtcNotificationID)
    }

    private func updateCallProvider(ringtoneSoundName: String) {
        pendingRingtoneSoundName = ringtoneSoundName
        applyPendingRingtoneUpdate()
    }

    private func schedulePendingRingtoneUpdate() {
        guard pendingRingtoneSoundName != nil, ringtoneUpdateTask == nil else { return }
        // Observe the settled state, not the temporary gap during an answer handoff.
        ringtoneUpdateTask = Task { [weak self] in
            guard let self else { return }
            ringtoneUpdateTask = nil
            applyPendingRingtoneUpdate()
        }
    }

    private func applyPendingRingtoneUpdate() {
        guard let pendingRingtoneSoundName,
              incomingCallID == nil,
              ongoingCallID == nil,
              acceptedIncomingCallID == nil,
              activeCallKitIDs.isEmpty,
              locallyEndingCallKitIDs.isEmpty,
              !hasPendingAnswerCallHandoff else { return }

        callProvider.configuration = Self.makeProviderConfiguration(ringtoneSoundName: pendingRingtoneSoundName)
        self.pendingRingtoneSoundName = nil
    }

    private func observeIncomingCall(incomingCallIdentity: IncomingCallIdentity, requestID: UUID) async {
        guard let clientProxy else {
            MXLog.warning("A ClientProxy is needed to fetch the room.")
            return
        }

        let incomingCallID = incomingCallIdentity.callID
        guard case let .joined(roomProxy) = await clientProxy.roomForIdentifier(incomingCallID.roomID) else {
            MXLog.warning("Failed to fetch a joined room for the incoming call.")
            return
        }

        guard isCurrentIncomingCall(incomingCallIdentity),
              incomingCallObservationRequestID == requestID else {
            return
        }

        roomProxy.subscribeToRoomInfoUpdates()
        let roomInfoCancellable = makeIncomingCallRoomInfoCancellable(roomProxy: roomProxy,
                                                                      incomingCallIdentity: incomingCallIdentity,
                                                                      requestID: requestID)

        guard isCurrentIncomingCall(incomingCallIdentity),
              incomingCallObservationRequestID == requestID else {
            roomInfoCancellable.cancel()
            return
        }
        incomingCallRoomInfoCancellable = roomInfoCancellable

        guard let rtcNotificationID = incomingCallID.rtcNotificationID else {
            MXLog.warning("Decline: No RTC notification ID found for the incoming call.")
            return
        }

        MXLog.info("Observe decline events for incoming call")
        let listener = makeIncomingCallDeclineListener(roomProxy: roomProxy,
                                                       incomingCallIdentity: incomingCallIdentity,
                                                       requestID: requestID)

        guard case let .success(handle) = roomProxy.subscribeToCallDeclineEvents(rtcNotificationEventID: rtcNotificationID, listener: listener) else {
            MXLog.error("Unable to listen for decline events.")
            return
        }

        guard isCurrentIncomingCall(incomingCallIdentity),
              incomingCallObservationRequestID == requestID else {
            handle.cancel()
            return
        }
        declineListenerHandle = handle
    }

    private func makeIncomingCallRoomInfoCancellable(roomProxy: any JoinedRoomProxyProtocol,
                                                     incomingCallIdentity: IncomingCallIdentity,
                                                     requestID: UUID) -> AnyCancellable {
        roomProxy
            .infoPublisher
            .compactMap { ($0.hasRoomCall, $0.activeRoomCallParticipants) }
            .removeDuplicates { $0 == $1 }
            .drop { hasRoomCall, _ in
                // Ignore updates until a call exists so a later `false` means the caller hung up.
                !hasRoomCall
            }
            .sink { [weak self] hasOngoingCall, activeRoomCallParticipants in
                guard let self,
                      isCurrentIncomingCall(incomingCallIdentity),
                      incomingCallObservationRequestID == requestID else { return }

                let participants: [String] = activeRoomCallParticipants
                if !hasOngoingCall {
                    MXLog.info("Call cancelled by remote")
                    reportEndedCall(incomingCallIdentity: incomingCallIdentity, reason: .remoteEnded)
                } else if participants.contains(roomProxy.ownUserID) {
                    MXLog.info("Call answered elsewhere")
                    reportEndedCall(incomingCallIdentity: incomingCallIdentity, reason: .answeredElsewhere)
                }
            }
    }

    private func makeIncomingCallDeclineListener(roomProxy: any JoinedRoomProxyProtocol,
                                                 incomingCallIdentity: IncomingCallIdentity,
                                                 requestID: UUID) -> CallDeclineListener {
        SDKListener { [weak self] senderID in
            guard let self,
                  isCurrentIncomingCall(incomingCallIdentity),
                  incomingCallObservationRequestID == requestID else { return }

            MXLog.debug("Call declined event received")
            guard senderID == roomProxy.ownUserID else { return }

            MXLog.debug("Call declined elsewhere")
            reportEndedCall(incomingCallIdentity: incomingCallIdentity, reason: .declinedElsewhere)
        }
    }

    private func reportIgnoredIncomingPush(reason: CXCallEndedReason, completion: @escaping () -> Void) {
        // iOS 13+ requires every VoIP push to report a CallKit incoming call synchronously before returning,
        // otherwise PushKit terminates the process and may stop delivering future VoIP pushes.
        let throwawayCallKitID = UUID()
        let update = CXCallUpdate()
        update.hasVideo = false
        let callProvider = callProvider
        callProvider.reportNewIncomingCall(with: throwawayCallKitID, update: update) { error in
            if let error {
                MXLog.error("Failed reporting ignored incoming VoIP push to CallKit: \(CallDiagnostics.errorSummary(error))")
            } else {
                callProvider.reportCall(with: throwawayCallKitID, endedAt: nil, reason: reason)
            }
            completion()
        }
    }

    private func reportEndedCall(incomingCallIdentity: IncomingCallIdentity, reason: CXCallEndedReason) {
        guard isCurrentIncomingCall(incomingCallIdentity) else {
            MXLog.info("[JunchatCall] ignoring ended callback for superseded incoming call")
            return
        }

        MXLog.info("[JunchatCall] reportEndedCall reason=\(reason.rawValue)")
        reportedIncomingCallKitIDs.remove(incomingCallIdentity.callID.callKitID)
        callProvider.reportCall(with: incomingCallIdentity.callID.callKitID, endedAt: nil, reason: reason)
        clearIncomingCall(ifMatches: incomingCallIdentity)
    }

    private func clearIncomingCall(ifMatches incomingCallIdentity: IncomingCallIdentity) {
        guard isCurrentIncomingCall(incomingCallIdentity) else {
            MXLog.info("[JunchatCall] ignoring clear for superseded incoming call")
            return
        }

        incomingCallID = nil
    }
}
