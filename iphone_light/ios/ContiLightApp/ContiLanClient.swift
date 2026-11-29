import Foundation
import Network
import Security

enum ContiLanError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text):
            return text
        }
    }
}

/// Chiama il Mac sulla rete locale. Non scrive su Dropbox.
/// Un colloquio alla volta: due invii insieme non si mescolano sulla stessa connessione.
actor ContiLanClient {
    private let queue = DispatchQueue(label: "conti.light.lan")
    private var connection: NWConnection?
    private var exchangeId = UUID()
    /// Un solo colloquio per volta: due letture sulla stessa connessione si mescolano e il telefono crede che il Desktop si sia spento.
    private var exchangeHeld = false
    private var exchangeWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var confirmedRevision: Int = -1
    private var ready = false
    private var keyText = ""
    private let tokenKey = "ContiLight.lanToken"
    private let windowsTokenKey = "ContiLight.lanToken.windows"
    private let hostTokensKey = "ContiLight.lanTokensByHost"
    private let keyDefaults = "ContiLight.lanKey"
    private let keychainAccount = "ContiLight.lanFernet"

    var savedToken: String {
        get { UserDefaults.standard.string(forKey: tokenKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: tokenKey) }
    }

    /// Accoppiamento di un altro Desktop. Non sostituisce il token del Mac.
    var windowsToken: String {
        get { UserDefaults.standard.string(forKey: windowsTokenKey) ?? "" }
        set {
            if newValue.isEmpty {
                UserDefaults.standard.removeObject(forKey: windowsTokenKey)
            } else {
                UserDefaults.standard.set(newValue, forKey: windowsTokenKey)
            }
        }
    }

    func hasSavedToken() -> Bool {
        !savedToken.isEmpty || !windowsToken.isEmpty
    }

    static func isPairingCodeRejection(_ error: Error) -> Bool {
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        return text.localizedCaseInsensitiveContains("codice di accoppiamento")
    }

    func encryptionKey() -> String {
        if keyText.isEmpty {
            keyText = readStoredKey()
        }
        return keyText
    }

    func forgetPairing() async {
        await acquireExchange()
        savedToken = ""
        windowsToken = ""
        UserDefaults.standard.removeObject(forKey: hostTokensKey)
        keyText = ""
        deleteStoredKey()
        connection?.cancel()
        connection = nil
        ready = false
        releaseExchange()
    }

    func pairAndPull(code: String) async throws -> [String: Any] {
        try await exclusively {
            try await ensureConnection(code: code, force: true)
            return try await pullBody(quiet: false)
        }
    }

    func pull(quiet: Bool = false) async throws -> (light: [String: Any], freshlyPaired: Bool) {
        try await exclusively {
            let freshlyPaired = try await ensureConnection(code: "", force: false)
            let light = try await pullBody(quiet: quiet)
            return (light, freshlyPaired)
        }
    }

    private func pullBody(quiet: Bool) async throws -> [String: Any] {
        var message: [String: Any] = ["op": "pull"]
        if quiet {
            message["quiet"] = true
        }
        let reply = try await roundTrip(message)
        guard (reply["op"] as? String) == "pull_ok", let light = reply["light"] as? [String: Any] else {
            throw ContiLanError.message(Self.errorText(reply) ?? "Il Desktop non ha inviato i dati.")
        }
        rememberRevision(reply)
        return light
    }

    /// Dice al Mac quante registrazioni sono cambiate, così l'avviso è lo stesso sui due lati.
    func reportExchange(toPhone: Int, toMac: Int) async {
        do {
            try await exclusively {
                try await ensureConnection(code: "", force: false)
                _ = try await roundTrip([
                    "op": "result",
                    "to_phone": toPhone,
                    "to_mac": toMac,
                ])
            }
        } catch {
            return
        }
    }

    struct RecordRef: Equatable {
        var aliases: Set<String>
        var fingerprint: String
    }

    /// Registrazioni del secondo elenco che sono nuove o diverse. La stessa riga resta la stessa anche se nel frattempo ha ricevuto l'id del cellulare, o se è uscita dalla finestra di un anno.
    static func changedCount(from before: [RecordRef], to after: [RecordRef]) -> Int {
        var count = 0
        for rec in after {
            let same = before.filter { !$0.aliases.isDisjoint(with: rec.aliases) }
            if same.isEmpty || same.allSatisfy({ $0.fingerprint != rec.fingerprint }) {
                count += 1
            }
        }
        return count
    }

    static func exchangeNotice(toPhone: Int, toMac: Int) -> String {
        var parts: [String] = []
        if toPhone > 0 {
            parts.append(exchangePhrase(toPhone, direction: "Desktop a Cellulare"))
        }
        if toMac > 0 {
            parts.append(exchangePhrase(toMac, direction: "Cellulare a Desktop"))
        }
        if parts.isEmpty {
            return "Scambio riuscito. Nessuna modifica."
        }
        return "Scambio riuscito. " + parts.joined(separator: " ")
    }

    /// Stesso avviso del Desktop quando il cellulare si accoppia, dal punto di vista del cellulare.
    static func desktopConnectedNotice(toPhone: Int = 0, toMac: Int = 0) -> String {
        var text = "Collegamento riuscito: il Desktop è collegato."
        var parts: [String] = []
        if toPhone > 0 {
            parts.append(exchangePhrase(toPhone, direction: "Desktop a Cellulare"))
        }
        if toMac > 0 {
            parts.append(exchangePhrase(toMac, direction: "Cellulare a Desktop"))
        }
        if !parts.isEmpty {
            text += " " + parts.joined(separator: " ")
        }
        return text
    }

    private static func exchangePhrase(_ count: Int, direction: String) -> String {
        if count == 1 {
            return "1 registrazione aggiunta o modificata da \(direction)."
        }
        return "\(count) registrazioni aggiunte o modificate da \(direction)."
    }

    /// Il Desktop è aperto e non c'è più nulla da inviare: toglie l'avviso lasciato a programma chiuso.
    func clearPendingNotice() async -> Bool {
        do {
            return try await exclusively {
                try await ensureConnection(code: "", force: false)
                let reply = try await roundTrip(["op": "pending", "count": 0])
                return (reply["op"] as? String) == "pending_ok"
            }
        } catch {
            return false
        }
    }

    /// Numero che cresce a ogni salvataggio del Mac. Non scarica l'elenco.
    func revision() async throws -> Int {
        try await exclusively {
            try await ensureConnection(code: "", force: false)
            let reply = try await roundTrip(["op": "revision"])
            guard (reply["op"] as? String) == "revision_ok" else {
                throw ContiLanError.message(Self.errorText(reply) ?? "Il Desktop non risponde.")
            }
            return Self.intValue(reply["revision"])
        }
    }

    func push(records: [[String: Any]]) async throws -> [String: Any] {
        try await exclusively {
            try await ensureConnection(code: "", force: false)
            let reply = try await roundTrip(["op": "push", "records": records])
            guard (reply["op"] as? String) == "push_ok", let light = reply["light"] as? [String: Any] else {
                throw ContiLanError.message(Self.errorText(reply) ?? "Il Desktop non ha confermato il salvataggio.")
            }
            rememberRevision(reply)
            return light
        }
    }

    /// Il salvataggio sul Desktop può durare quanto la finestra (fino a due minuti): non chiudere prima.
    private static let exchangeTimeoutSeconds: Double = 150

    private func acquireExchange() async {
        if !exchangeHeld {
            exchangeHeld = true
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            exchangeWaiters.append(cont)
        }
    }

    private func releaseExchange() {
        if !exchangeWaiters.isEmpty {
            exchangeWaiters.removeFirst().resume()
            return
        }
        exchangeHeld = false
    }

    private func exclusively<T>(_ body: () async throws -> T) async throws -> T {
        await acquireExchange()
        do {
            let value = try await body()
            releaseExchange()
            return value
        } catch {
            releaseExchange()
            throw error
        }
    }

    private func rememberRevision(_ reply: [String: Any]) {
        confirmedRevision = Self.intValue(reply["revision"])
    }

    private static func intValue(_ value: Any?) -> Int {
        switch value {
        case let n as Int:
            return n
        case let n as NSNumber:
            return n.intValue
        default:
            return 0
        }
    }

    static func fingerprints(of db: [String: Any]) -> [String: String] {
        var out: [String: String] = [:]
        for rec in records(in: db) {
            let fp = fingerprint(rec)
            for key in aliasKeys(rec) {
                out[key] = fp
            }
        }
        return out
    }

    static func recordRefs(of db: [String: Any]) -> [RecordRef] {
        records(in: db).compactMap { rec in
            let aliases = Set(aliasKeys(rec))
            if aliases.isEmpty { return nil }
            return RecordRef(aliases: aliases, fingerprint: fingerprint(rec))
        }
    }

    /// Righe nuove o diverse dall'ultimo colloquio. Se manca l'id del telefono, ne assegna uno.
    static func dirtyRecords(in db: inout [String: Any], baseline: [String: String]) -> [[String: Any]] {
        guard var years = db["years"] as? [[String: Any]] else { return [] }
        var dirty: [[String: Any]] = []
        for yi in years.indices {
            guard var recs = years[yi]["records"] as? [[String: Any]] else { continue }
            var changed = false
            for ri in recs.indices {
                var rec = recs[ri]
                let fp = fingerprint(rec)
                let keys = aliasKeys(rec)
                if keys.contains(where: { baseline[$0] == fp }) {
                    continue
                }
                var ident = identity(rec)
                if text(rec["conti_light_record_id"]).isEmpty {
                    rec["conti_light_record_id"] = UUID().uuidString
                    recs[ri] = rec
                    changed = true
                    ident = identity(rec)
                }
                if !ident.isEmpty {
                    dirty.append(rec)
                }
            }
            if changed {
                years[yi]["records"] = recs
            }
        }
        db["years"] = years
        return dirty
    }

    /// Tiene le righe non ancora confermate dal Mac sopra l'elenco appena scaricato.
    /// ``confirmed`` è l'ultimo elenco già concordato: una riga uscita dalla finestra di un anno non è una modifica del cellulare.
    static func applyingUnsent(
        _ pending: [String: Any],
        onto mac: [String: Any],
        confirmed: [String: String]? = nil
    ) -> (merged: [String: Any], unsent: [[String: Any]]) {
        var pendingDb = pending
        let baseline = confirmed ?? fingerprints(of: mac)
        let unsent = dirtyRecords(in: &pendingDb, baseline: baseline)
        guard !unsent.isEmpty else { return (mac, []) }
        var merged = mac
        var years = merged["years"] as? [[String: Any]] ?? []
        for rec in unsent {
            let ident = identity(rec)
            let yearNum = intValue(rec["year"])
            if let yi = years.firstIndex(where: { intValue($0["year"]) == yearNum }) {
                var recs = years[yi]["records"] as? [[String: Any]] ?? []
                if let ri = recs.firstIndex(where: { identity($0) == ident }) {
                    recs[ri] = rec
                } else {
                    recs.append(rec)
                }
                years[yi]["records"] = recs
            } else {
                years.append(["year": yearNum, "records": [rec]])
            }
        }
        merged["years"] = years
        return (merged, unsent)
    }

    private static let fingerprintKeys = [
        "year", "date_iso", "amount_eur", "note", "category_code",
        "account_primary_code", "account_secondary_code", "cheque", "is_cancelled",
    ]

    private static func records(in db: [String: Any]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let years = db["years"] as? [[String: Any]] ?? []
        for year in years {
            let recs = year["records"] as? [[String: Any]] ?? []
            out.append(contentsOf: recs)
        }
        return out
    }

    private static func aliasKeys(_ rec: [String: Any]) -> [String] {
        var keys: [String] = []
        let rid = text(rec["conti_light_record_id"])
        let legacy = text(rec["legacy_registration_key"])
        if !rid.isEmpty { keys.append("id:\(rid)") }
        if !legacy.isEmpty { keys.append("leg:\(legacy)") }
        return keys
    }

    private static func identity(_ rec: [String: Any]) -> String {
        aliasKeys(rec).first ?? ""
    }

    private static func fingerprint(_ rec: [String: Any]) -> String {
        fingerprintKeys.map { "\($0)=\(canonical($0, rec[$0]))" }.joined(separator: "|")
    }

    private static func canonical(_ key: String, _ value: Any?) -> String {
        switch key {
        case "is_cancelled":
            let raw = text(value).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if raw.isEmpty || raw == "0" || raw == "false" { return "false" }
            return "true"
        case "date_iso":
            let raw = text(value).trimmingCharacters(in: .whitespacesAndNewlines)
            return raw.count >= 10 ? String(raw.prefix(10)) : raw
        case "amount_eur":
            return canonicalAmount(value)
        case "year":
            let raw = text(value).trimmingCharacters(in: .whitespacesAndNewlines)
            if let n = Int(raw.split(separator: ".").first ?? "") { return String(n) }
            return raw
        default:
            return text(value).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func canonicalAmount(_ value: Any?) -> String {
        let raw = text(value).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return "" }
        let negative = raw.hasPrefix("-")
        let body = raw.replacingOccurrences(of: ",", with: ".").filter { $0.isNumber || $0 == "." }
        guard var dec = Decimal(string: body, locale: Locale(identifier: "en_US_POSIX")) else {
            return raw
        }
        if negative { dec = -dec }
        let fmt = NumberFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.numberStyle = .decimal
        fmt.minimumFractionDigits = 2
        fmt.maximumFractionDigits = 2
        fmt.usesGroupingSeparator = false
        let shown = fmt.string(from: dec < 0 ? NSDecimalNumber(decimal: -dec) : NSDecimalNumber(decimal: dec)) ?? body
        return dec < 0 ? "-" + shown : shown
    }

    private static func text(_ value: Any?) -> String {
        switch value {
        case let s as String:
            return s
        case let b as Bool:
            return b ? "true" : "false"
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return n.boolValue ? "true" : "false"
            }
            return n.stringValue
        default:
            return ""
        }
    }

    @discardableResult
    private func ensureConnection(code: String, force: Bool) async throws -> Bool {
        if !force, ready, connection != nil, !keyText.isEmpty {
            return false
        }
        connection?.cancel()
        connection = nil
        ready = false
        let endpoint = try await browse()
        let conn = NWConnection(to: endpoint, using: .tcp)
        connection = conn
        do {
            try await waitUntilReady(conn)
        } catch {
            ready = false
            connection = nil
            throw error
        }
        ready = true
        let host = Self.remoteHost(conn)
        let tokens = tokensToTry(code: code, host: host)
        let typedCode = !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        var lastError: Error = ContiLanError.message("Accoppiamento rifiutato.")
        for (index, token) in tokens.enumerated() {
            do {
                let paired = try await roundTrip(pairMessage(code: code, token: token), seal: false)
                guard (paired["op"] as? String) == "pair_ok" else {
                    throw ContiLanError.message(Self.errorText(paired) ?? "Accoppiamento rifiutato.")
                }
                if let receivedToken = paired["token"] as? String, !receivedToken.isEmpty {
                    keepToken(receivedToken, sent: token, host: host)
                }
                if let received = paired["fernet_key"] as? String, FernetDecryptor(keyFileContents: received) != nil {
                    keyText = received
                    storeKey(received)
                }
                guard !keyText.isEmpty else {
                    throw ContiLanError.message("Il Desktop non ha consegnato la chiave.")
                }
                return true
            } catch {
                lastError = error
                guard !typedCode, Self.isPairingCodeRejection(error), index + 1 < tokens.count else { throw error }
                connection?.cancel()
                connection = nil
                ready = false
                let again = NWConnection(to: endpoint, using: .tcp)
                connection = again
                do {
                    try await waitUntilReady(again)
                } catch {
                    ready = false
                    connection = nil
                    throw error
                }
                ready = true
            }
        }
        throw lastError
    }

    /// Il token del Mac resta il primo. Un altro Desktop si prova solo se il Mac viene rifiutato.
    private func tokensToTry(code: String, host: String) -> [String] {
        if !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return [savedToken]
        }
        var list: [String] = []
        let known = hostToken(host)
        if !known.isEmpty { list.append(known) }
        if !savedToken.isEmpty && !list.contains(savedToken) { list.append(savedToken) }
        if !windowsToken.isEmpty && !list.contains(windowsToken) { list.append(windowsToken) }
        if list.isEmpty { list.append("") }
        return list
    }

    private func keepToken(_ received: String, sent: String, host: String) {
        if !host.isEmpty {
            var map = hostTokens()
            map[host] = received
            if let data = try? JSONSerialization.data(withJSONObject: map) {
                UserDefaults.standard.set(data, forKey: hostTokensKey)
            }
        }
        if sent.isEmpty || sent == received {
            if savedToken.isEmpty || sent == savedToken {
                savedToken = received
            } else {
                windowsToken = received
            }
            return
        }
        windowsToken = received
    }

    private func hostTokens() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: hostTokensKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return obj
    }

    private func hostToken(_ host: String) -> String {
        guard !host.isEmpty else { return "" }
        return hostTokens()[host] ?? ""
    }

    private static func remoteHost(_ conn: NWConnection) -> String {
        guard case let .hostPort(host, _) = conn.currentPath?.remoteEndpoint else { return "" }
        switch host {
        case .ipv4(let address):
            return "\(address)"
        case .ipv6(let address):
            return "\(address)"
        case .name(let name, _):
            return name
        @unknown default:
            return ""
        }
    }

    private func storeKey(_ key: String) {
        UserDefaults.standard.set(key, forKey: keyDefaults)
        deleteKeychainKey()
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keychainAccount,
            kSecValueData as String: Data(key.utf8),
        ]
        SecItemAdd(query as CFDictionary, nil)
    }

    private func readStoredKey() -> String {
        if let text = UserDefaults.standard.string(forKey: keyDefaults), !text.isEmpty {
            return text
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    private func deleteStoredKey() {
        UserDefaults.standard.removeObject(forKey: keyDefaults)
        deleteKeychainKey()
    }

    private func deleteKeychainKey() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: keychainAccount,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func pairMessage(code: String, token: String) -> [String: Any] {
        var msg: [String: Any] = ["op": "pair", "token": token]
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            msg["code"] = trimmed
        }
        return msg
    }

    private func browse() async throws -> NWEndpoint {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<NWEndpoint, Error>) in
            let browser = NWBrowser(for: .bonjour(type: "_conticdc._tcp", domain: "local."), using: .tcp)
            let gate = NSLock()
            var done = false
            func finish(_ result: Result<NWEndpoint, Error>) {
                gate.lock()
                defer { gate.unlock() }
                guard !done else { return }
                done = true
                browser.cancel()
                switch result {
                case .success(let endpoint):
                    cont.resume(returning: endpoint)
                case .failure(let error):
                    cont.resume(throwing: error)
                }
            }
            browser.browseResultsChangedHandler = { results, _ in
                let home = results.first { result in
                    if case let .service(name, _, _, _) = result.endpoint {
                        return name == "Conti di casa"
                    }
                    return false
                }
                if let found = home {
                    finish(.success(found.endpoint))
                }
            }
            browser.stateUpdateHandler = { state in
                if case .failed(let error) = state {
                    finish(.failure(error))
                }
            }
            browser.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) {
                finish(.failure(ContiLanError.message(
                    "Conti di casa non è in ascolto. Apri l'app sul Desktop, sulla stessa rete Wi-Fi. Al primo collegamento inserisci il codice."
                )))
            }
        }
    }

    private func waitUntilReady(_ conn: NWConnection) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let gate = NSLock()
            var done = false
            func finish(_ result: Result<Void, Error>) {
                gate.lock()
                defer { gate.unlock() }
                guard !done else { return }
                done = true
                switch result {
                case .success:
                    cont.resume()
                case .failure(let error):
                    cont.resume(throwing: error)
                }
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    finish(.success(()))
                case .failed(let error):
                    finish(.failure(error))
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 8) {
                finish(.failure(ContiLanError.message("Il Desktop non risponde.")))
            }
        }
    }

    private func roundTrip(_ message: [String: Any], seal: Bool = true) async throws -> [String: Any] {
        let body = try jsonData(message)
        let wire: Data
        if seal {
            guard let encryptor = FernetEncryptor(keyFileContents: keyText) else {
                throw ContiLanError.message("Accoppiamento mancante.")
            }
            let token = try encryptor.encryptToUTF8String(plaintext: body)
            wire = try jsonData(["op": "sealed", "payload": token])
        } else {
            wire = body
        }
        var frame = Data(count: 4)
        let n = UInt32(wire.count)
        frame[0] = UInt8((n >> 24) & 0xff)
        frame[1] = UInt8((n >> 16) & 0xff)
        frame[2] = UInt8((n >> 8) & 0xff)
        frame[3] = UInt8(n & 0xff)
        frame.append(wire)
        let exchange = UUID()
        exchangeId = exchange
        queue.asyncAfter(deadline: .now() + Self.exchangeTimeoutSeconds) {
            Task { await self.expireExchange(exchange) }
        }
        do {
            try await send(frame)
            let header = try await receive(4)
            let bytes = [UInt8](header)
            let size = (Int(bytes[0]) << 24) | (Int(bytes[1]) << 16) | (Int(bytes[2]) << 8) | Int(bytes[3])
            guard size > 0, size <= 16 * 1024 * 1024 else {
                throw ContiLanError.message("Risposta del Desktop troppo grande.")
            }
            let payload = try await receive(size)
            guard var reply = try jsonObject(payload) else {
                throw ContiLanError.message("Risposta del Desktop illeggibile.")
            }
            if (reply["op"] as? String) == "sealed" {
                guard let decryptor = FernetDecryptor(keyFileContents: keyText) else {
                    throw ContiLanError.message("Accoppiamento mancante.")
                }
                let token = reply["payload"] as? String ?? ""
                let clear = try decryptor.decrypt(encFileContents: Data(token.utf8))
                guard let opened = try jsonObject(clear) else {
                    throw ContiLanError.message("Risposta del Desktop illeggibile.")
                }
                reply = opened
            }
            exchangeId = UUID()
            return reply
        } catch {
            if exchangeId == exchange {
                exchangeId = UUID()
            }
            ready = false
            connection?.cancel()
            connection = nil
            throw error
        }
    }

    private func expireExchange(_ id: UUID) {
        guard id == exchangeId else { return }
        ready = false
        connection?.cancel()
        connection = nil
    }

    private func send(_ data: Data) async throws {
        guard let connection else {
            throw ContiLanError.message("Nessun collegamento con il Desktop.")
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume()
                }
            })
        }
    }

    private func receive(_ count: Int) async throws -> Data {
        guard let connection else {
            throw ContiLanError.message("Nessun collegamento con il Desktop.")
        }
        let ioQueue = queue
        var got = Data()
        while got.count < count {
            let need = count - got.count
            let chunk: Data = try await withCheckedThrowingContinuation { cont in
                func pump() {
                    connection.receive(minimumIncompleteLength: 1, maximumLength: need) { data, _, isComplete, error in
                        if let error {
                            cont.resume(throwing: error)
                            return
                        }
                        if let data, !data.isEmpty {
                            cont.resume(returning: data)
                            return
                        }
                        if isComplete {
                            cont.resume(throwing: ContiLanError.message("Il Desktop ha chiuso il collegamento."))
                            return
                        }
                        // Nessun byte e connessione ancora aperta: non è il Desktop spento.
                        ioQueue.asyncAfter(deadline: .now() + 0.05) { pump() }
                    }
                }
                pump()
            }
            got.append(chunk)
        }
        return got
    }

    private func jsonData(_ obj: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj) else {
            throw ContiLanError.message("Registrazione non inviabile.")
        }
        return data
    }

    private func jsonObject(_ data: Data) throws -> [String: Any]? {
        let obj = try JSONSerialization.jsonObject(with: data)
        return obj as? [String: Any]
    }

    private static func errorText(_ reply: [String: Any]) -> String? {
        let text = reply["error"] as? String ?? ""
        return text.isEmpty ? nil : text
    }
}
