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
                               item: item) == .stored)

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
                               item: item) == .stored)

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
                               item: firstItem) == .stored)
        #expect(store.setState(.unknown,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: secondItem) == .stored)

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
                               item: item) == .stored)

        let persistedDescription = String(describing: testDefaults.userDefaults.persistentDomain(forName: testDefaults.suiteName))
        for identifier in identifiers {
            #expect(!persistedDescription.contains(identifier))
        }
    }

    @Test
    func capacityIsAccountWideAndPersistsWithoutEvictingAdmissions() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let firstItem = makeItem(eventID: "$first")
        let secondItem = makeItem(eventID: "$second")
        let refusedItem = makeItem(eventID: "$refused")
        var store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults, maximumEntryCount: 2)

        #expect(store.setState(.unknown,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!first-destination:example.org",
                               item: firstItem) == .stored)
        #expect(store.setState(.admitted,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!second-destination:example.org",
                               item: secondItem) == .stored)

        store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults, maximumEntryCount: 2)

        #expect(store.setState(.admitting,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!third-destination:example.org",
                               item: refusedItem) == .capacityExceeded)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!first-destination:example.org",
                            item: firstItem) == .unknown)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!second-destination:example.org",
                            item: secondItem) == .admitted)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!third-destination:example.org",
                            item: refusedItem) == nil)
        #expect(store.setState(.admitting,
                               accountID: "@bob:example.org",
                               destinationRoomID: "!third-destination:example.org",
                               item: refusedItem) == .stored)
    }

    @Test
    func capacityAllowsMutatingExistingAdmissionsAndRemovalFreesSpace() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults, maximumEntryCount: 1)
        let firstItem = makeItem(eventID: "$first")
        let secondItem = makeItem(eventID: "$second")

        #expect(store.setState(.admitting,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: firstItem) == .stored)
        #expect(store.setState(.unknown,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: firstItem) == .stored)
        #expect(store.setState(.admitting,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: secondItem) == .capacityExceeded)
        #expect(store.state(accountID: "@alice:example.org",
                            destinationRoomID: "!destination:example.org",
                            item: firstItem) == .unknown)

        #expect(store.removeStates(accountID: "@alice:example.org",
                                   destinationRoomID: "!destination:example.org",
                                   items: [firstItem]))
        #expect(store.setState(.admitting,
                               accountID: "@alice:example.org",
                               destinationRoomID: "!destination:example.org",
                               item: secondItem) == .stored)
    }

    @Test
    func corruptLedgerFailsClosedWithoutReplacingUncertainAdmissions() throws {
        let testDefaults = try makeTestDefaults()
        defer { testDefaults.cleanup() }
        let accountID = "@alice:example.org"
        let destinationRoomID = "!destination:example.org"
        let admittedItem = makeItem(eventID: "$admitted")
        let newItem = makeItem(eventID: "$new")
        var store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)
        #expect(store.setState(.admitted,
                               accountID: accountID,
                               destinationRoomID: destinationRoomID,
                               item: admittedItem) == .stored)
        let domain = try #require(testDefaults.userDefaults.persistentDomain(forName: testDefaults.suiteName))
        let ledgerKey = try #require(domain.keys.first)
        let corruptLedger = Data("not-a-forwarding-ledger".utf8)
        testDefaults.userDefaults.set(corruptLedger, forKey: ledgerKey)
        #expect(testDefaults.userDefaults.synchronize())

        store = MessageForwardingLedgerStore(userDefaults: testDefaults.userDefaults)

        #expect(store.state(accountID: accountID,
                            destinationRoomID: destinationRoomID,
                            item: admittedItem) == .unknown)
        #expect(!store.removeStates(accountID: accountID,
                                    destinationRoomID: destinationRoomID,
                                    items: [admittedItem]))
        #expect(store.setState(.admitting,
                               accountID: accountID,
                               destinationRoomID: destinationRoomID,
                               item: newItem) == .persistenceFailed)
        #expect(testDefaults.userDefaults.data(forKey: ledgerKey) == corruptLedger)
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
