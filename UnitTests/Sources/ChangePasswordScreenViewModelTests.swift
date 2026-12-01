//
// Copyright 2026 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

@testable import ElementX
import Foundation
import Testing

@MainActor
struct ChangePasswordScreenViewModelTests {
    private var viewModel: ChangePasswordScreenViewModelProtocol
    private var context: ChangePasswordScreenViewModelType.Context
    private var clientProxy: ClientProxyMock
    
    init() {
        clientProxy = ClientProxyMock(.init(userID: "@alice:junchat.yyzs120.cn"))
        viewModel = ChangePasswordScreenViewModel(clientProxy: clientProxy,
                                                  userIndicatorController: UserIndicatorControllerMock())
        context = viewModel.context
    }
    
    @Test
    func submitIsDisabledUntilNewPasswordsMatch() {
        context.oldPassword = "old-password"
        context.newPassword = "new-password"
        context.confirmNewPassword = "different-password"
        
        #expect(!context.viewState.canSubmit)
        #expect(context.viewState.validationMessage == "两次输入的新密码不一致。")
    }
    
    @Test
    func submitChangesPasswordWithoutLoggingOutOtherDevices() async throws {
        context.oldPassword = "old-password"
        context.newPassword = "new-password"
        context.confirmNewPassword = "new-password"
        
        let deferred = deferFulfillment(viewModel.actionsPublisher) { $0 == .passwordChanged }
        context.send(viewAction: .submit)
        try await deferred.fulfill()
        
        #expect(clientProxy.changePasswordOldPasswordNewPasswordLogoutDevicesReceivedArguments?.oldPassword == "old-password")
        #expect(clientProxy.changePasswordOldPasswordNewPasswordLogoutDevicesReceivedArguments?.newPassword == "new-password")
        #expect(clientProxy.changePasswordOldPasswordNewPasswordLogoutDevicesReceivedArguments?.logoutDevices == false)
    }
    
    @Test
    mutating func submitShowsFailureAlert() async throws {
        clientProxy.changePasswordOldPasswordNewPasswordLogoutDevicesReturnValue = .failure(.forbiddenAccess)
        viewModel = ChangePasswordScreenViewModel(clientProxy: clientProxy,
                                                  userIndicatorController: UserIndicatorControllerMock())
        context = viewModel.context
        context.oldPassword = "old-password"
        context.newPassword = "new-password"
        context.confirmNewPassword = "new-password"
        
        let deferred = deferFulfillment(context.observe(\.viewState.bindings.alertInfo)) { $0?.id == .failed }
        context.send(viewAction: .submit)
        try await deferred.fulfill()
    }
}

struct JunchatPasswordChangeClientTests {
    @Test
    func droppedFirstResponseDoesNotRetryPasswordChangeWithOldPassword() async {
        let host = "password-drop-\(UUID().uuidString.lowercased()).example.org"
        var requestCount = 0
        PasswordChangeStubURLProtocol.register(host: host) { _ in
            requestCount += 1
            throw URLError(.networkConnectionLost)
        }
        defer { PasswordChangeStubURLProtocol.unregister(host: host) }

        let session = makeStubURLSession()
        defer { session.invalidateAndCancel() }
        let client = JunchatPasswordChangeClient(urlSession: session)

        let result = await client.changePassword(homeserverURL: "https://\(host)",
                                                 userID: "@alice:example.org",
                                                 accessToken: "token",
                                                 oldPassword: "old-password",
                                                 newPassword: "new-password",
                                                 logoutDevices: false)

        guard case .failure(.sdkError) = result else {
            Issue.record("Expected dropped response to return sdkError without retrying.")
            return
        }
        #expect(requestCount == 1)
    }

    @Test
    func uiaChallengeSubmitsSessionFollowUpAndSucceeds() async throws {
        let host = "password-uia-\(UUID().uuidString.lowercased()).example.org"
        var requestCount = 0
        var secondRequestBody: Data?
        PasswordChangeStubURLProtocol.register(host: host) { request in
            requestCount += 1
            let url = try #require(request.url)
            if requestCount == 1 {
                let response = try #require(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
                return (Data(#"{"session":"uia-session-123"}"#.utf8), response)
            }
            secondRequestBody = request.httpBody ?? request.httpBodyStream.map(readAllData(from:))
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
            return (Data("{}".utf8), response)
        }
        defer { PasswordChangeStubURLProtocol.unregister(host: host) }

        let session = makeStubURLSession()
        defer { session.invalidateAndCancel() }
        let client = JunchatPasswordChangeClient(urlSession: session)

        let result = await client.changePassword(homeserverURL: "https://\(host)",
                                                 userID: "@alice:example.org",
                                                 accessToken: "token",
                                                 oldPassword: "old-password",
                                                 newPassword: "new-password",
                                                 logoutDevices: false)

        guard case .success = result else {
            Issue.record("Expected UIA follow-up password change to succeed.")
            return
        }
        #expect(requestCount == 2)
        let bodyString = try #require(secondRequestBody.flatMap { String(data: $0, encoding: .utf8) })
        #expect(bodyString.contains("uia-session-123"))
    }

    @Test
    func uiaFollowUpServerErrorReturnsInvalidResponseInsteadOfForbiddenAccess() async {
        let host = "password-uia-500-\(UUID().uuidString.lowercased()).example.org"
        var requestCount = 0
        PasswordChangeStubURLProtocol.register(host: host) { request in
            requestCount += 1
            let url = try #require(request.url)
            if requestCount == 1 {
                let response = try #require(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
                return (Data(#"{"session":"uia-session-500"}"#.utf8), response)
            }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil))
            return (Data(#"{"errcode":"M_UNKNOWN"}"#.utf8), response)
        }
        defer { PasswordChangeStubURLProtocol.unregister(host: host) }

        let session = makeStubURLSession()
        defer { session.invalidateAndCancel() }
        let client = JunchatPasswordChangeClient(urlSession: session)

        let result = await client.changePassword(homeserverURL: "https://\(host)",
                                                 userID: "@alice:example.org",
                                                 accessToken: "token",
                                                 oldPassword: "old-password",
                                                 newPassword: "new-password",
                                                 logoutDevices: false)

        guard case .failure(.invalidResponse) = result else {
            Issue.record("Expected UIA follow-up HTTP 500 to return .invalidResponse, got \(result)")
            return
        }
        #expect(requestCount == 2)
    }

    private func makeStubURLSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PasswordChangeStubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    private func readAllData(from stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class PasswordChangeStubURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handlers = [String: (URLRequest) throws -> (Data, HTTPURLResponse)]()

    static func register(host: String, handler: @escaping (URLRequest) throws -> (Data, HTTPURLResponse)) {
        lock.withLock {
            handlers[host] = handler
        }
    }

    static func unregister(host: String) {
        _ = lock.withLock {
            handlers.removeValue(forKey: host)
        }
    }

    override static func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else { return false }
        return lock.withLock { handlers[host] != nil }
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let host = request.url?.host,
              let handler = Self.lock.withLock({ Self.handlers[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }

        do {
            let (data, response) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() { }
}
