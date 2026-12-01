//
// Copyright 2025 Element Creations Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Dynamic
@testable import ElementX
import MatrixRustSDK
import MatrixRustSDKMocks
import Testing
import UserNotifications

struct NotificationContentBuilderTests {
    var notificationContentBuilder: NotificationContentBuilder
    var mediaProvider: MediaProviderMock
    var notificationContent: UNMutableNotificationContent
    
    init() {
        notificationContent = .init()
        let stringBuilder = RoomMessageEventStringBuilder(attributedStringBuilder: AttributedStringBuilder(mentionBuilder: PlainMentionBuilder()),
                                                          style: .plain)
        mediaProvider = MediaProviderMock(configuration: .init())
        notificationContentBuilder = NotificationContentBuilder(messageEventStringBuilder: stringBuilder,
                                                                notificationSoundName: UNNotificationSoundName("message.caf"),
                                                                callNotificationSoundName: UNNotificationSoundName("junchat-call.caf"),
                                                                userSession: NSEUserSessionMock(.init()))
    }
    
    @Test
    mutating func dmMessageNotification() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true))
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        // Checking if nil without using asObject always fails
        #expect(communicationContext.displayName.asObject == nil)
        #expect(communicationContext.sender.displayName == "Alice")
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID == nil)
        #expect(notificationContent.sound != nil)
        // Remember we remove the @ due to an iOS bug
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!test:matrix.org")
        #expect(notificationContent.attachments == [])
    }
    
    @Test
    mutating func dmMessageNotificationWithMention() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               hasMention: true))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        // Checking if nil without using asObject always fails
        #expect(communicationContext.displayName.asObject == nil)
        #expect(communicationContext.sender.displayName == L10n.notificationSenderMentionReply("Alice"))
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID == nil)
        #expect(notificationContent.sound != nil)
        // Remember we remove the @ due to an iOS bug
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!test:matrix.org")
        #expect(notificationContent.attachments == [])
    }
    
    @Test
    mutating func dmMessageNotificationWithThread() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               hasMention: false,
                                                               threadRootEventID: "thread"))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        #expect(communicationContext.displayName == L10n.commonThread)
        #expect(communicationContext.sender.displayName == "Alice")
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID != nil)
        #expect(notificationContent.sound != nil)
        // Remember we remove the @ due to an iOS bug
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!test:matrix.orgthread")
        #expect(notificationContent.attachments == [])
    }
    
    @Test
    mutating func dmMessageNotificationWithThreadAndMention() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               hasMention: true,
                                                               threadRootEventID: "thread"))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        #expect(communicationContext.displayName == L10n.commonThread)
        #expect(communicationContext.sender.displayName == L10n.notificationSenderMentionReply("Alice"))
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID != nil)
        #expect(notificationContent.sound != nil)
        // Remember we remove the @ due to an iOS bug
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!test:matrix.orgthread")
        #expect(notificationContent.attachments == [])
    }

    @Test
    mutating func roomMessageNotification() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!testroom:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 5,
                                                               isRoomDirect: false,
                                                               isRoomPrivate: false,
                                                               isNoisy: false))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        
        #expect(communicationContext.displayName == "General")
        #expect(communicationContext.sender.displayName == "Alice")
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID == nil)
        #expect(notificationContent.sound != nil)
        // Remember we remove the @ due to an iOS bug
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!testroom:matrix.org")
        #expect(notificationContent.attachments == [])
    }
    
    @Test
    mutating func roomMessageNotificationWithMention() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!testroom:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 5,
                                                               isRoomDirect: false,
                                                               isRoomPrivate: false,
                                                               isNoisy: true,
                                                               hasMention: true))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        #expect(communicationContext.displayName == "General")
        #expect(communicationContext.sender.displayName == L10n.notificationSenderMentionReply("Alice"))
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID == nil)
        #expect(notificationContent.sound != nil)
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!testroom:matrix.org")
        #expect(notificationContent.attachments == [])
    }

    @Test
    mutating func roomMessageNotificationWithThread() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!testroom:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 5,
                                                               isRoomDirect: false,
                                                               isRoomPrivate: false,
                                                               isNoisy: false,
                                                               threadRootEventID: "thread123"))
        
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        #expect(communicationContext.displayName == L10n.notificationThreadInRoom("General"))
        #expect(communicationContext.sender.displayName == "Alice")
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID != nil)
        #expect(notificationContent.sound != nil)
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!testroom:matrix.orgthread123")
        #expect(notificationContent.attachments == [])
    }

    @Test
    mutating func roomMessageNotificationWithThreadAndMention() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!testroom:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 5,
                                                               isRoomDirect: false,
                                                               isRoomPrivate: false,
                                                               isNoisy: true,
                                                               hasMention: true,
                                                               threadRootEventID: "thread123"))
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        let communicationContext = Dynamic(notificationContent, memberName: "communicationContext")
        #expect(communicationContext.displayName == L10n.notificationThreadInRoom("General"))
        #expect(communicationContext.sender.displayName == L10n.notificationSenderMentionReply("Alice"))
        #expect(notificationContent.body == "Hello world!")
        #expect(notificationContent.categoryIdentifier == NotificationConstants.Category.message)
        #expect(notificationContent.threadRootEventID != nil)
        #expect(notificationContent.sound != nil)
        #expect(notificationContent.threadIdentifier == "bob:matrix.org!testroom:matrix.orgthread123")
        #expect(notificationContent.attachments == [])
    }
    
    @Test
    mutating func callNotificationUsesSound() async {
        let event = TimelineEventSDKMock()
        event.eventIdUnderlyingReturnValue = UUID().uuidString
        event.contentReturnValue = TimelineEventContent.messageLike(content: MessageLikeEventContent.rtcNotification(notificationType: RtcNotificationType.ring,
                                                                                                                     expirationTs: 0,
                                                                                                                     callIntent: RtcCallIntent.audio))
        
        let notificationItem = NotificationItemProxyMock(.init(event: .timeline(event: event),
                                                               roomID: "!testroom:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: false))
        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)
        
        #expect(notificationContent.body == L10n.notificationIncomingCall)
        #expect(notificationContent.sound != nil)
    }

    @Test
    mutating func privacyControlledTextMessageUsesGenericPlaceholder() async {
        let notificationItem = NotificationItemProxyMock(.init(roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               isPrivacyControlled: true))

        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)

        #expect(notificationContent.body == UntranslatedL10n.notificationPrivacyControlledMessage)
        #expect(notificationContent.attachments.isEmpty)
        #expect(!mediaProvider.loadFileFromSourceFilenameCalled)
    }

    @Test
    mutating func privacyControlledImageMessageUsesGenericPlaceholderAndSkipsMediaAttachment() async throws {
        let mediaSource = try MediaSourceProxy(url: #require(URL(string: "mxc://matrix.org/secret-image")), mimeType: "image/png")
        let imageContent = ImageMessageContent(filename: "secret.png",
                                               caption: "secret caption",
                                               formattedCaption: nil,
                                               source: mediaSource.underlyingSource,
                                               info: nil)
        let event = TimelineEventSDKMock()
        event.eventIdUnderlyingReturnValue = UUID().uuidString
        event.contentReturnValue = .messageLike(content: .roomMessage(messageType: .image(content: imageContent), inReplyToEventId: nil))

        let notificationItem = NotificationItemProxyMock(.init(event: .timeline(event: event),
                                                               roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "Alice",
                                                               roomJoinedMembers: 2,
                                                               isRoomDirect: true,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               isPrivacyControlled: true))

        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)

        #expect(notificationContent.body == UntranslatedL10n.notificationPrivacyControlledMessage)
        #expect(notificationContent.attachments.isEmpty)
        #expect(!mediaProvider.loadFileFromSourceFilenameCalled)
    }

    @Test
    mutating func privacyControlledPollUsesGenericPlaceholder() async {
        let event = TimelineEventSDKMock()
        event.eventIdUnderlyingReturnValue = UUID().uuidString
        event.contentReturnValue = .messageLike(content: .poll(question: "Secret poll question?"))

        let notificationItem = NotificationItemProxyMock(.init(event: .timeline(event: event),
                                                               roomID: "!test:matrix.org",
                                                               receiverID: "@bob:matrix.org",
                                                               senderDisplayName: "Alice",
                                                               roomDisplayName: "General",
                                                               roomJoinedMembers: 4,
                                                               isRoomDirect: false,
                                                               isRoomPrivate: true,
                                                               isNoisy: true,
                                                               isPrivacyControlled: true))

        await notificationContentBuilder.process(notificationContent: &notificationContent,
                                                 notificationItem: notificationItem,
                                                 mediaProvider: mediaProvider)

        #expect(notificationContent.body == UntranslatedL10n.notificationPrivacyControlledMessage)
        #expect(notificationContent.attachments.isEmpty)
    }

    @Test
    func rawEventPrivacyMarkerDetectionMatchesUnsignedPrivacyFlag() {
        #expect(NotificationItemProxy.isPrivacyControlledRawEvent(#"{"unsigned":{"com.heyujk.junchat.privacy_mode":true,"com.heyujk.junchat.privacy_mode.read_based":true}}"#))
        #expect(NotificationItemProxy.isPrivacyControlledRawEvent(#"{"unsigned":{"com.heyujk.junchat.privacy_mode":true}}"#))
        #expect(!NotificationItemProxy.isPrivacyControlledRawEvent(#"{"unsigned":{"com.heyujk.junchat.privacy_mode":false}}"#))
        #expect(!NotificationItemProxy.isPrivacyControlledRawEvent(#"{"content":{"com.heyujk.junchat.privacy_mode":true}}"#))
        #expect(!NotificationItemProxy.isPrivacyControlledRawEvent(#"{"unsigned":{"com.heyujk.junchat.privacy_mode":"true"}}"#))
        #expect(!NotificationItemProxy.isPrivacyControlledRawEvent("not-json"))
    }
}
