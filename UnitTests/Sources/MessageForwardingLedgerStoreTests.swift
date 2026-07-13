//
// Copyright 2026 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

@testable import ElementX
import Foundation
import Testing

struct MessageForwardingLedgerStoreTests {
    @Test
    func restoresAdmissionAfterStoreReconstruction() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let item = makeItem(eventID: "$event")

        var store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)
        #expect(store.setState(.admitted,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: item))

        store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)

        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: item) == .admitted)
    }

    @Test
    func isolatesAccountsDestinationsAndItems() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)
        let item = makeItem(eventID: "$event")
        let otherItem = makeItem(eventID: "$other-event")

        #expect(store.setState(.admitting,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: item))

        #expect(store.state(accountID: "@bob:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: item) == nil)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!other-destination:example.org",
                            item: item) == nil)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: otherItem) == nil)
    }

    @Test
    func removesRequestedAdmissionsAndCleansEmptyLedger() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)
        let firstItem = makeItem(eventID: "$first")
        let secondItem = makeItem(eventID: "$second")

        #expect(store.setState(.admitted,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: firstItem))
        #expect(store.setState(.unknown,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: secondItem))

        #expect(store.removeStates(accountID: "@alice:example.org",
                                   destinationRoomID: "!destination:example.org",
                                   items: [firstItem]))
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: firstItem) == nil)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: secondItem) == .unknown)

        #expect(store.removeStates(accountID: "@alice:example.org",
                                   destinationRoomID: "!destination:example.org",
                                   items: [secondItem]))
        let domain = testDefaults.userDefaults.persistentDomain(forName: testDefaults.suiteName)
        #expect(domain == nil || domain?.isEmpty == true)
    }

    @Test
    func persistsNoRawMatrixIdentifiers() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)
        let identifiers = ["@alice:example.org", "!destination:example.org", "!source:example.org", "$event:example.org"]
        let item = makeItem(eventID: identifiers[3], sourceRoomID: identifiers[2])

        #expect(store.setState(.admitted,
                               accountID: identifiers[0],
                               destinationRoomID: identifiers[1],
                               item: item))

        let persistedDescription = String(describing: testDefaults.userDefaults.persistentDomain(forName: testDefaults.suiteName))
        for identifier in identifiers {
            #expect(!persistedDescription.contains(identifier))
        }
    }

    private func makeItem(eventID: String, sourceRoomID: String = "!source:example.org") -> MessageForwardingItem {
        MessageForwardingItem(id: .event(uniqueID: .init(eventID), eventOrTransactionID: .eventID(eventID)),
                              roomID: sourceRoomID,
                              content: .init(noHandle: .init()))
    }

    private func makeTestDefaults() throws -> TestUserDefaults {
        let suiteName = "MessageForwardingLedgerStoreTests.\(UUID().uuidString)"
        return try TestUserDefaults(suiteName: suiteName)
    }
}

private struct TestUserDefaults {
    let suiteName: String
    let userDefaults: UserDefaults

    init(suiteName: String) throws {
        self.suiteName = suiteName
        userDefaults = try #require(UserDefaults(suiteName: suiteName))
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    func cleanup() {
        userDefaults.removePersistentDomain(forName: suiteName)
    }
}
