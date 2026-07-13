//
// Copyright 2025 Element Creations Ltd.
// Copyright 2022-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Combine
import SwiftUI

typealias MessageForwardingScreenViewModelType = StateStoreViewModel<MessageForwardingScreenViewState, MessageForwardingScreenViewAction>

class MessageForwardingScreenViewModel: MessageForwardingScreenViewModelType, MessageForwardingScreenViewModelProtocol {
    private let forwardingItem: MessageForwardingItem
    private let clientProxy: ClientProxyProtocol
    private let roomSummaryProvider: RoomSummaryProviderProtocol
    private let userIndicatorController: UserIndicatorControllerProtocol
    private var forwardingOperations: [MessageForwardingOperation]
    private var forwardTask: Task<Void, Never>?
    private var isStopped = false

    private var actionsSubject: PassthroughSubject<MessageForwardingScreenViewModelAction, Never> = .init()

    var actions: AnyPublisher<MessageForwardingScreenViewModelAction, Never> {
        actionsSubject.eraseToAnyPublisher()
    }

    init(forwardingItem: MessageForwardingItem,
         userSession: UserSessionProtocol,
         roomSummaryProvider: RoomSummaryProviderProtocol,
         userIndicatorController: UserIndicatorControllerProtocol) {
        self.forwardingItem = forwardingItem
        forwardingOperations = forwardingItem.forwardingItems.map { MessageForwardingOperation(item: $0) }
        clientProxy = userSession.clientProxy
        self.roomSummaryProvider = roomSummaryProvider
        self.userIndicatorController = userIndicatorController

        super.init(initialViewState: MessageForwardingScreenViewState(), mediaProvider: userSession.mediaProvider)

        roomSummaryProvider.roomListPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.updateRooms()
            }
            .store(in: &cancellables)

        context.$viewState
            .map(\.bindings.searchQuery)
            .removeDuplicates()
            .sink { [weak self] searchQuery in
                if searchQuery.isEmpty {
                    self?.roomSummaryProvider.setFilter(.all(filters: []))
                } else {
                    self?.roomSummaryProvider.setFilter(.search(query: searchQuery))
                }
            }
            .store(in: &cancellables)

        updateRooms()
    }

    override func process(viewAction: MessageForwardingScreenViewAction) {
        switch viewAction {
        case .cancel:
            cancelForwarding()
            actionsSubject.send(.dismiss)
        case .send:
            startForwarding()
        case .selectRoom(let roomID):
            selectRoom(roomID)
        case .reachedTop:
            updateVisibleRange(edge: .top)
        case .reachedBottom:
            updateVisibleRange(edge: .bottom)
        }
    }

    func stop() {
        cancelForwarding()
        // This is a shared provider so we should reset the filtering when we are done with the view
        roomSummaryProvider.setFilter(.all(filters: []))
    }

    // MARK: - Private

    private func updateRooms() {
        var rooms = [MessageForwardingRoom]()
        let sourceRoomIDs = Set(forwardingItem.forwardingItems.map(\.roomID))

        for summary in roomSummaryProvider.roomListPublisher.value {
            if sourceRoomIDs.contains(summary.id) {
                continue
            }

            rooms.append(.init(id: summary.id,
                               title: summary.name,
                               description: summary.roomListDescription,
                               avatar: summary.avatar))
        }

        state.rooms = rooms
    }

    /// The actual range values don't matter as long as they contain the lower
    /// or upper bounds. updateVisibleRange is a hybrid API that powers both
    /// sliding sync visible range update and list paginations
    /// For lists other than the home screen one we don't care about visible ranges,
    /// we just need the respective bounds to be there to trigger a next page load or
    /// a reset to just one page
    private func updateVisibleRange(edge: UIRectEdge) {
        switch edge {
        case .top:
            roomSummaryProvider.updateVisibleRange(0..<0)
        case .bottom:
            let roomCount = roomSummaryProvider.roomListPublisher.value.count
            roomSummaryProvider.updateVisibleRange(roomCount..<roomCount)
        default:
            break
        }
    }

    private func selectRoom(_ roomID: String) {
        guard !state.isDestinationLocked, state.forwardingProgress?.isSending != true else {
            return
        }

        if state.selectedRoomID != roomID {
            resetFailedOperations()
        }
        state.selectedRoomID = roomID
    }

    private func startForwarding() {
        guard forwardTask == nil, state.canSend, let roomID = state.selectedRoomID else {
            return
        }

        updateProgress(isSending: true)
        forwardTask = Task { [weak self] in
            guard let self else { return }
            await forward(to: roomID)
            forwardTask = nil
        }
    }

    private func forward(to roomID: String) async {
        guard !Task.isCancelled, !isStopped else { return }

        guard case let .joined(targetRoomProxy) = await clientProxy.roomForIdentifier(roomID) else {
            MXLog.error("Failed retrieving room to forward to with id: \(roomID)")
            markUnsentOperationsAsFailed()
            finishForwardingAttempt(roomID: roomID)
            return
        }

        for index in forwardingOperations.indices where forwardingOperations[index].status != .sent {
            guard !Task.isCancelled, !isStopped else { return }

            forwardingOperations[index].status = .sending
            updateProgress(isSending: true)

            let result = await targetRoomProxy.timeline.sendMessageEventContent(forwardingOperations[index].item.content)
            guard !Task.isCancelled, !isStopped else { return }

            switch result {
            case .success:
                forwardingOperations[index].status = .sent
            case .failure(let error):
                forwardingOperations[index].status = .failed
                MXLog.error("Failed forwarding message with error: \(error)")
            }

            updateProgress(isSending: true)
        }

        finishForwardingAttempt(roomID: roomID)
    }

    private func finishForwardingAttempt(roomID: String) {
        guard !Task.isCancelled, !isStopped else { return }

        updateProgress(isSending: false)
        if forwardingOperations.contains(where: { $0.status == .failed }) {
            userIndicatorController.submitIndicator(UserIndicator(title: L10n.errorSomeMessagesHaveNotBeenSent))
        } else {
            // Timelines are cached - the local echo will be visible when fetching the room by its ID.
            actionsSubject.send(.sent(roomID: roomID))
        }
    }

    private func updateProgress(isSending: Bool) {
        state.forwardingProgress = MessageForwardingProgress(totalCount: forwardingOperations.count,
                                                             sentCount: forwardingOperations.count { $0.status == .sent },
                                                             failedCount: forwardingOperations.count { $0.status == .failed },
                                                             isSending: isSending)
    }

    private func markUnsentOperationsAsFailed() {
        for index in forwardingOperations.indices where forwardingOperations[index].status != .sent {
            forwardingOperations[index].status = .failed
        }
    }

    private func resetFailedOperations() {
        guard !state.isDestinationLocked else { return }

        for index in forwardingOperations.indices where forwardingOperations[index].status == .failed {
            forwardingOperations[index].status = .pending
        }
        state.forwardingProgress = nil
    }

    private func cancelForwarding() {
        isStopped = true
        forwardTask?.cancel()
        forwardTask = nil

        if state.forwardingProgress?.isSending == true {
            updateProgress(isSending: false)
        }
    }
}

private struct MessageForwardingOperation {
    let item: MessageForwardingItem
    var status = MessageForwardingOperationStatus.pending
}

private enum MessageForwardingOperationStatus {
    case pending
    case sending
    case sent
    case failed
}
