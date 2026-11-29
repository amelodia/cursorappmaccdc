import AuthenticationServices
import CryptoKit
import Foundation
import Security
import SwiftUI

/// Collegamento Dropbox (OAuth PKCE, senza segreto nell'app) e upload del file di avviso.
/// Non entra nello scambio LAN: scrive solo `conti_light_da_inviare.flag` sul server.
enum ContiLightDropbox {
    static let redirectURI = "contilight://dropbox-oauth"
    static let callbackScheme = "contilight"
    static let scope = "files.content.write"

    static func flagPath(folder: URL?) -> String {
        let raw = folder?.lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lowered = raw.lowercased()
        let usable = !raw.isEmpty
            && !raw.contains("/")
            && lowered != "dropbox"
            && !lowered.contains("file provider")
            && raw.count <= 80
        let name = usable ? raw : "ContiCursor"
        return "/\(name)/conti_light_da_inviare.flag"
    }
}

struct ContiLightDropboxError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

fileprivate struct ContiLightDropboxTokens: Codable {
    var refreshToken: String
    var accessToken: String
    var accessExpiry: Date
}

enum ContiLightDropboxStore {
    private static let appKeyDefaults = "ContiLight.dropboxAppKey"
    private static let service = "AMCdCTest.ContiLight.dropbox"
    private static let account = "tokens"

    static func appKey() -> String {
        (UserDefaults.standard.string(forKey: appKeyDefaults) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func saveAppKey(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: appKeyDefaults)
        } else {
            UserDefaults.standard.set(trimmed, forKey: appKeyDefaults)
        }
    }

    static func isLinked() -> Bool {
        guard let tokens = load() else { return false }
        return !tokens.refreshToken.isEmpty
    }

    fileprivate static func load() -> ContiLightDropboxTokens? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else {
            return nil
        }
        return try? JSONDecoder().decode(ContiLightDropboxTokens.self, from: data)
    }

    fileprivate static func save(_ tokens: ContiLightDropboxTokens) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        let base: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let update = SecItemUpdate(base as CFDictionary, attrs as CFDictionary)
        if update == errSecItemNotFound {
            var add = base
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            SecItemAdd(add as CFDictionary, nil)
        }
    }

    static func clearTokens() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

actor ContiLightDropboxClient {
    static let shared = ContiLightDropboxClient()

    /// Scrive il flag sul server. `false` se manca il collegamento o Dropbox rifiuta.
    func uploadFlag(_ body: Data, folder: URL?) async -> Bool {
        guard var tokens = ContiLightDropboxStore.load(), !tokens.refreshToken.isEmpty else { return false }
        let appKey = ContiLightDropboxStore.appKey()
        guard !appKey.isEmpty else { return false }
        if tokens.accessToken.isEmpty || tokens.accessExpiry < Date().addingTimeInterval(90) {
            guard let refreshed = await refresh(tokens, appKey: appKey) else { return false }
            tokens = refreshed
        }
        switch await put(body, token: tokens.accessToken, folder: folder) {
        case .ok:
            return true
        case .unauthorized:
            guard let refreshed = await refresh(tokens, appKey: appKey) else { return false }
            return await put(body, token: refreshed.accessToken, folder: folder) == .ok
        case .failed:
            return false
        }
    }

    func exchange(code: String, appKey: String, verifier: String) async throws {
        let pairs = [
            ("code", code),
            ("grant_type", "authorization_code"),
            ("redirect_uri", ContiLightDropbox.redirectURI),
            ("client_id", appKey),
            ("code_verifier", verifier),
        ]
        let tokens = try await tokenRequest(pairs, previousRefresh: nil)
        ContiLightDropboxStore.save(tokens)
        ContiLightDropboxStore.saveAppKey(appKey)
    }

    private func refresh(_ current: ContiLightDropboxTokens, appKey: String) async -> ContiLightDropboxTokens? {
        let pairs = [
            ("grant_type", "refresh_token"),
            ("refresh_token", current.refreshToken),
            ("client_id", appKey),
        ]
        do {
            let tokens = try await tokenRequest(pairs, previousRefresh: current.refreshToken)
            ContiLightDropboxStore.save(tokens)
            return tokens
        } catch let error as ContiLightDropboxError {
            if error.message.contains("non è più valido") {
                ContiLightDropboxStore.clearTokens()
            }
            return nil
        } catch {
            return nil
        }
    }

    private func tokenRequest(_ pairs: [(String, String)], previousRefresh: String?) async throws -> ContiLightDropboxTokens {
        var request = URLRequest(url: URL(string: "https://api.dropboxapi.com/oauth2/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.form(pairs).data(using: .utf8)
        request.timeoutInterval = 30
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200...299).contains(status) else {
            throw ContiLightDropboxError(message: Self.failureMessage(data: data, status: status))
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty else {
            throw ContiLightDropboxError(message: "Dropbox non ha consegnato il permesso di scrittura.")
        }
        let refresh = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? previousRefresh ?? ""
        guard !refresh.isEmpty else {
            throw ContiLightDropboxError(message: "Dropbox non ha consegnato un permesso duraturo. Ripeti Collega Dropbox.")
        }
        let expires = obj["expires_in"] as? Double ?? (obj["expires_in"] as? Int).map(Double.init) ?? 14400
        return ContiLightDropboxTokens(
            refreshToken: refresh,
            accessToken: access,
            accessExpiry: Date().addingTimeInterval(max(60, expires - 120))
        )
    }

    private enum PutResult {
        case ok
        case unauthorized
        case failed
    }

    private func put(_ body: Data, token: String, folder: URL?) async -> PutResult {
        let path = ContiLightDropbox.flagPath(folder: folder)
        let arg: [String: Any] = [
            "path": path,
            "mode": "overwrite",
            "autorename": false,
            "mute": true,
        ]
        guard let argData = try? JSONSerialization.data(withJSONObject: arg, options: [.withoutEscapingSlashes]),
              let argHeader = String(data: argData, encoding: .utf8) else {
            return .failed
        }
        var request = URLRequest(url: URL(string: "https://content.dropboxapi.com/2/files/upload")!)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue(argHeader, forHTTPHeaderField: "Dropbox-API-Arg")
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 30
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(status) { return .ok }
            if status == 401 { return .unauthorized }
            return .failed
        } catch {
            return .failed
        }
    }

    private static func form(_ pairs: [(String, String)]) -> String {
        pairs.map { key, value in
            "\(key)=\(percent(value))"
        }.joined(separator: "&")
    }

    private static func percent(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func failureMessage(data: Data, status: Int) -> String {
        let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let code = (obj["error"] as? String) ?? ""
        let desc = (obj["error_description"] as? String) ?? (obj["error_summary"] as? String) ?? ""
        if code == "invalid_grant" {
            return "Il collegamento Dropbox non è più valido. Tocca di nuovo Collega Dropbox."
        }
        if code == "invalid_client" {
            return "Chiave app Dropbox non riconosciuta."
        }
        if desc.localizedCaseInsensitiveContains("redirect") {
            return "Registra sull'app Dropbox l'indirizzo \(ContiLightDropbox.redirectURI)."
        }
        if !desc.isEmpty {
            return "Dropbox: \(desc)"
        }
        return "Dropbox ha risposto \(status)."
    }
}

@MainActor
final class ContiLightDropboxPresenter: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = ContiLightDropboxPresenter()
    private var session: ASWebAuthenticationSession?

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow) {
            return window
        }
        if let window = scenes.first?.windows.first {
            return window
        }
        return UIWindow()
    }

    func authorize(appKey: String) async throws {
        let key = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard key.count >= 8 else {
            throw ContiLightDropboxError(message: "Incolla la chiave dell'app Dropbox.")
        }
        ContiLightDropboxStore.saveAppKey(key)
        let verifier = Self.randomToken(count: 64)
        let state = Self.randomToken(count: 24)
        guard let url = Self.authorizeURL(appKey: key, verifier: verifier, state: state) else {
            throw ContiLightDropboxError(message: "Indirizzo di autorizzazione Dropbox non valido.")
        }
        let callback = try await start(url)
        guard let parts = URLComponents(url: callback, resolvingAgainstBaseURL: false) else {
            throw ContiLightDropboxError(message: "Ritorno da Dropbox illeggibile.")
        }
        let items = parts.queryItems ?? []
        let returnedState = items.first { $0.name == "state" }?.value ?? ""
        guard returnedState == state else {
            throw ContiLightDropboxError(message: "Ritorno da Dropbox non riconosciuto. Riprova.")
        }
        if let error = items.first(where: { $0.name == "error" })?.value, !error.isEmpty {
            if error == "access_denied" {
                throw ContiLightDropboxError(message: "Autorizzazione Dropbox rifiutata.")
            }
            throw ContiLightDropboxError(message: "Dropbox: \(error)")
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw ContiLightDropboxError(message: "Dropbox non ha consegnato il codice di autorizzazione.")
        }
        try await ContiLightDropboxClient.shared.exchange(code: code, appKey: key, verifier: verifier)
    }

    private func start(_ url: URL) async throws -> URL {
        let gate = ResumeOnce()
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<URL, Error>) in
            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: ContiLightDropbox.callbackScheme
            ) { callback, error in
                gate.run {
                    if let callback {
                        cont.resume(returning: callback)
                    } else if let auth = error as? ASWebAuthenticationSessionError, auth.code == .canceledLogin {
                        cont.resume(throwing: CancellationError())
                    } else {
                        cont.resume(throwing: ContiLightDropboxError(
                            message: "Collegamento Dropbox non riuscito. Controlla la chiave e l'indirizzo di ritorno."
                        ))
                    }
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            if !session.start() {
                gate.run {
                    cont.resume(throwing: ContiLightDropboxError(message: "Impossibile aprire la pagina di Dropbox."))
                }
            }
        }
    }

    private static func authorizeURL(appKey: String, verifier: String, state: String) -> URL? {
        var parts = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")
        parts?.queryItems = [
            URLQueryItem(name: "client_id", value: appKey),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: ContiLightDropbox.redirectURI),
            URLQueryItem(name: "code_challenge", value: challenge(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "token_access_type", value: "offline"),
            URLQueryItem(name: "scope", value: ContiLightDropbox.scope),
            URLQueryItem(name: "state", value: state),
        ]
        return parts?.url
    }

    private static func challenge(_ verifier: String) -> String {
        let digest = Data(SHA256.hash(data: Data(verifier.utf8)))
        return digest.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Caratteri ammessi da PKCE: lettere, cifre e `-._~`.
    private static func randomToken(count: Int) -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        var bytes = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        return String(bytes.map { alphabet[Int($0) % alphabet.count] })
    }
}

private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}

struct ContiLightDropboxLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var appKey = ContiLightDropboxStore.appKey()
    @State private var busy = false
    @State private var note = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(
                        "Su dropbox.com/developers/apps crea un'app con accesso completo a Dropbox (non solo la cartella dell'app) e il permesso di scrittura dei file. In OAuth 2 registra questo indirizzo di ritorno, poi incolla qui la chiave dell'app."
                    )
                    .font(.footnote)
                    Text(ContiLightDropbox.redirectURI)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                Section {
                    TextField("Chiave app Dropbox", text: $appKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .textContentType(.none)
                    Button(busy ? "Collegamento…" : "Collega Dropbox") {
                        Task { await connect() }
                    }
                    .disabled(busy || appKey.trimmingCharacters(in: .whitespacesAndNewlines).count < 8)
                }
                if !note.isEmpty {
                    Section {
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Collega Dropbox")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Chiudi") { dismiss() }
                        .disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    private func connect() async {
        busy = true
        note = ""
        defer { busy = false }
        do {
            try await ContiLightDropboxPresenter.shared.authorize(appKey: appKey)
            dismiss()
        } catch is CancellationError {
            note = "Collegamento annullato."
        } catch {
            note = error.localizedDescription
        }
    }
}
