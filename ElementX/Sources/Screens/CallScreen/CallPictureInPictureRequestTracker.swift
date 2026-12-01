//
// Copyright 2026 Junchat.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Foundation

@MainActor
final class CallPictureInPictureRequestTracker {
    enum BeginResult {
        case awaitingDelegate
        case notReady
        case unavailable
    }

    enum DidStartResult: Equatable {
        case started
        case stopRequested
        case ignored
    }

    typealias RequestResult = Result<Void, CallScreenError>

    private struct Attempt {
        let id: UUID
        var waiters = [UUID: CheckedContinuation<RequestResult, Never>]()
        var beginTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private enum State {
        case idle
        case starting(Attempt)
        case timedOut(hadPendingRequest: Bool, recoveryTask: Task<Void, Never>?)
        case active
        case stopping(awaitingStartTerminal: Bool, shouldPublishStop: Bool)
        case invalidated
    }

    private let timeout: Duration
    private let timedOutRecoveryDelay: Duration
    private var state = State.idle

    init(timeout: Duration = .seconds(3),
         timedOutRecoveryDelay: Duration = .seconds(10)) {
        self.timeout = timeout
        self.timedOutRecoveryDelay = timedOutRecoveryDelay
    }

    func request(begin: @escaping @MainActor () async -> BeginResult) async -> RequestResult {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .failure(.pictureInPictureNotAvailable))
                    return
                }

                switch state {
                case .idle:
                    var attempt = Attempt(id: UUID())
                    attempt.waiters[waiterID] = continuation
                    state = .starting(attempt)
                    startAttempt(id: attempt.id, begin: begin)
                case .starting(var attempt):
                    attempt.waiters[waiterID] = continuation
                    state = .starting(attempt)
                case .timedOut:
                    continuation.resume(returning: .failure(.pictureInPictureTransitionInProgress))
                case .active:
                    continuation.resume(returning: .success(()))
                case .stopping:
                    continuation.resume(returning: .failure(.pictureInPictureTransitionInProgress))
                case .invalidated:
                    continuation.resume(returning: .failure(.pictureInPictureNotAvailable))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    func willStart() {
        guard case .idle = state else { return }

        let attempt = Attempt(id: UUID())
        state = .starting(attempt)
        scheduleTimeout(for: attempt.id)
    }

    @discardableResult
    func didStart() -> DidStartResult {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id, with: .success(()), nextState: .active)
            return .started
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .active
            return .started
        case .stopping(let awaitingStartTerminal, let shouldPublishStop):
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: shouldPublishStop)
            return awaitingStartTerminal ? .stopRequested : .ignored
        case .idle, .active, .invalidated:
            return .ignored
        }
    }

    func didFailToStart() {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .idle)
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .idle
        case .stopping(let awaitingStartTerminal, _):
            if awaitingStartTerminal {
                state = .idle
            }
        case .idle, .active, .invalidated:
            break
        }
    }

    func stopRequested() {
        switch state {
        case .starting(let attempt):
            let nextState: State = attempt.beginTask == nil ? .stopping(awaitingStartTerminal: true, shouldPublishStop: false) : .idle
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: nextState)
        case .active:
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: true)
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .stopping(awaitingStartTerminal: true, shouldPublishStop: false)
        case .idle, .stopping, .invalidated:
            break
        }
    }

    @discardableResult
    func willStop() -> Bool {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .stopping(awaitingStartTerminal: false, shouldPublishStop: false))
            return false
        case .active:
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: false)
            return true
        case .stopping(_, let shouldPublishStop):
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: false)
            return shouldPublishStop
        case .idle:
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: false)
            return false
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .stopping(awaitingStartTerminal: false, shouldPublishStop: false)
            return false
        case .invalidated:
            return false
        }
    }

    func didStop() {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .idle)
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .idle
        case .active, .stopping:
            state = .idle
        case .idle, .invalidated:
            break
        }
    }

    func reset() {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .idle)
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .idle
        case .active, .stopping:
            state = .idle
        case .idle, .invalidated:
            break
        }
    }

    func invalidate() {
        switch state {
        case .starting(let attempt):
            completeAttempt(id: attempt.id,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .invalidated)
        case .timedOut(_, let recoveryTask):
            recoveryTask?.cancel()
            state = .invalidated
        case .idle, .active, .stopping:
            state = .invalidated
        case .invalidated:
            break
        }
    }

    private func startAttempt(id: UUID,
                              begin: @escaping @MainActor () async -> BeginResult) {
        let beginTask = Task { @MainActor [weak self] in
            let result = await begin()
            guard !Task.isCancelled else { return }
            self?.finishBegin(result, attemptID: id)
        }
        let timeoutTask = makeTimeoutTask(for: id)

        guard case .starting(var attempt) = state, attempt.id == id else {
            beginTask.cancel()
            timeoutTask.cancel()
            return
        }
        attempt.beginTask = beginTask
        attempt.timeoutTask = timeoutTask
        state = .starting(attempt)
    }

    private func scheduleTimeout(for attemptID: UUID) {
        let timeoutTask = makeTimeoutTask(for: attemptID)
        guard case .starting(var attempt) = state, attempt.id == attemptID else {
            timeoutTask.cancel()
            return
        }
        attempt.timeoutTask = timeoutTask
        state = .starting(attempt)
    }

    private func makeTimeoutTask(for attemptID: UUID) -> Task<Void, Never> {
        Task { @MainActor [weak self, timeout] in
            try? await Task.sleep(for: timeout)
            guard !Task.isCancelled else { return }
            self?.timeOutAttempt(id: attemptID)
        }
    }

    private func finishBegin(_ result: BeginResult, attemptID: UUID) {
        guard case .starting(var attempt) = state, attempt.id == attemptID else { return }

        switch result {
        case .awaitingDelegate:
            attempt.beginTask = nil
            state = .starting(attempt)
        case .notReady:
            completeAttempt(id: attemptID,
                            with: .failure(.pictureInPictureNotReady),
                            nextState: .idle)
        case .unavailable:
            completeAttempt(id: attemptID,
                            with: .failure(.pictureInPictureNotAvailable),
                            nextState: .idle)
        }
    }

    private func cancelWaiter(id: UUID) {
        guard case .starting(var attempt) = state,
              let continuation = attempt.waiters.removeValue(forKey: id) else {
            return
        }

        state = .starting(attempt)
        continuation.resume(returning: .failure(.pictureInPictureNotAvailable))
    }

    private func timeOutAttempt(id: UUID) {
        guard case .starting(let attempt) = state, attempt.id == id else { return }

        if attempt.beginTask != nil {
            completeAttempt(id: id,
                            with: .failure(.pictureInPictureNotReady),
                            nextState: .idle)
            return
        }

        let recoveryTask = Task { @MainActor [weak self, timedOutRecoveryDelay] in
            try? await Task.sleep(for: timedOutRecoveryDelay)
            guard let self, !Task.isCancelled else { return }
            if case .timedOut = state {
                state = .idle
            }
        }
        state = .timedOut(hadPendingRequest: !attempt.waiters.isEmpty, recoveryTask: recoveryTask)
        attempt.waiters.values.forEach { $0.resume(returning: .failure(.pictureInPictureNotAvailable)) }
    }

    private func completeAttempt(id: UUID,
                                 with result: RequestResult,
                                 nextState: State) {
        guard case .starting(let attempt) = state, attempt.id == id else { return }

        state = nextState
        attempt.beginTask?.cancel()
        attempt.timeoutTask?.cancel()
        attempt.waiters.values.forEach { $0.resume(returning: result) }
    }
}

@MainActor
final class CallPictureInPictureDelegateEventProcessor<Event: Sendable> {
    private nonisolated let continuation: AsyncStream<Event>.Continuation
    private let stream: AsyncStream<Event>
    private var processingTask: Task<Void, Never>?

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
        self.stream = stream
        self.continuation = continuation
    }

    convenience init(handler: @escaping @MainActor (Event) async -> Void) {
        self.init()
        start(handler: handler)
    }

    func start(handler: @escaping @MainActor (Event) async -> Void) {
        guard processingTask == nil else { return }

        processingTask = Task { @MainActor in
            for await event in stream {
                guard !Task.isCancelled else { return }
                await handler(event)
            }
        }
    }

    nonisolated func send(_ event: Event) {
        continuation.yield(event)
    }

    func invalidate() {
        continuation.finish()
        processingTask?.cancel()
        processingTask = nil
    }

    deinit {
        continuation.finish()
        processingTask?.cancel()
    }
}
