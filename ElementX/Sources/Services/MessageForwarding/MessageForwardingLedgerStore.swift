//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import CryptoKit
import Foundation

enum MessageForwardingLedgerState: String, Codable {
    case admitting
    case admitted
    case unknown
}

enum MessageForwardingLedgerMutationResult: Equatable {
    case stored
    case capacityExceeded
    case persistenceFailed
}

protocol MessageForwardingLedgerStoreProtocol {
    func state(accountID: String,
               destinationRoomID: String,
               item: MessageForwardingItem) -> MessageForwardingLedgerState?

    @discardableResult
    func reserveAdmissions(accountID: String,
                           destinationRoomID: String,
                           items: [MessageForwardingItem]) -> MessageForwardingLedgerMutationResult

    @discardableResult
    func setState(_ state: MessageForwardingLedgerState,
                  accountID: String,
                  destinationRoomID: String,
                  item: MessageForwardingItem) -> MessageForwardingLedgerMutationResult

    @discardableResult
    func removeStates(accountID: String,
                      destinationRoomID: String,
                      items: [MessageForwardingItem]) -> Bool
}

struct MessageForwardingLedgerStore: MessageForwardingLedgerStoreProtocol {
    private static let keyPrefix = "junchat.message-forwarding-ledger.v1."
    static let defaultMaximumEntryCount = 1000
    private static let mutationLock = NSLock()

    private let userDefaults: UserDefaults
    private let storage: UserDefaultsStorage<Ledger>
    private let maximumEntryCount: Int

    init(userDefaults: UserDefaults, maximumEntryCount: Int = Self.defaultMaximumEntryCount) {
        precondition(maximumEntryCount > 0)
        self.userDefaults = userDefaults
        storage = UserDefaultsStorage(userDefaults: userDefaults)
        self.maximumEntryCount = maximumEntryCount
    }

    func state(accountID: String,
               destinationRoomID: String,
               item: MessageForwardingItem) -> MessageForwardingLedgerState? {
        Self.mutationLock.withLock {
            switch loadLedger(forKey: storageKey(accountID: accountID)) {
            case .missing:
                return nil
            case .loaded(let ledger):
                return ledger.destinations[fingerprint([destinationRoomID])]?[itemFingerprint(item)]
            case .corrupt:
                return .unknown
            }
        }
    }

    func reserveAdmissions(accountID: String,
                           destinationRoomID: String,
                           items: [MessageForwardingItem]) -> MessageForwardingLedgerMutationResult {
        guard !items.isEmpty else { return .stored }

        return Self.mutationLock.withLock {
            let key = storageKey(accountID: accountID)
            let destinationKey = fingerprint([destinationRoomID])
            var ledger: Ledger
            switch loadLedger(forKey: key) {
            case .missing:
                ledger = Ledger()
            case .loaded(let storedLedger):
                ledger = storedLedger
            case .corrupt:
                return .persistenceFailed
            }

            let itemKeys = Set(items.map(itemFingerprint))
            let existingItemKeys = Set(ledger.destinations[destinationKey]?.keys.map { $0 } ?? [])
            let newEntryCount = itemKeys.subtracting(existingItemKeys).count
            guard ledger.entryCount <= maximumEntryCount - newEntryCount else {
                return .capacityExceeded
            }

            for itemKey in itemKeys {
                ledger.destinations[destinationKey, default: [:]][itemKey] = .admitting
            }
            return persist(ledger, forKey: key) ? .stored : .persistenceFailed
        }
    }

    func setState(_ state: MessageForwardingLedgerState,
                  accountID: String,
                  destinationRoomID: String,
                  item: MessageForwardingItem) -> MessageForwardingLedgerMutationResult {
        Self.mutationLock.withLock {
            let key = storageKey(accountID: accountID)
            let destinationKey = fingerprint([destinationRoomID])
            let itemKey = itemFingerprint(item)
            var ledger: Ledger
            switch loadLedger(forKey: key) {
            case .missing:
                ledger = Ledger()
            case .loaded(let storedLedger):
                ledger = storedLedger
            case .corrupt:
                return .persistenceFailed
            }

            if ledger.destinations[destinationKey]?[itemKey] == nil,
               ledger.entryCount >= maximumEntryCount {
                return .capacityExceeded
            }

            ledger.destinations[destinationKey, default: [:]][itemKey] = state
            return persist(ledger, forKey: key) ? .stored : .persistenceFailed
        }
    }

    func removeStates(accountID: String,
                      destinationRoomID: String,
                      items: [MessageForwardingItem]) -> Bool {
        guard !items.isEmpty else { return true }

        return Self.mutationLock.withLock {
            let key = storageKey(accountID: accountID)
            let destinationKey = fingerprint([destinationRoomID])
            var ledger: Ledger
            switch loadLedger(forKey: key) {
            case .missing:
                return true
            case .loaded(let storedLedger):
                ledger = storedLedger
            case .corrupt:
                return false
            }
            guard var destination = ledger.destinations[destinationKey] else {
                return true
            }

            for item in items {
                destination.removeValue(forKey: itemFingerprint(item))
            }

            if destination.isEmpty {
                ledger.destinations.removeValue(forKey: destinationKey)
            } else {
                ledger.destinations[destinationKey] = destination
            }

            return persist(ledger.destinations.isEmpty ? nil : ledger, forKey: key)
        }
    }

    private func persist(_ ledger: Ledger?, forKey key: String) -> Bool {
        storage[key] = ledger
        return userDefaults.synchronize() && storage[key] == ledger
    }

    private func loadLedger(forKey key: String) -> LedgerLoadResult {
        if let ledger = storage[key] {
            return .loaded(ledger)
        }
        return userDefaults.object(forKey: key) == nil ? .missing : .corrupt
    }

    private func storageKey(accountID: String) -> String {
        Self.keyPrefix + fingerprint([accountID])
    }

    private func itemFingerprint(_ item: MessageForwardingItem) -> String {
        let identifier: String
        switch item.id.eventOrTransactionID {
        case .eventID(let eventID):
            identifier = "event:\(eventID)"
        case .transactionID(let transactionID):
            identifier = "transaction:\(transactionID)"
        case nil:
            identifier = "timeline:\(item.id.uniqueID.value)"
        }
        return fingerprint([item.roomID, identifier])
    }

    private func fingerprint(_ values: [String]) -> String {
        var data = Data()
        for value in values {
            let valueData = Data(value.utf8)
            data.append(Data("\(valueData.count):".utf8))
            data.append(valueData)
        }
        return SHA512.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

private enum LedgerLoadResult {
    case missing
    case loaded(Ledger)
    case corrupt
}

private struct Ledger: Codable, Equatable {
    var destinations = [String: [String: MessageForwardingLedgerState]]()

    var entryCount: Int {
        destinations.values.reduce(0) { $0 + $1.count }
    }
}
