import Foundation
import Observation
import Security

/// The sign-in behind the Locked Folder. Immich shows locked Assets only to a
/// signed-in session unlocked with the account's PIN, so this keeps a session token
/// (in the Keychain, never the password) beside the app's API key.
@MainActor
@Observable
final class LockedSession {
    enum State: Equatable {
        case checking
        case signedOut
        /// Signed in, but the account has no PIN yet; Immich's web app sets one.
        case noPIN
        case needsPIN
        case unlocked
    }

    private(set) var state: State = .checking
    private(set) var isWorking = false
    var error: String?

    private let base: ImmichClient?
    private var token: String?

    /// The signed-in client while the Locked Folder is open, else nil.
    var client: ImmichClient? {
        guard state == .unlocked, let token else { return nil }
        return base?.withSession(token)
    }

    init(base: ImmichClient? = ImmichClient()) {
        self.base = base
    }

    func start() async {
        guard state == .checking || state == .signedOut else { return }
        guard let base, let saved = SessionKeychain.token(for: base.connectionID) else {
            state = .signedOut
            return
        }
        token = saved
        await refreshStatus()
    }

    func signIn(email: String, password: String) async {
        guard let base else { return }
        await work {
            let token = try await base.logIn(email: email, password: password)
            self.token = token
            SessionKeychain.save(token, for: base.connectionID)
            await self.refreshStatus()
        }
    }

    func unlock(pinCode: String) async {
        guard let base, let token else { return }
        await work {
            try await base.withSession(token).unlockSession(pinCode: pinCode)
            self.state = .unlocked
        }
    }

    /// Ends the session on the server and forgets its token.
    func signOut() async {
        guard let base else { return }
        if let token { try? await base.withSession(token).logOut() }
        SessionKeychain.delete(for: base.connectionID)
        token = nil
        state = .signedOut
    }

    /// After a request failed: an expired PIN unlock asks for the PIN again, an
    /// expired sign-in asks to sign in again.
    func handle(_ failure: Error) async {
        if case ImmichClient.SessionError.notAuthorized = failure {
            await refreshStatus()
            if state == .needsPIN { error = "The Locked Folder locked itself. Enter your PIN again." }
        } else {
            error = failure.localizedDescription
        }
    }

    private func refreshStatus() async {
        guard let base, let token else {
            state = .signedOut
            return
        }
        do {
            let status = try await base.withSession(token).authStatus()
            state = status.isElevated ? .unlocked : status.pinCode ? .needsPIN : .noPIN
        } catch ImmichClient.SessionError.notAuthorized {
            SessionKeychain.delete(for: base.connectionID)
            self.token = nil
            state = .signedOut
        } catch {
            self.error = error.localizedDescription
            state = .signedOut
        }
    }

    private func work(_ action: @escaping () async throws -> Void) async {
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await action()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

extension ImmichClient {
    enum SessionError: LocalizedError {
        case wrongCredentials
        case wrongPIN
        case notAuthorized

        var errorDescription: String? {
            switch self {
            case .wrongCredentials: "Wrong email or password."
            case .wrongPIN: "Wrong PIN."
            case .notAuthorized: "The session has ended. Sign in again."
            }
        }
    }

    struct AuthStatus: Decodable {
        let pinCode: Bool
        let isElevated: Bool
    }

    func withSession(_ token: String) -> ImmichClient {
        var client = self
        client.sessionToken = token
        return client
    }

    /// Signs in with the account's password; returns the session token.
    func logIn(email: String, password: String) async throws -> String {
        var req = request("auth/login")
        req.setValue(nil, forHTTPHeaderField: "x-api-key")
        let (data, code) = try await sessionCall(&req, method: "POST",
                                                 body: ["email": email, "password": password])
        guard code != 401, code != 400 else { throw SessionError.wrongCredentials }
        try Self.check(code)
        struct Login: Decodable { let accessToken: String }
        return try JSONDecoder().decode(Login.self, from: data).accessToken
    }

    func authStatus() async throws -> AuthStatus {
        var req = request("auth/status")
        let (data, code) = try await sessionCall(&req, method: "GET", body: nil)
        try Self.check(code)
        return try JSONDecoder().decode(AuthStatus.self, from: data)
    }

    func unlockSession(pinCode: String) async throws {
        var req = request("auth/session/unlock")
        let (_, code) = try await sessionCall(&req, method: "POST", body: ["pinCode": pinCode])
        guard code != 400 else { throw SessionError.wrongPIN }
        try Self.check(code)
    }

    func lockSession() async throws {
        var req = request("auth/session/lock")
        try Self.check(try await sessionCall(&req, method: "POST", body: nil).1)
    }

    func logOut() async throws {
        var req = request("auth/logout")
        try Self.check(try await sessionCall(&req, method: "POST", body: nil).1)
    }

    private func sessionCall(_ req: inout URLRequest, method: String,
                             body: [String: Any]?) async throws -> (Data, Int) {
        req.httpMethod = method
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: req)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func check(_ code: Int) throws {
        if code == 401 || code == 403 { throw SessionError.notAuthorized }
        guard (200...299).contains(code) else { throw URLError(.badServerResponse) }
    }
}

/// One session token per server connection, as a generic password item.
enum SessionKeychain {
    private static let service = "org.kartax.ImmichDesktop.lockedFolder"

    static func token(for connectionID: String) -> String? {
        var item: CFTypeRef?
        let query = baseQuery(connectionID).merging([
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func save(_ token: String, for connectionID: String) {
        delete(for: connectionID)
        let attributes = baseQuery(connectionID).merging([
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            kSecAttrLabel as String: "Immich Desktop Locked Folder",
        ]) { $1 }
        SecItemAdd(attributes as CFDictionary, nil)
    }

    static func delete(for connectionID: String) {
        SecItemDelete(baseQuery(connectionID) as CFDictionary)
    }

    private static func baseQuery(_ connectionID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: connectionID]
    }
}
