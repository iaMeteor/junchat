//
// Copyright 2026 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

@testable import ElementX
import Foundation
import MatrixRustSDK
import Testing

struct JunchatServerEnvironmentTests {
    @Test
    func productionValuesRemainCompatible() {
        let environment = JunchatServerEnvironment.production

        #expect(environment.matrixAccountProvider == "junchat.yyzs120.cn")
        #expect(environment.oidcRedirectURL == URL(string: "https://junchat.yyzs120.cn/oidc/login"))
        #expect(environment.pushGatewayBaseURL == URL(string: "https://sygnal-junchat.yyzs120.cn/junchat-sygnal-v2"))
        #expect(environment.pushGatewayNotifyURL == URL(string: "https://sygnal-junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=v2&junchat-badge=messages-v1"))
        #expect(environment.accountDisableURL == URL(string: "https://junchat.yyzs120.cn/junchat-push/account/disable-self"))
        #expect(environment.diagnosticsEndpoint == URL(string: "https://junchat.yyzs120.cn/junchat-errors/api/v2/uploads"))
        #expect(environment.rageshakeEnabled)
        #expect(environment.backgroundAppRefreshTaskIdentifier == "com.heyujk.junchat.background.refresh")
    }

    @Test
    func parsesCompleteCanaryConfiguration() throws {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatPushGatewayNotifyURL": "https://canary.junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=canary",
            "JunchatAccountDisableURL": "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self",
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        let environment = try #require(JunchatServerEnvironment(infoDictionary: dictionary))

        #expect(environment.matrixAccountProvider == "canary.junchat.yyzs120.cn")
        #expect(environment.oidcRedirectURL == URL(string: "https://canary.junchat.yyzs120.cn/oidc/login"))
        #expect(environment.pushGatewayBaseURL == URL(string: "https://canary.junchat.yyzs120.cn/push"))
        #expect(environment.pushGatewayNotifyURL == URL(string: "https://canary.junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=canary"))
        #expect(environment.accountDisableURL == URL(string: "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self"))
        #expect(environment.diagnosticsEndpoint == URL(string: "https://canary.junchat.yyzs120.cn/diagnostics/api/events"))
        #expect(!environment.rageshakeEnabled)
        #expect(environment.backgroundAppRefreshTaskIdentifier == "com.heyujk.junchat.canary.background.refresh")
    }

    @Test
    func derivesAccountDisableURLFromAccountProviderWhenOmitted() throws {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatPushGatewayNotifyURL": "https://canary.junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=canary",
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        let environment = try #require(JunchatServerEnvironment(infoDictionary: dictionary))

        #expect(environment.accountDisableURL == URL(string: "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self"))
    }

    @Test
    func rejectsIncompleteCanaryConfiguration() {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatRageshakeEnabled": false
        ]

        #expect(JunchatServerEnvironment(infoDictionary: dictionary) == nil)
    }

    @Test
    func rejectsPushGatewayNotifyURLWithANonStandardPath() {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatPushGatewayNotifyURL": "https://canary.junchat.yyzs120.cn/push/_matrix/push/v1/notify",
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        #expect(JunchatServerEnvironment(infoDictionary: dictionary) == nil)
    }

    @Test(arguments: [
        "http://canary.junchat.yyzs120.cn/junchat-push/account/disable-self",
        "https://sygnal-junchat.yyzs120.cn/junchat-sygnal-v2/account/disable-self",
        "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self?redirect=1"
    ])
    func rejectsInvalidAccountDisableURL(_ rawURL: String) {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatPushGatewayNotifyURL": "https://canary.junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=canary",
            "JunchatAccountDisableURL": rawURL,
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        #expect(JunchatServerEnvironment(infoDictionary: dictionary) == nil)
    }

    @Test
    func rejectsMissingPushGatewayNotifyURLInsteadOfFallingBackToProduction() {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatAccountDisableURL": "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self",
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        #expect(JunchatServerEnvironment(infoDictionary: dictionary) == nil)
    }

    @Test
    func canaryNotifyURLIsIsolatedFromProductionNotifyURL() throws {
        let dictionary: [String: Any] = [
            "JunchatMatrixAccountProvider": "canary.junchat.yyzs120.cn",
            "JunchatOIDCRedirectURL": "https://canary.junchat.yyzs120.cn/oidc/login",
            "JunchatPushGatewayBaseURL": "https://canary.junchat.yyzs120.cn/push",
            "JunchatPushGatewayNotifyURL": "https://canary.junchat.yyzs120.cn/_matrix/push/v1/notify?junchat-sygnal=canary",
            "JunchatAccountDisableURL": "https://canary.junchat.yyzs120.cn/junchat-push/account/disable-self",
            "JunchatDiagnosticsEndpoint": "https://canary.junchat.yyzs120.cn/diagnostics/api/events",
            "JunchatRageshakeEnabled": "NO",
            "JunchatBackgroundAppRefreshTaskIdentifier": "com.heyujk.junchat.canary.background.refresh"
        ]

        let canary = try #require(JunchatServerEnvironment(infoDictionary: dictionary))

        #expect(canary.pushGatewayNotifyURL.host == "canary.junchat.yyzs120.cn")
        #expect(canary.pushGatewayNotifyURL != JunchatServerEnvironment.production.pushGatewayNotifyURL)
    }

    @Test
    func emergencyAccountDisableClientPostsToConfiguredURLWithBearerToken() async throws {
        let endpoint = try #require(URL(string: "https://junchat.yyzs120.cn/junchat-push/account/disable-self"))
        let capturedRequest = LockedBox<URLRequest?>(nil)
        let session = Session(accessToken: "secret-emergency-token",
                              refreshToken: nil,
                              userId: "@alice:junchat.yyzs120.cn",
                              deviceId: "DEVICE",
                              homeserverUrl: "https://junchat.yyzs120.cn",
                              oauthData: nil,
                              slidingSyncVersion: .native)
        let client = JunchatEmergencyAccountDisableClient(url: endpoint,
                                                          sessionProvider: { session },
                                                          send: { request in
                                                              capturedRequest.set(request)
                                                              let response = try #require(HTTPURLResponse(url: endpoint,
                                                                                                          statusCode: 200,
                                                                                                          httpVersion: nil,
                                                                                                          headerFields: nil))
                                                              return (Data(), response)
                                                          })

        let result = await client.disableOwnAccount()
        guard case .success = result else {
            Issue.record("Expected emergency disable request to succeed.")
            return
        }

        let request = try #require(capturedRequest.get())
        #expect(request.url == endpoint)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer secret-emergency-token")
        #expect(request.value(forHTTPHeaderField: "Accept") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
    }

    @Test
    func emergencyAccountDisableClientRejectsRedirectsAndNonSuccessStatus() async throws {
        let endpoint = try #require(URL(string: "https://junchat.yyzs120.cn/junchat-push/account/disable-self"))
        let evilURL = try #require(URL(string: "https://attacker.example/steal"))
        let session = Session(accessToken: "secret-emergency-token",
                              refreshToken: nil,
                              userId: "@alice:junchat.yyzs120.cn",
                              deviceId: "DEVICE",
                              homeserverUrl: "https://junchat.yyzs120.cn",
                              oauthData: nil,
                              slidingSyncVersion: .native)

        let redirectedClient = JunchatEmergencyAccountDisableClient(url: endpoint,
                                                                    sessionProvider: { session },
                                                                    send: { _ in
                                                                        let response = try #require(HTTPURLResponse(url: evilURL,
                                                                                                                    statusCode: 200,
                                                                                                                    httpVersion: nil,
                                                                                                                    headerFields: nil))
                                                                        return (Data(), response)
                                                                    })
        guard case .failure(.invalidResponse) = await redirectedClient.disableOwnAccount() else {
            Issue.record("Expected redirected response to fail.")
            return
        }

        let failingStatusClient = JunchatEmergencyAccountDisableClient(url: endpoint,
                                                                       sessionProvider: { session },
                                                                       send: { _ in
                                                                           let response = try #require(HTTPURLResponse(url: endpoint,
                                                                                                                       statusCode: 302,
                                                                                                                       httpVersion: nil,
                                                                                                                       headerFields: ["Location": evilURL.absoluteString]))
                                                                           return (Data(), response)
                                                                       })
        guard case .failure(.invalidResponse) = await failingStatusClient.disableOwnAccount() else {
            Issue.record("Expected 302 redirect response to fail.")
            return
        }

        let urlSession = JunchatEmergencyAccountDisableClient.makeDefaultURLSession()
        defer { urlSession.invalidateAndCancel() }
        #expect(urlSession.configuration.httpCookieStorage == nil)
        #expect(urlSession.configuration.urlCache == nil)
        let delegate = try #require(urlSession.delegate as? URLSessionTaskDelegate)
        let redirectResponse = try #require(HTTPURLResponse(url: endpoint,
                                                            statusCode: 302,
                                                            httpVersion: nil,
                                                            headerFields: ["Location": evilURL.absoluteString]))
        let task = urlSession.dataTask(with: URLRequest(url: endpoint))
        var redirectedRequest: URLRequest? = URLRequest(url: evilURL)
        delegate.urlSession?(urlSession,
                             task: task,
                             willPerformHTTPRedirection: redirectResponse,
                             newRequest: URLRequest(url: evilURL)) { redirectedRequest = $0 }
        #expect(redirectedRequest == nil)
    }
}

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func get() -> Value {
        lock.withLock { value }
    }

    func set(_ newValue: Value) {
        lock.withLock { value = newValue }
    }
}
