//
// Copyright 2026 Wenyidao Technology (Guangzhou) Co., Ltd.
//

import Combine
@testable import ElementX
import Testing

@MainActor
struct AppCoordinatorVersionTests {
    @Test
    func migrationVersionAcceptsAppStoreTwoComponentVersions() throws {
        let version = try #require(AppCoordinator.migrationVersion(from: "1.5"))
        
        #expect(version.description == "1.5.0")
    }
    
    @Test
    func migrationVersionKeepsSemverVersions() throws {
        let version = try #require(AppCoordinator.migrationVersion(from: "1.5.1"))
        
        #expect(version.description == "1.5.1")
    }
    
    @Test
    func migrationVersionRejectsNonNumericVersions() {
        #expect(AppCoordinator.migrationVersion(from: "review-build") == nil)
    }
}

@MainActor
struct AppSignOutCoordinatorTests {
    @Test
    func emergencyDisableWithoutActiveSessionCompletesSignOutAndDisablesAppLockWithoutCrashing() async {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        #expect(stateMachine.state == .signedOut)

        var disableCallCount = 0
        var completedWithDisableAppLock: Bool?
        stateMachine.addTransitionHandler { context in
            switch (context.fromState, context.event, context.toState) {
            case (_, .signOut(let isSoft, _), .signingOut):
                // Mirrors AppCoordinator.logout(isSoft:) when userSession == nil.
                Task { @MainActor in
                    stateMachine.processEvent(isSoft ? .showSoftLogout : .completedSigningOut)
                }
            case (.signingOut(_, let disableAppLock), .completedSigningOut, .signedOut):
                completedWithDisableAppLock = disableAppLock
            default:
                break
            }
        }

        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { false },
                                                disableOwnAccountForEmergencyPIN: {
                                                    disableCallCount += 1
                                                    return .success(())
                                                })

        let task = coordinator.handleEmergencyDisableAndForceLogout()
        await task.value
        await Task.yield()

        #expect(disableCallCount == 0)
        #expect(stateMachine.state == .signedOut)
        #expect(completedWithDisableAppLock == true)
    }

    @Test(arguments: [true, false])
    func authErrorDuringEmergencyDisableIsSerializedAndPreservesForcedFullSignOut(isSoftLogout: Bool) async {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        stateMachine.processEvent(.createdUserSession)
        #expect(stateMachine.state == .signedIn)

        var signOutTransitions = [(isSoft: Bool, disableAppLock: Bool)]()
        stateMachine.addTransitionHandler { context in
            if case .signingOut(let isSoft, let disableAppLock) = context.toState {
                signOutTransitions.append((isSoft: isSoft, disableAppLock: disableAppLock))
            }
        }

        var resumeDisable: CheckedContinuation<Void, Never>?
        var disableStarted = false
        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { true },
                                                disableOwnAccountForEmergencyPIN: {
                                                    disableStarted = true
                                                    await withCheckedContinuation { resumeDisable = $0 }
                                                    return .success(())
                                                })

        let task = coordinator.handleEmergencyDisableAndForceLogout()
        for _ in 0..<20 where !disableStarted {
            await Task.yield()
        }
        #expect(disableStarted)
        #expect(coordinator.isEmergencyDisableInProgress)

        // SDK emits auth error while server is disabling the account.
        coordinator.handleAuthError(isSoftLogout: isSoftLogout)

        // Must NOT start signing out concurrently while emergency disable is in flight.
        #expect(signOutTransitions.isEmpty)
        #expect(stateMachine.state == .signedIn)

        resumeDisable?.resume()
        await task.value

        #expect(signOutTransitions.count == 1)
        #expect(signOutTransitions.first?.isSoft == false)
        #expect(signOutTransitions.first?.disableAppLock == true)
        #expect(stateMachine.state == .signingOut(isSoft: false, disableAppLock: true))
    }

    @Test
    func emergencySignOutUpgradesInFlightAuthErrorLogoutAndCannotBeDowngraded() async {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        stateMachine.processEvent(.createdUserSession)

        var completedDisableAppLock: Bool?
        stateMachine.addTransitionHandler { context in
            if case (.signingOut(_, let disableAppLock), .completedSigningOut, .signedOut) = (context.fromState, context.event, context.toState) {
                completedDisableAppLock = disableAppLock
            }
        }

        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { true },
                                                disableOwnAccountForEmergencyPIN: { .success(()) })

        coordinator.handleAuthError(isSoftLogout: false)
        #expect(stateMachine.state == .signingOut(isSoft: false, disableAppLock: false))

        let emergencyTask = coordinator.handleEmergencyDisableAndForceLogout()
        await emergencyTask.value
        #expect(stateMachine.state == .signingOut(isSoft: false, disableAppLock: true))

        // A late soft-logout auth error must not downgrade isSoft or disableAppLock.
        coordinator.handleAuthError(isSoftLogout: true)
        stateMachine.processEvent(.signOut(isSoft: true, disableAppLock: false))
        #expect(stateMachine.state == .signingOut(isSoft: false, disableAppLock: true))

        stateMachine.processEvent(.completedSigningOut)
        #expect(stateMachine.state == .signedOut)
        #expect(completedDisableAppLock == true)
    }

    @Test(arguments: [false, true])
    func completeLogoutWithoutActiveSessionForSoftLogoutTransitionsToSignedOutWithoutCrashing(disableAppLock: Bool) async {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        stateMachine.processEvent(.signOut(isSoft: true, disableAppLock: disableAppLock))
        #expect(stateMachine.state == .signingOut(isSoft: true, disableAppLock: disableAppLock))

        var didEnterSoftLogout = false
        var completedWithDisableAppLock: Bool?
        stateMachine.addTransitionHandler { context in
            switch (context.fromState, context.event, context.toState) {
            case (_, .showSoftLogout, .softLogout):
                didEnterSoftLogout = true
            case (.signingOut(_, let resolvedDisableAppLock), .completedSigningOut, .signedOut):
                completedWithDisableAppLock = resolvedDisableAppLock
            default:
                break
            }
        }

        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { false },
                                                disableOwnAccountForEmergencyPIN: { .success(()) })

        coordinator.completeLogoutWithoutActiveSession(isSoft: true)
        for _ in 0..<20 where stateMachine.state != .signedOut {
            await Task.yield()
        }

        #expect(!didEnterSoftLogout)
        #expect(stateMachine.state == .signedOut)
        #expect(completedWithDisableAppLock == disableAppLock)
    }

    @Test
    func tearDownUserSessionObserverCancelsAuthErrorCallbacksAndIgnoresNoSessionAuthError() async throws {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        stateMachine.processEvent(.createdUserSession)
        #expect(stateMachine.state == .signedIn)

        var hasActiveSession = true
        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { hasActiveSession },
                                                disableOwnAccountForEmergencyPIN: { .success(()) })
        let callbacks = PassthroughSubject<UserSessionCallback, Never>()
        coordinator.observeUserSession(callbacks.eraseToAnyPublisher())
        #expect(coordinator.userSessionObserver != nil)

        // Simulate tearDownUserSession(): cancel observer before clearing userSession.
        coordinator.tearDownUserSessionObserver()
        #expect(coordinator.userSessionObserver == nil)

        // Late auth error after observer teardown must not transition the state machine.
        callbacks.send(.didReceiveAuthError(isSoftLogout: true))
        try await Task.sleep(for: .milliseconds(20))
        #expect(stateMachine.state == .signedIn)

        // Even if an auth error was already queued on DispatchQueue.main before userSession became nil,
        // handleAuthError returns early when no active session exists.
        hasActiveSession = false
        coordinator.handleAuthError(isSoftLogout: true)
        coordinator.handleAuthError(isSoftLogout: false)
        #expect(stateMachine.state == .signedIn)
    }

    @Test
    func userInitiatedLogoutIsSuppressedWhileEmergencyDisableIsInProgress() async {
        let stateMachine = AppCoordinatorStateMachine()
        stateMachine.processEvent(.startWithAuthentication)
        stateMachine.processEvent(.createdUserSession)

        var resumeDisable: CheckedContinuation<Void, Never>?
        var disableStarted = false
        let coordinator = AppSignOutCoordinator(stateMachine: stateMachine,
                                                hasActiveSession: { true },
                                                disableOwnAccountForEmergencyPIN: {
                                                    disableStarted = true
                                                    await withCheckedContinuation { resumeDisable = $0 }
                                                    return .success(())
                                                })

        let emergencyTask = coordinator.handleEmergencyDisableAndForceLogout()
        for _ in 0..<20 where !disableStarted {
            await Task.yield()
        }
        #expect(disableStarted)

        // SoftLogoutScreen `.clearAllData` routes through `handleUserInitiatedLogout()`.
        coordinator.handleUserInitiatedLogout()
        #expect(stateMachine.state == .signedIn)

        resumeDisable?.resume()
        await emergencyTask.value
        #expect(stateMachine.state == .signingOut(isSoft: false, disableAppLock: true))
    }
}
