//
// Copyright 2026 New Vector Ltd.
//
// SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial.
// Please see LICENSE files in the repository root for full details.
//

import Foundation

struct JunchatPasswordChangeRequest: Encodable {
    let newPassword: String
    let logoutDevices: Bool
    let auth: JunchatPasswordChangeAuth
    
    enum CodingKeys: String, CodingKey {
        case newPassword = "new_password"
        case logoutDevices = "logout_devices"
        case auth
    }
}

struct JunchatPasswordChangeAuth: Encodable {
    let type = "m.login.password"
    let identifier: JunchatPasswordChangeIdentifier
    let password: String
    var session: String?
    
    init(userID: String, password: String, session: String? = nil) {
        identifier = JunchatPasswordChangeIdentifier(user: userID)
        self.password = password
        self.session = session
    }
}

struct JunchatPasswordChangeIdentifier: Encodable {
    let type = "m.id.user"
    let user: String
}

struct JunchatPasswordChangeUIAResponse: Decodable {
    let session: String?
}

struct JunchatPasswordChangeResponse {
    let statusCode: Int
    let uiaSession: String?
}

struct JunchatPasswordChangeClient {
    let urlSession: URLSession

    init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    func changePassword(homeserverURL: String,
                        userID: String,
                        accessToken: String,
                        oldPassword: String,
                        newPassword: String,
                        logoutDevices: Bool) async -> Result<Void, ClientProxyError> {
        do {
            let url = try passwordChangeURL(homeserverURL: homeserverURL)
            let auth = JunchatPasswordChangeAuth(userID: userID, password: oldPassword)

            let firstResponse = try await submitPasswordChange(url: url,
                                                               accessToken: accessToken,
                                                               body: JunchatPasswordChangeRequest(newPassword: newPassword,
                                                                                                  logoutDevices: logoutDevices,
                                                                                                  auth: auth))
            if 200..<300 ~= firstResponse.statusCode {
                return .success(())
            }

            if firstResponse.statusCode == 401,
               let uiaSession = firstResponse.uiaSession {
                var retryAuth = auth
                retryAuth.session = uiaSession
                let retryResponse = try await submitPasswordChange(url: url,
                                                                   accessToken: accessToken,
                                                                   body: JunchatPasswordChangeRequest(newPassword: newPassword,
                                                                                                      logoutDevices: logoutDevices,
                                                                                                      auth: retryAuth))
                if 200..<300 ~= retryResponse.statusCode {
                    return .success(())
                }

                if retryResponse.statusCode == 401 || retryResponse.statusCode == 403 {
                    return .failure(.forbiddenAccess)
                }

                MXLog.error("Failed changing account password: HTTP \(retryResponse.statusCode)")
                return .failure(.invalidResponse)
            }

            if firstResponse.statusCode == 401 || firstResponse.statusCode == 403 {
                return .failure(.forbiddenAccess)
            }

            MXLog.error("Failed changing account password: HTTP \(firstResponse.statusCode)")
            return .failure(.invalidResponse)
        } catch let error as ClientProxyError {
            return .failure(error)
        } catch {
            MXLog.error("Failed changing account password: \(error)")
            return .failure(.sdkError(error))
        }
    }

    private func passwordChangeURL(homeserverURL rawURL: String) throws -> URL {
        guard let homeserverURL = URL(string: rawURL) else {
            MXLog.error("Failed building Junchat password change URL: invalid homeserver URL \(rawURL)")
            throw ClientProxyError.invalidServerName
        }

        return homeserverURL
            .appending(path: "_matrix")
            .appending(path: "client")
            .appending(path: "v3")
            .appending(path: "account")
            .appending(path: "password")
    }

    private func submitPasswordChange(url: URL,
                                      accessToken: String,
                                      body: JunchatPasswordChangeRequest) async throws -> JunchatPasswordChangeResponse {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)

        // Password change is non-idempotent: a lost response after the server commits must not
        // retry with the old password and misreport a completed password change as a failure.
        let (data, response) = try await urlSession.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse else {
            throw ClientProxyError.invalidResponse
        }

        let uiaSession = try? JSONDecoder().decode(JunchatPasswordChangeUIAResponse.self, from: data).session
        return JunchatPasswordChangeResponse(statusCode: httpResponse.statusCode, uiaSession: uiaSession)
    }
}
