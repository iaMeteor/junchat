//
// Copyright 2025 Element Creations Ltd.
// Copyright 2023-2025 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Combine
import CoreLocation
@testable import ElementX
import MapKit
import SwiftUI
import Testing

@MainActor
struct LocationSharingScreenViewModelTests {
    private var timelineProxy: TimelineProxyMock!
    private var viewModel: LocationSharingScreenViewModel!
    
    private var context: LocationSharingScreenViewModel.Context {
        viewModel.context
    }
    
    @Test
    mutating func userDidPan() {
        setupViewModel()
        #expect(context.viewState.isSharingUserLocation)
        #expect(context.showsUserLocationMode == .showAndFollow)
        context.send(viewAction: .userDidPan)
        #expect(!context.viewState.isSharingUserLocation)
        #expect(context.showsUserLocationMode == .show)
    }
    
    @Test
    mutating func centerOnUser() {
        setupViewModel()
        #expect(context.viewState.isSharingUserLocation)
        context.showsUserLocationMode = .show
        #expect(!context.viewState.isSharingUserLocation)
        context.send(viewAction: .centerToUser)
        #expect(context.viewState.isSharingUserLocation)
        #expect(context.showsUserLocationMode == .showAndFollow)
    }

    @Test
    func privacyControlledCodeBlockLocationAndTranslateSuppressCopyAndShare() async {
        let formattedCode = AttributedString("let secret = 42")
        let allowedBodyText = FormattedBodyText(attributedString: formattedCode)
        let privacyBodyText = FormattedBodyText(attributedString: formattedCode, isCopyAllowed: false)
        #expect(allowedBodyText.isCopyAllowed)
        #expect(!privacyBodyText.isCopyAllowed)

        let geoURI = GeoURI(latitude: 37.7749, longitude: -122.4194)
        let privacyLocationItem = LocationRoomTimelineItem(id: .event(uniqueID: .init("privacy-loc"), eventOrTransactionID: .eventID("$privacy-loc")),
                                                           timestamp: .mock,
                                                           isOutgoing: false,
                                                           isEditable: false,
                                                           canBeRepliedTo: true,
                                                           sender: .init(id: "@alice:server.com", displayName: "alice"),
                                                           content: .init(body: "Secret place", geoURI: geoURI, kind: .sender),
                                                           properties: .init(isPrivacyControlled: true))
        let normalLocationItem = LocationRoomTimelineItem(id: .event(uniqueID: .init("normal-loc"), eventOrTransactionID: .eventID("$normal-loc")),
                                                          timestamp: .mock,
                                                          isOutgoing: false,
                                                          isEditable: false,
                                                          canBeRepliedTo: true,
                                                          sender: .init(id: "@alice:server.com", displayName: "alice"),
                                                          content: .init(body: "Public place", geoURI: geoURI, kind: .sender),
                                                          properties: .init(isPrivacyControlled: false))
        let privacyTextItem = TextRoomTimelineItem(id: .event(uniqueID: .init("privacy-translate"), eventOrTransactionID: .eventID("$privacy-translate")),
                                                   timestamp: .mock,
                                                   isOutgoing: false,
                                                   isEditable: false,
                                                   canBeRepliedTo: true,
                                                   sender: .init(id: "@alice:server.com", displayName: "alice"),
                                                   content: .init(body: "Confidential body"),
                                                   properties: .init(isPrivacyControlled: true))
        let normalTextItem = TextRoomTimelineItem(id: .event(uniqueID: .init("normal-translate"), eventOrTransactionID: .eventID("$normal-translate")),
                                                  timestamp: .mock,
                                                  isOutgoing: false,
                                                  isEditable: false,
                                                  canBeRepliedTo: true,
                                                  sender: .init(id: "@alice:server.com", displayName: "alice"),
                                                  content: .init(body: "Public body"),
                                                  properties: .init(isPrivacyControlled: false))

        let timelineController = MockTimelineController(timelineItems: [privacyLocationItem, normalLocationItem, privacyTextItem, normalTextItem])
        let handler = TimelineInteractionHandler(roomProxy: JoinedRoomProxyMock(.init(name: "")),
                                                 timelineController: timelineController,
                                                 userSession: UserSessionMock(.init()),
                                                 mediaPlayerProvider: MediaPlayerProviderMock(),
                                                 voiceMessageRecorder: VoiceMessageRecorderMock(),
                                                 userIndicatorController: UserIndicatorControllerMock.default,
                                                 appMediator: AppMediatorMock.default,
                                                 appSettings: ServiceLocator.shared.settings,
                                                 analyticsService: ServiceLocator.shared.analytics,
                                                 emojiProvider: EmojiProvider(appSettings: ServiceLocator.shared.settings),
                                                 linkMetadataProvider: LinkMetadataProvider(),
                                                 timelineControllerFactory: TimelineControllerFactoryMock(.init()))

        let privacyTapAction = await handler.processItemTap(privacyLocationItem)
        guard case .displayLocation(let privacyLocationData) = privacyTapAction else {
            Issue.record("Expected displayLocation for privacy location item")
            return
        }
        #expect(privacyLocationData.isPrivacyControlled)
        let privacyLocationViewState = LocationSharingScreenViewState(interactionMode: .viewStatic(privacyLocationData),
                                                                      mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                                      ownUserID: "@me:server.com")
        #expect(!privacyLocationViewState.canShareLocation)

        let normalTapAction = await handler.processItemTap(normalLocationItem)
        guard case .displayLocation(let normalLocationData) = normalTapAction else {
            Issue.record("Expected displayLocation for normal location item")
            return
        }
        #expect(!normalLocationData.isPrivacyControlled)
        let normalLocationViewState = LocationSharingScreenViewState(interactionMode: .viewStatic(normalLocationData),
                                                                     mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                                     ownUserID: "@me:server.com")
        #expect(normalLocationViewState.canShareLocation)

        var translatedTexts = [String]()
        let cancellable = handler.actions.sink { action in
            if case .showTranslation(let text) = action {
                translatedTexts.append(text)
            }
        }
        handler.handleTimelineItemMenuAction(.translate, itemID: privacyTextItem.id)
        handler.handleTimelineItemMenuAction(.translate, itemID: normalTextItem.id)
        #expect(translatedTexts == ["Public body"])
        withExtendedLifetime(cancellable) { }
    }
    
    @Test
    mutating func centerOnUserWithoutAuthorization() {
        setupViewModel()
        context.showsUserLocationMode = .hide
        context.isLocationAuthorized = nil
        context.send(viewAction: .centerToUser)
        #expect(context.showsUserLocationMode == .showAndFollow)
    }
    
    @Test
    mutating func centerOnUserWithDeniedAuthorization() {
        setupViewModel()
        context.isLocationAuthorized = false
        context.showsUserLocationMode = .hide
        context.send(viewAction: .centerToUser)
        #expect(context.showsUserLocationMode != .showAndFollow)
        #expect(context.alertInfo != nil)
    }
    
    @Test
    mutating func errorMapping() {
        setupViewModel()
        let mapError = AlertInfo(alertID: .mapError(.failedLoadingMap))
        #expect(mapError.title == L10n.errorFailedLoadingMap(InfoPlistReader.main.bundleDisplayName))
        let locationError = AlertInfo(alertID: .mapError(.failedLocatingUser))
        #expect(locationError.title == L10n.errorFailedLocatingUser(InfoPlistReader.main.bundleDisplayName))
        let AuthorizationError = AlertInfo(alertID: .missingAuthorization)
        #expect(AuthorizationError.message == L10n.dialogPermissionLocationDescriptionIos(InfoPlistReader.main.bundleDisplayName))
    }

    @Test
    mutating func sendUserLocation() async throws {
        setupViewModel()
        context.mapCenterLocation = .init(latitude: 0, longitude: 0)
        context.geolocationUncertainty = 10
        
        let deferred = deferFulfillment(viewModel.actions) { $0 == .close }
        
        try await confirmation { confirmation in
            timelineProxy.sendLocationBodyGeoURIDescriptionZoomLevelAssetTypeClosure = { _, geoURI, _, _, assetType in
                #expect(geoURI.uncertainty == 10)
                #expect(assetType == .sender)
                confirmation()
                return .success(())
            }
            
            context.send(viewAction: .selectLocation)
            
            try await deferred.fulfill()
        }
    }

    @Test
    mutating func sendPickedLocation() async throws {
        setupViewModel()
        context.mapCenterLocation = .init(latitude: 0, longitude: 0)
        context.isLocationAuthorized = nil
        context.geolocationUncertainty = 10

        let deferred = deferFulfillment(viewModel.actions) { $0 == .close }
        
        try await confirmation { confirmation in
            timelineProxy.sendLocationBodyGeoURIDescriptionZoomLevelAssetTypeClosure = { _, geoURI, _, _, assetType in
                #expect(geoURI.uncertainty == nil)
                #expect(assetType == .pin)
                confirmation()
                return .success(())
            }
            
            context.send(viewAction: .selectLocation)
            
            try await deferred.fulfill()
        }
    }
    
    // MARK: - isLocationLoading Tests

    @Test
    mutating func isLocationLoadingInPickerModeWithAuthorizationNotDetermined() {
        setupViewModel()
        context.isLocationAuthorized = nil
        context.hasLoadedUserLocation = false
        #expect(context.viewState.isLocationLoading)
    }

    @Test
    mutating func isLocationLoadingInPickerModeWithAuthorizationGranted() {
        setupViewModel()
        context.isLocationAuthorized = true
        context.hasLoadedUserLocation = false
        #expect(context.viewState.isLocationLoading)
    }

    @Test
    mutating func isLocationNotLoadingInPickerModeWhenLocationLoaded() {
        setupViewModel()
        context.isLocationAuthorized = true
        context.hasLoadedUserLocation = true
        #expect(!context.viewState.isLocationLoading)
    }

    @Test
    mutating func isLocationNotLoadingInPickerModeWhenAuthorizationDenied() {
        setupViewModel()
        context.isLocationAuthorized = false
        context.hasLoadedUserLocation = false
        #expect(!context.viewState.isLocationLoading)
    }

    @Test
    mutating func isLocationNotLoadingInNonPickerModeWithAuthorizationNotDetermined() {
        let aliceShare = makeLiveLocationShare(userID: "@alice:matrix.org")
        let sender = TimelineItemSender(id: "@alice:matrix.org", displayName: "Alice")
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([aliceShare])
        setupViewModelForViewLive(sender: sender, initialShare: aliceShare, liveLocationsSubject: liveLocationsSubject)
        context.isLocationAuthorized = nil
        context.hasLoadedUserLocation = false
        #expect(!context.viewState.isLocationLoading)
    }
    
    @Test
    mutating func isLocationLoadingInNonPickerModeWithAuthorizationGiven() {
        let aliceShare = makeLiveLocationShare(userID: "@alice:matrix.org")
        let sender = TimelineItemSender(id: "@alice:matrix.org", displayName: "Alice")
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([aliceShare])
        setupViewModelForViewLive(sender: sender, initialShare: aliceShare, liveLocationsSubject: liveLocationsSubject)
        context.isLocationAuthorized = true
        context.hasLoadedUserLocation = false
        #expect(context.viewState.isLocationLoading)
    }

    // MARK: - Live Location Authorization Tests
    
    @Test
    mutating func startLiveLocationWithDeniedAuthorization() {
        setupViewModel(liveLocationManagerConfiguration: .init(authorizationStatus: .denied))
        context.send(viewAction: .startLiveLocation)
        #expect(context.alertInfo?.id == .missingAlwaysAuthorization)
    }
    
    @Test
    mutating func startLiveLocationWithRestrictedAuthorization() {
        setupViewModel(liveLocationManagerConfiguration: .init(authorizationStatus: .restricted))
        context.send(viewAction: .startLiveLocation)
        #expect(context.alertInfo?.id == .missingAlwaysAuthorization)
    }
    
    @Test
    mutating func startLiveLocationWithWhenInUseAuthorizationShowsDisclaimer() {
        setupViewModel(liveLocationManagerConfiguration: .init(authorizationStatus: .authorizedWhenInUse,
                                                               requestAlwaysAuthorizationIfPossibleReturnValue: false))
        context.send(viewAction: .startLiveLocation)
        #expect(context.alertInfo?.id == .liveLocationDisclaimer)
    }
    
    @Test
    mutating func startLiveLocationWithWhenInUseAuthorizationDoesNotRequestAlwaysAuthorization() {
        let liveLocationManagerMock = LiveLocationManagerMock(.init(authorizationStatus: .authorizedWhenInUse))
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        
        context.send(viewAction: .startLiveLocation)
        
        #expect(!liveLocationManagerMock.requestAlwaysAuthorizationIfPossibleCalled)
    }
    
    @Test
    mutating func startLiveLocationWithNotDeterminedAuthorizationTransitionsToWhenInUse() async {
        let authorizationStatusSubject = CurrentValueSubject<CLAuthorizationStatus, Never>(.notDetermined)
        let liveLocationManagerMock = LiveLocationManagerMock(.init())
        liveLocationManagerMock.underlyingAuthorizationStatus = .init(authorizationStatusSubject)
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        
        context.send(viewAction: .startLiveLocation)
        
        // No alert yet — waiting for the map view to resolve the status to whenInUse.
        #expect(context.alertInfo == nil)
        
        let deferred = deferFulfillment(context.observe(\.alertInfo)) { $0?.id == .liveLocationDisclaimer }
        authorizationStatusSubject.send(.authorizedWhenInUse)
        try? await deferred.fulfill()
        
        #expect(context.alertInfo?.id == .liveLocationDisclaimer)
        #expect(!liveLocationManagerMock.requestAlwaysAuthorizationIfPossibleCalled)
    }
    
    // MARK: - Live Location Start Flow Tests

    @Test
    mutating func startLiveLocationShowsDisclaimer() {
        setupViewModel(liveLocationManagerConfiguration: .init(authorizationStatus: .authorizedAlways))
        context.send(viewAction: .startLiveLocation)
        #expect(context.alertInfo?.id == .liveLocationDisclaimer)
    }

    @Test
    mutating func startLiveLocationDisclaimerDeclineSkipsStart() {
        let liveLocationManagerMock = LiveLocationManagerMock(.init(authorizationStatus: .authorizedAlways))
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        context.send(viewAction: .startLiveLocation)
        context.alertInfo?.primaryButton.action?()
        #expect(!liveLocationManagerMock.startLiveLocationRoomIDDurationCalled)
    }

    @Test
    mutating func startLiveLocationDisclaimerAcceptShowsDurationPicker() async throws {
        setupViewModel(liveLocationManagerConfiguration: .init(authorizationStatus: .authorizedAlways))
        context.send(viewAction: .startLiveLocation)
        #expect(context.alertInfo?.id == .liveLocationDisclaimer)
        let deferred = deferFulfillment(context.observe(\.alertInfo)) { $0?.id == .liveLocationDurationSelection }
        context.alertInfo?.secondaryButton?.action?()
        try await deferred.fulfill()
    }

    @Test
    mutating func startLiveLocationDurationPickerCancelSkipsStart() async throws {
        let liveLocationManagerMock = LiveLocationManagerMock(.init(authorizationStatus: .authorizedAlways))
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        context.send(viewAction: .startLiveLocation)
        let deferred = deferFulfillment(context.observe(\.alertInfo)) { $0?.id == .liveLocationDurationSelection }
        context.alertInfo?.secondaryButton?.action?()
        try await deferred.fulfill()
        context.alertInfo?.primaryButton.action?()
        #expect(!liveLocationManagerMock.startLiveLocationRoomIDDurationCalled)
    }

    @Test
    mutating func startLiveLocationSuccess() async throws {
        let liveLocationManagerMock = LiveLocationManagerMock(.init(authorizationStatus: .authorizedAlways))
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        context.send(viewAction: .startLiveLocation)
        let durationPicker = deferFulfillment(context.observe(\.alertInfo)) { $0?.id == .liveLocationDurationSelection }
        context.alertInfo?.secondaryButton?.action?()
        try await durationPicker.fulfill()

        let deferred = deferFulfillment(viewModel.actions) { $0 == .close }
        context.alertInfo?.verticalButtons?.first?.action?()
        try await deferred.fulfill()

        #expect(liveLocationManagerMock.startLiveLocationRoomIDDurationCalled)
        let arguments = try #require(liveLocationManagerMock.startLiveLocationRoomIDDurationReceivedArguments)
        #expect(arguments.duration == .seconds(60 * 15))
    }

    @Test
    mutating func startLiveLocationFailureDoesNotClose() async throws {
        let liveLocationManagerMock = LiveLocationManagerMock(.init(authorizationStatus: .authorizedAlways))
        liveLocationManagerMock.startLiveLocationRoomIDDurationReturnValue = .failure(.startFailed)
        setupViewModel(liveLocationManagerMock: liveLocationManagerMock)
        context.send(viewAction: .startLiveLocation)
        let durationPicker = deferFulfillment(context.observe(\.alertInfo)) { $0?.id == .liveLocationDurationSelection }
        context.alertInfo?.secondaryButton?.action?()
        try await durationPicker.fulfill()

        let deferredFailure = deferFailure(viewModel.actions, timeout: .seconds(1)) { $0 == .close }
        context.alertInfo?.verticalButtons?.first?.action?()
        try await deferredFailure.fulfill()
    }

    // MARK: - Live Location Share Update Tests

    @Test
    mutating func viewLiveInitialSenderShownCorrectly() {
        let aliceShare = makeLiveLocationShare(userID: "@alice:matrix.org", latitude: 51.5, longitude: -0.1)
        let sender = TimelineItemSender(id: "@alice:matrix.org", displayName: "Alice")
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([aliceShare])

        setupViewModelForViewLive(sender: sender, initialShare: aliceShare, liveLocationsSubject: liveLocationsSubject)

        // Initial state is synchronously set from the interaction mode before the async subscription runs.
        let annotations = context.viewState.annotations
        #expect(annotations.count == 1)
        let annotation = annotations.first
        #expect(annotation?.id == "@alice:matrix.org")
        #expect(annotation?.coordinate.latitude == 51.5)
        #expect(annotation?.coordinate.longitude == -0.1)
        #expect(annotation?.kind == .liveUser(.init(userID: "@alice:matrix.org", displayName: "Alice")))
    }

    @Test
    mutating func viewLiveReceivesAdditionalLocationUpdates() async throws {
        let aliceShare = makeLiveLocationShare(userID: "@alice:matrix.org", latitude: 51.5, longitude: -0.1)
        let sender = TimelineItemSender(id: "@alice:matrix.org", displayName: "Alice")
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([aliceShare])

        setupViewModelForViewLive(sender: sender, initialShare: aliceShare, liveLocationsSubject: liveLocationsSubject)

        let bobShare = makeLiveLocationShare(userID: "@bob:matrix.org", latitude: 48.8, longitude: 2.3)
        let charlieShare = makeLiveLocationShare(userID: "@charlie:matrix.org", latitude: 40.7, longitude: -74.0)

        let deferred = deferFulfillment(context.observe(\.viewState.annotations)) { $0.count == 3 }
        liveLocationsSubject.send([aliceShare, bobShare, charlieShare])
        try await deferred.fulfill()

        let annotations = context.viewState.annotations
        #expect(annotations.count == 3)
        let annotationIDs = Set(annotations.map(\.id))
        #expect(annotationIDs == ["@alice:matrix.org", "@bob:matrix.org", "@charlie:matrix.org"])
        #expect(annotations.first { $0.id == "@alice:matrix.org" }?.coordinate.latitude == 51.5)
        #expect(annotations.first { $0.id == "@bob:matrix.org" }?.coordinate.latitude == 48.8)
        #expect(annotations.first { $0.id == "@charlie:matrix.org" }?.coordinate.latitude == 40.7)
    }

    @Test
    mutating func viewLiveProfilesResolvedFromRoomMembers() async throws {
        let aliceShare = makeLiveLocationShare(userID: "@alice:matrix.org", latitude: 51.5, longitude: -0.1)
        let sender = TimelineItemSender(id: "@alice:matrix.org", displayName: "Alice")
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([aliceShare])

        setupViewModelForViewLive(sender: sender, initialShare: aliceShare, liveLocationsSubject: liveLocationsSubject)

        let bobShare = makeLiveLocationShare(userID: "@bob:matrix.org", latitude: 48.8, longitude: 2.3)
        let charlieShare = makeLiveLocationShare(userID: "@charlie:matrix.org", latitude: 40.7, longitude: -74.0)

        let deferred = deferFulfillment(context.observe(\.viewState.annotations)) { $0.count == 3 }
        liveLocationsSubject.send([aliceShare, bobShare, charlieShare])
        try await deferred.fulfill()

        // Annotation marker kinds should carry profiles resolved from room members.
        let annotations = context.viewState.annotations
        #expect(annotations.first { $0.id == "@alice:matrix.org" }?.kind == .liveUser(.init(userID: "@alice:matrix.org", displayName: "Alice")))
        #expect(annotations.first { $0.id == "@bob:matrix.org" }?.kind == .liveUser(.init(userID: "@bob:matrix.org", displayName: "Bob")))
        #expect(annotations.first { $0.id == "@charlie:matrix.org" }?.kind == .liveUser(.init(userID: "@charlie:matrix.org", displayName: "Charlie")))
    }

    @Test
    mutating func viewLiveFromBannerAwaitsFirstShareThenCentersOnIt() async throws {
        // Simulates opening from the banner: no sender info and no initial share are available yet.
        // The VM should wait for the first live location update and then center on the first share,
        // which is assumed to belong to the own user.
        let liveLocationsSubject = CurrentValueSubject<[LiveLocationShare], Never>([])

        let liveLocationServiceMock = RoomLiveLocationServiceMock()
        liveLocationServiceMock.liveLocationsPublisher = liveLocationsSubject.asCurrentValuePublisher()

        let roomProxyMock = JoinedRoomProxyMock(.init(members: .allMembers))
        roomProxyMock.makeLiveLocationServiceReturnValue = liveLocationServiceMock

        viewModel = LocationSharingScreenViewModel(interactionMode: .viewLive(sender: nil, initialLiveLocationShare: nil),
                                                   mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                   roomProxy: roomProxyMock,
                                                   timelineController: MockTimelineController(timelineProxy: TimelineProxyMock(.init())),
                                                   liveLocationManager: LiveLocationManagerMock(.init()),
                                                   analytics: ServiceLocator.shared.analytics,
                                                   userIndicatorController: UserIndicatorControllerMock(),
                                                   mediaProvider: MediaProviderMock(configuration: .init()))

        // Initially no annotations, but the map has a stable fallback center until the first share arrives.
        #expect(context.viewState.annotations.isEmpty)
        #expect(context.mapCenterLocation == context.viewState.initialMapCenter)

        // Once the first update arrives, the VM populates annotations and centers the map on the first share.
        let ownUserShare = makeLiveLocationShare(userID: RoomMemberProxyMock.mockMe.userID, latitude: 51.5, longitude: -0.1)
        let deferred = deferFulfillment(context.observe(\.viewState.annotations)) { !$0.isEmpty }
        liveLocationsSubject.send([ownUserShare])
        try await deferred.fulfill()

        #expect(context.viewState.annotations.count == 1)
        #expect(context.viewState.annotations.first?.id == RoomMemberProxyMock.mockMe.userID)
        #expect(context.viewState.annotations.first?.coordinate.latitude == 51.5)
        #expect(context.viewState.annotations.first?.coordinate.longitude == -0.1)

        // The map should have been centered on the first received share's coordinates.
        #expect(context.mapCenterLocation?.latitude == 51.5)
        #expect(context.mapCenterLocation?.longitude == -0.1)
    }

    // MARK: - Private

    private mutating func setupViewModel(liveLocationManagerConfiguration: LiveLocationManagerMock.Configuration = .init()) {
        timelineProxy = TimelineProxyMock(.init())
        viewModel = LocationSharingScreenViewModel(interactionMode: .picker,
                                                   mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                   roomProxy: JoinedRoomProxyMock(.init()),
                                                   timelineController: MockTimelineController(timelineProxy: timelineProxy),
                                                   liveLocationManager: LiveLocationManagerMock(liveLocationManagerConfiguration),
                                                   analytics: ServiceLocator.shared.analytics,
                                                   userIndicatorController: UserIndicatorControllerMock(),
                                                   mediaProvider: MediaProviderMock(configuration: .init()))
        viewModel.state.bindings.isLocationAuthorized = true
    }
    
    private mutating func setupViewModel(liveLocationManagerMock: LiveLocationManagerMock) {
        timelineProxy = TimelineProxyMock(.init())
        viewModel = LocationSharingScreenViewModel(interactionMode: .picker,
                                                   mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                   roomProxy: JoinedRoomProxyMock(.init()),
                                                   timelineController: MockTimelineController(timelineProxy: timelineProxy),
                                                   liveLocationManager: liveLocationManagerMock,
                                                   analytics: ServiceLocator.shared.analytics,
                                                   userIndicatorController: UserIndicatorControllerMock(),
                                                   mediaProvider: MediaProviderMock(configuration: .init()))
        viewModel.state.bindings.isLocationAuthorized = true
    }

    private mutating func setupViewModelForViewLive(sender: TimelineItemSender,
                                                    initialShare: LiveLocationShare,
                                                    liveLocationsSubject: CurrentValueSubject<[LiveLocationShare], Never>,
                                                    members: [RoomMemberProxyMock] = .allMembers) {
        let liveLocationServiceMock = RoomLiveLocationServiceMock()
        liveLocationServiceMock.liveLocationsPublisher = liveLocationsSubject.asCurrentValuePublisher()

        let roomProxyMock = JoinedRoomProxyMock(.init(members: members))
        roomProxyMock.makeLiveLocationServiceReturnValue = liveLocationServiceMock

        viewModel = LocationSharingScreenViewModel(interactionMode: .viewLive(sender: sender, initialLiveLocationShare: initialShare),
                                                   mapURLBuilder: ServiceLocator.shared.settings.mapTilerConfiguration,
                                                   roomProxy: roomProxyMock,
                                                   timelineController: MockTimelineController(timelineProxy: TimelineProxyMock(.init())),
                                                   liveLocationManager: LiveLocationManagerMock(.init()),
                                                   analytics: ServiceLocator.shared.analytics,
                                                   userIndicatorController: UserIndicatorControllerMock(),
                                                   mediaProvider: MediaProviderMock(configuration: .init()))
    }

    private func makeLiveLocationShare(userID: String, latitude: Double = 0.0, longitude: Double = 0.0) -> LiveLocationShare {
        LiveLocationShare(userID: userID,
                          geoURI: .init(latitude: latitude, longitude: longitude),
                          timestamp: .distantPast,
                          timeoutDate: .distantFuture)
    }
}

@MainActor
struct JunchatMapKitMapViewTests {
    @Test
    func updateUserLocationModeDoesNotQueryAuthorizationOnEverySwiftUIUpdate() {
        let locationManager = JunchatMapKitLocationManagerMock(authorizationStatus: .authorizedWhenInUse)
        let mapView = MKMapView(frame: .zero)
        let coordinator = JunchatMapKitMapView.Coordinator(makeMapView(showing: .show), locationManager: locationManager)
        
        #expect(locationManager.authorizationStatusCallCount == 1)
        
        coordinator.updateUserLocationMode(on: mapView)
        coordinator.updateUserLocationMode(on: mapView)
        
        #expect(locationManager.authorizationStatusCallCount == 1)
        #expect(locationManager.startUpdatingLocationCallCount == 1)
    }
    
    @Test
    func updateUserLocationModeRequestsLocationAuthorizationOnlyOnce() {
        let locationManager = JunchatMapKitLocationManagerMock(authorizationStatus: .notDetermined)
        let mapView = MKMapView(frame: .zero)
        let coordinator = JunchatMapKitMapView.Coordinator(makeMapView(showing: .showAndFollow), locationManager: locationManager)
        
        coordinator.updateUserLocationMode(on: mapView)
        coordinator.updateUserLocationMode(on: mapView)
        
        #expect(locationManager.authorizationStatusCallCount == 1)
        #expect(locationManager.requestWhenInUseAuthorizationCallCount == 1)
        #expect(locationManager.startUpdatingLocationCallCount == 0)
    }
    
    @Test
    func updateUserLocationModeDoesNotReadLocationSynchronouslyWithoutDelegateLocation() {
        let locationManager = JunchatMapKitLocationManagerMock(authorizationStatus: .authorizedWhenInUse)
        let mapView = MKMapView(frame: .zero)
        let coordinator = JunchatMapKitMapView.Coordinator(makeMapView(showing: .showAndFollow), locationManager: locationManager)
        
        coordinator.updateUserLocationMode(on: mapView)
        coordinator.updateUserLocationMode(on: mapView)
        
        #expect(locationManager.locationCallCount == 0)
    }
    
    @Test
    func updateUserLocationModeStopsLoadingIfInitialLocationDoesNotArrive() async throws {
        let locationManager = JunchatMapKitLocationManagerMock(authorizationStatus: .authorizedWhenInUse)
        let mapView = MKMapView(frame: .zero)
        let mode = BindingBox<ShowUserLocationMode>(.showAndFollow)
        let hasLoadedUserLocation = BindingBox(false)
        let coordinator = JunchatMapKitMapView.Coordinator(makeMapView(showing: mode,
                                                                       hasLoadedUserLocation: hasLoadedUserLocation),
                                                           locationManager: locationManager,
                                                           locationFallbackDelay: 0.01)
        
        coordinator.updateUserLocationMode(on: mapView)
        
        try await Task.sleep(for: .milliseconds(50))
        
        #expect(hasLoadedUserLocation.value)
        #expect(mode.value == .show)
    }
    
    @Test
    func updateUserLocationModeDoesNotRecenterSameUserLocationOnEverySwiftUIUpdate() {
        let locationManager = JunchatMapKitLocationManagerMock(authorizationStatus: .authorizedWhenInUse)
        let mapView = MKMapView(frame: .zero)
        let center = BindingBox<CLLocationCoordinate2D?>(nil)
        let coordinator = JunchatMapKitMapView.Coordinator(makeMapView(showing: BindingBox(.showAndFollow),
                                                                       mapCenter: center,
                                                                       hasLoadedUserLocation: BindingBox(false)),
                                                           locationManager: locationManager,
                                                           locationFallbackDelay: 0)
        
        coordinator.updateUserLocationMode(on: mapView)
        coordinator.locationManager(CLLocationManager(), didUpdateLocations: [CLLocation(latitude: 23.1291, longitude: 113.2644)])
        let setCountAfterFirstLocation = center.setCount
        
        coordinator.updateUserLocationMode(on: mapView)
        coordinator.updateUserLocationMode(on: mapView)
        
        #expect(center.setCount == setCountAfterFirstLocation)
    }
    
    private func makeMapView(showing mode: ShowUserLocationMode) -> JunchatMapKitMapView {
        makeMapView(showing: BindingBox(mode), hasLoadedUserLocation: BindingBox(false))
    }
    
    private func makeMapView(showing mode: BindingBox<ShowUserLocationMode>,
                             hasLoadedUserLocation: BindingBox<Bool>) -> JunchatMapKitMapView {
        makeMapView(showing: mode, mapCenter: BindingBox<CLLocationCoordinate2D?>(nil), hasLoadedUserLocation: hasLoadedUserLocation)
    }
    
    private func makeMapView(showing mode: BindingBox<ShowUserLocationMode>,
                             mapCenter center: BindingBox<CLLocationCoordinate2D?>,
                             hasLoadedUserLocation: BindingBox<Bool>) -> JunchatMapKitMapView {
        let isLocationAuthorized = BindingBox<Bool?>(nil)
        let geolocationUncertainty = BindingBox<CLLocationAccuracy?>(nil)
        
        return JunchatMapKitMapView(options: .init(zoomLevel: 15,
                                                   initialZoomLevel: 10,
                                                   mapCenter: .init(latitude: 22.3193, longitude: 114.1694)),
                                    mediaProvider: nil,
                                    showsUserLocationMode: mode.binding,
                                    mapCenterCoordinate: center.binding,
                                    hasLoadedUserLocation: hasLoadedUserLocation.binding,
                                    isLocationAuthorized: isLocationAuthorized.binding,
                                    geolocationUncertainty: geolocationUncertainty.binding)
    }
}

private final class BindingBox<Value> {
    var value: Value
    private(set) var setCount = 0
    
    init(_ value: Value) {
        self.value = value
    }
    
    var binding: Binding<Value> {
        Binding(get: { self.value }, set: {
            self.setCount += 1
            self.value = $0
        })
    }
}

private final class JunchatMapKitLocationManagerMock: JunchatMapKitLocationManagerProtocol {
    weak var delegate: CLLocationManagerDelegate?
    
    private let underlyingAuthorizationStatus: CLAuthorizationStatus
    private let underlyingLocation: CLLocation?
    
    private(set) var authorizationStatusCallCount = 0
    private(set) var locationCallCount = 0
    private(set) var requestWhenInUseAuthorizationCallCount = 0
    private(set) var startUpdatingLocationCallCount = 0
    private(set) var stopUpdatingLocationCallCount = 0
    
    var authorizationStatus: CLAuthorizationStatus {
        authorizationStatusCallCount += 1
        return underlyingAuthorizationStatus
    }
    
    var location: CLLocation? {
        locationCallCount += 1
        return underlyingLocation
    }
    
    init(authorizationStatus: CLAuthorizationStatus, location: CLLocation? = nil) {
        underlyingAuthorizationStatus = authorizationStatus
        underlyingLocation = location
    }
    
    func requestWhenInUseAuthorization() {
        requestWhenInUseAuthorizationCallCount += 1
    }
    
    func startUpdatingLocation() {
        startUpdatingLocationCallCount += 1
    }
    
    func stopUpdatingLocation() {
        stopUpdatingLocationCallCount += 1
    }
}
