import Foundation
import CryptoKit
#if canImport(UIKit)
import UIKit
#endif

public struct ContiSession {
    public let isRegistered: Bool
    public let userEmail: String
}

/// Come ordinare l’elenco movimenti (scheda home).
public enum ContiMovimentiListSort: String, CaseIterable, Sendable {
    case dateNewestFirst
    case registrationNewestFirst
}

/// Una riga lista per la UI (movimenti da `years[].records[]`).
public struct ContiRecordRow: Identifiable, Hashable, Sendable {
    public let id: String
    public let year: Int
    public let dateIso: String
    /// Data mostrata (es. `dd/MM/yyyy` da ISO).
    public let dateDisplay: String
    /// Nome categoria senza segno iniziale (+/−).
    public let categoryDisplay: String
    public let accountPrimary: String
    public let accountSecondary: String
    /// Valore numerico per colore/format; `nil` se il testo non è interpretabile.
    public let amountValue: Decimal?
    public let amountRawFallback: String
    public let note: String
    public let isCancelled: Bool
    public let sourceIndex: Int
    /// `registration_number` globale; 0 se assente.
    public let registrationNumber: Int
    /// Chiave fissa `legacy_registration_key` (match nel JSON).
    public let legacyRegistrationKey: String
    /// Stesso campo sessione; vuoto se non da app light.
    public let contiLightRecordId: String
    /// Con `false` in casi rari; in genere ogni riga in elenco è modificabile o annullabile (desktop o iPhone).
    public let canEditOnLight: Bool
}

/// Saldi per conto: stesse colonne del footer «Saldi» desktop (carte di credito: spese CC sulla colonna di riferimento).
public struct ContiSaldRiga: Identifiable, Hashable, Sendable {
    public let id: String
    public let accountName: String
    public let saldoAssoluto: Decimal
    public let saldoOggi: Decimal
    /// True se il conto è marcato come carta nel piano (ultimo anno).
    public let isCreditCard: Bool
    /// Registrazioni con data successiva al cutoff (stesso significato del desktop).
    public let speseFuture: Decimal
    public let speseCC: Decimal
    /// Per conti non-carta: saldo assoluto + impegni per carte; per carta: zero in tabella desktop.
    public let disponibilita: Decimal
}

/// Voce piano categorie per la scheda immissione (ultimo anno), come «Nuove registrazioni» sul desktop.
public struct ContiImmissioneCategoria: Hashable, Sendable {
    public let code: String
    public let displayName: String
    /// Nome categoria così com’è nel piano JSON (prefisso segno `+`/`-`/`=` incluso), come ``category_name`` sul desktop.
    public let storageName: String
    public let planNote: String
}

/// Voce piano conti per la scheda immissione (codice 1…n come sul desktop).
public struct ContiImmissioneConto: Hashable, Sendable {
    public let code: String
    public let name: String
    public let isCreditCard: Bool
    /// Nome conto di riferimento (solo lettura, come sul desktop); vuoto se non carta o senza riferimento.
    public let referenceAccountName: String
}

public enum ContiDBError: Error {
    case cannotReadKey
    case cannotReadEnc
    case cannotDecrypt
    case cannotEncrypt
    case invalidJSON
}

/// Validazione / salvataggio immissione da app light.
public enum ContiLightImmissioneError: Error, LocalizedError {
    case message(String)

    public var errorDescription: String? {
        switch self {
        case .message(let s): return s
        }
    }
}

extension ContiDBError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .cannotReadKey:
            return "File .key illeggibile o chiave Fernet non valida."
        case .cannotReadEnc:
            return "File .enc illeggibile dal percorso scelto."
        case .cannotDecrypt:
            return "Decrittazione fallita: .enc e .key non corrispondono o file corrotto."
        case .cannotEncrypt:
            return "Crittazione fallita (chiave o dati non validi)."
        case .invalidJSON:
            return "Contenuto decrittato non è JSON valido."
        }
    }
}

/// Caricamento DB e login allineati a `iphone_light/light_auth.py` + `crypto_db.py`.
/// `nonisolated`: I/O file e attesa Dropbox devono restare fuori dal MainActor (login in background, Allinea).
nonisolated public enum ContiDatabase {
    public typealias LightSaldiTotalsNonCc = (
        abs: Decimal,
        sf: Decimal,
        dispOggi: Decimal,
        scc: Decimal,
        disp: Decimal
    )

    private typealias LightSaldiFiveRows = (
        saldoOggi: [Decimal],
        speseFuture: [Decimal],
        disponibilitaOggi: [Decimal],
        speseCc: [Decimal],
        disponibilita: [Decimal],
        totals: LightSaldiTotalsNonCc
    )

    /// Oltre questa soglia (JSON in chiaro) il login usa solo `user_profile` (file .enc molto grande).
    /// Il file **sidecar** ``*_light.enc`` del desktop è piccolo: resta sotto soglia e si fa parse completo (Movimenti).
    private static let fullJSONParseThresholdBytes = 25 * 1024 * 1024

    public static let contiLightRecordIdKey = "conti_light_record_id"

    private static let movimentiListSyntheticRowKeyPrefix = "__row__:"

    private static let contiLightEditSupersedesYearKey = "conti_light_edit_supersedes_year"
    private static let contiLightEditSupersedesLegacyKeyKey = "conti_light_edit_supersedes_legacy_key"
    private static let contiLightEditSupersedesSourceIndexKey = "conti_light_edit_supersedes_source_index"

    /// Chiave usata in lista se manca `legacy_registration_key` nel JSON: `__row__:<anno>:<source_index>`.
    public static func movimentiListKeyForSessionRecord(_ r: [String: Any], year: Int) -> String {
        let k = (r["legacy_registration_key"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !k.isEmpty { return k }
        let si = intFromJSON(r["source_index"])
        return "\(movimentiListSyntheticRowKeyPrefix)\(year):\(si)"
    }

    /// `listKey` come in ``ContiRecordRow.legacyRegistrationKey`` (chiave reale o sintetica `__row__:`).
    public static func findSessionRecordIndicesByListKey(
        _ db: [String: Any],
        listKey: String
    ) -> (yIdx: Int, rIdx: Int)? {
        let k0 = listKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k0.isEmpty, let allYears = db["years"] as? [[String: Any]] else { return nil }
        if k0.hasPrefix(movimentiListSyntheticRowKeyPrefix) {
            let rest = String(k0.dropFirst(movimentiListSyntheticRowKeyPrefix.count))
            let parts = rest.split(separator: ":")
            guard parts.count == 2, let y = Int(parts[0]), let si = Int(parts[1]) else { return nil }
            for (yi, yd) in allYears.enumerated() {
                if intFromJSON(yd["year"]) != y { continue }
                for (ri, r) in coerceToArrayOfStringKeyedDicts(yd["records"]).enumerated() {
                    if intFromJSON(r["source_index"]) == si { return (yi, ri) }
                }
            }
            return nil
        }
        for (yi, yd) in allYears.enumerated() {
            for (ri, r) in coerceToArrayOfStringKeyedDicts(yd["records"]).enumerated() {
                if stringFromJSON(r["legacy_registration_key"]) == k0 { return (yi, ri) }
            }
        }
        return nil
    }

    /*
     Stima memoria (ordine di grandezza) se in futuro l’app iOS caricasse/aggiornasse anche il `.enc` **completo**
     (es. ~25.000 registrazioni desktop) oltre al light (~1.200 righe):

     - JSON decrittato su disco: spesso ~15–40 MB per 20–25k movimenti (dipende da note e campi).
     - `JSONSerialization` → `[String: Any]` annidati: tipicamente **2–4×** il peso del JSON grezzo in picco (oggetti Swift/NSDictionary).
     - Durante un salvataggio: in copia potrebbero coesistere **vecchio dizionario + stringa JSON serializzata + token Fernet**: picco spesso **~60–120 MB** aggiuntivi oltre al footprint dell’app, per pochi secondi.
     - Il solo file **light** resta nell’ordine **1–5 MB** in RAM dopo parse: trascurabile rispetto al completo.

     Conclusione: aggiornare il `.enc` pieno da iOS è **fattibile** su iPhone recenti (4+ GB RAM), ma conviene evitare duplicati in memoria (serializzare/streammare) e testare su dispositivi con 2 GB. Non è implementato qui: manca ancora Fernet **encrypt** lato Swift e la politica di merge con Dropbox.
     */

    /// Solo le chiavi necessarie al login (il decoder ignora `years` e il resto senza caricarli in `[String: Any]` annidati).
    private struct LoginOnlyJSON: Decodable {
        struct UserProfileDTO: Decodable {
            let display_name_suffix: String?
            let email: String?
            let password_hash: String?
            let salt: String?
            let registration_verified: FlexibleBool?
            /// Soglia UTC (ISO) per accettare REGISTRA:/REGISTRATO: su IMAP (desktop); opzionale.
            let registration_poll_not_before_iso: String?
        }

        struct SecurityConfigDTO: Decodable {
            let admin_notify_email: String?
            let email_verified_ok: FlexibleBool?
        }

        let user_profile: UserProfileDTO?
        let security_config: SecurityConfigDTO?
    }

    /// Decodifica bool da JSON anche se in passato fosse salvato come 0/1.
    private struct FlexibleBool: Decodable {
        let value: Bool
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let b = try? c.decode(Bool.self) {
                value = b
            } else if let i = try? c.decode(Int.self) {
                value = i != 0
            } else {
                throw DecodingError.dataCorruptedError(in: c, debugDescription: "Expected Bool or Int")
            }
        }
    }

    /// Decrittazione a partire da dati già letti (modalità login: parser completo sotto soglia, ridotto oltre soglia).
    public static func loadEncryptedDB(encData: Data, keyString: String) throws -> [String: Any] {
        try decryptPayload(encData: encData, keyString: keyString, loginOnly: true)
    }

    /// Decrittazione forzando il parse JSON completo (usare per merge/salvataggio del DB completo).
    public static func loadEncryptedDBFull(encData: Data, keyString: String) throws -> [String: Any] {
        try decryptPayload(encData: encData, keyString: keyString, loginOnly: false)
    }

    private static func decryptPayload(encData: Data, keyString: String, loginOnly: Bool) throws -> [String: Any] {
        guard let fernet = FernetDecryptor(keyFileContents: keyString) else {
            throw ContiDBError.cannotReadKey
        }
        let plain: Data
        do {
            plain = try fernet.decrypt(encFileContents: encData)
        } catch {
            throw ContiDBError.cannotDecrypt
        }
        return loginOnly ? (try parseJSONForLogin(plain: plain)) : (try parseJSONFull(plain: plain))
    }

    private static func parseJSONForLogin(plain: Data) throws -> [String: Any] {
        if plain.count <= fullJSONParseThresholdBytes {
            return try autoreleasepool {
                guard let obj = try JSONSerialization.jsonObject(with: plain, options: []) as? [String: Any] else {
                    throw ContiDBError.invalidJSON
                }
                return obj
            }
        }
        let dec = JSONDecoder()
        let login = try dec.decode(LoginOnlyJSON.self, from: plain)
        return dictionaryForLogin(from: login)
    }

    private static func parseJSONFull(plain: Data) throws -> [String: Any] {
        try autoreleasepool {
            guard let obj = try JSONSerialization.jsonObject(with: plain, options: []) as? [String: Any] else {
                throw ContiDBError.invalidJSON
            }
            return obj
        }
    }

    private static func dictionaryForLogin(from decoded: LoginOnlyJSON) -> [String: Any] {
        var db: [String: Any] = [:]
        if let up = decoded.user_profile {
            var upDict: [String: Any] = [:]
            upDict["display_name_suffix"] = up.display_name_suffix ?? ""
            upDict["email"] = up.email ?? ""
            upDict["password_hash"] = up.password_hash ?? ""
            upDict["salt"] = up.salt ?? ""
            upDict["registration_verified"] = up.registration_verified?.value ?? false
            if let iso = up.registration_poll_not_before_iso {
                upDict["registration_poll_not_before_iso"] = iso
            }
            db["user_profile"] = upDict
        }
        if let sc = decoded.security_config {
            db["security_config"] = [
                "admin_notify_email": sc.admin_notify_email ?? "",
                "email_verified_ok": sc.email_verified_ok?.value ?? false,
            ]
        }
        return db
    }

    /// Cartella del file ``.enc`` principale (stessa cartella di ``.key`` e ``*_light.enc``).
    public static func perUserEncBaseDirectory(primaryEnc: URL) -> URL {
        primaryEnc.deletingLastPathComponent()
    }

    public static func perUserEncURL(primaryEnc: URL, email: String) -> URL {
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(em.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(20)
        return perUserEncBaseDirectory(primaryEnc: primaryEnc)
            .appendingPathComponent("conti_utente_\(hex).enc", isDirectory: false)
    }

    /// Stem `conti_utente_<20 hex>` (stesso criterio di `perUserEncURL`, senza `.enc`).
    public nonisolated static func userEncFilenameStem(forEmail email: String) -> String {
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data(em.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined().prefix(20)
        return "conti_utente_\(hex)"
    }

    /// Solo sidecar **light** (mai il `.enc` pieno), nella stessa cartella del `.key`.
    public nonisolated static func userDatabaseEncURLCandidates(inFolder folder: URL, email: String) -> [URL] {
        let stem = userEncFilenameStem(forEmail: email)
        let dir = folder.standardizedFileURL
        return [dir.appendingPathComponent("\(stem)_light.enc", isDirectory: false)]
    }

    public nonisolated static func firstExistingURL(in candidates: [URL]) -> URL? {
        for u in candidates {
            if FileManager.default.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    /// Tutti i sidecar light dell’utente, comprese le «conflicted copy».
    /// Il File Provider può tenere il nome canonico fermo a una copia vecchia e il file aggiornato sotto un altro nome.
    public nonisolated static func lightFileCandidates(inFolder folder: URL, email: String) -> [URL] {
        let stem = userEncFilenameStem(forEmail: email)
        let lightPrefix = "\(stem)_light".lowercased()
        let fullName = "\(stem).enc".lowercased()
        let fm = FileManager.default
        let listed = (try? fm.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var out: [URL] = []
        for url in listed {
            let lower = url.lastPathComponent.lowercased()
            guard lower.hasSuffix(".enc") else { continue }
            guard lower != fullName else { continue }
            guard !lower.hasSuffix("_backup.enc") else { continue }
            guard lower.hasPrefix(lightPrefix) else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if size > 12_000_000 { continue }
            out.append(url)
        }
        if let exact = resolvePrimaryEncURL(inFolder: folder, email: email),
           !out.contains(where: { $0.lastPathComponent == exact.lastPathComponent }) {
            out.append(exact)
        }
        return out.sorted { contentModificationDate($0) > contentModificationDate($1) }
    }

    /// Legge i sidecar light (anche le copie in conflitto) e tiene quello con `light_sidecar_generated_at` più recente.
    public static func readFreshestLightDatabase(
        inFolder folder: URL,
        email: String,
        keyString: String,
        preferredURL: URL?
    ) throws -> (db: [String: Any], url: URL, generatedDay: String?) {
        var urls = lightFileCandidates(inFolder: folder, email: email)
        if let preferredURL {
            let already = urls.contains { $0.standardizedFileURL.path == preferredURL.standardizedFileURL.path }
            if !already {
                urls.insert(preferredURL, at: 0)
            }
        }
        if urls.isEmpty {
            throw ContiDBError.cannotReadEnc
        }
        var capped = Array(urls.prefix(8))
        func alreadyListed(_ url: URL) -> Bool {
            capped.contains { $0.standardizedFileURL.path == url.standardizedFileURL.path }
        }
        if let preferredURL, !alreadyListed(preferredURL) {
            capped.insert(preferredURL, at: 0)
        }
        if let canonical = resolvePrimaryEncURL(inFolder: folder, email: email), !alreadyListed(canonical) {
            capped.append(canonical)
        }
        struct Rank {
            var day: String
            var url: URL
            var db: [String: Any]
            var picked: Bool
            var canonical: Bool
            var mtime: Date
        }
        var best: Rank?
        var lastError: Error = ContiDBError.cannotReadEnc
        for url in capped {
            do {
                let data = try readEncBytesOnce(url)
                let db = try decryptPayload(encData: data, keyString: keyString, loginOnly: true)
                let day = lightSidecarGeneratedDay(db) ?? ""
                let rank = Rank(
                    day: day,
                    url: url,
                    db: db,
                    picked: preferredURL?.standardizedFileURL.path == url.standardizedFileURL.path,
                    canonical: !dropboxConflictedEncNamePatternMatches(url.lastPathComponent),
                    mtime: contentModificationDate(url)
                )
                if let current = best {
                    if rank.day != current.day {
                        if rank.day > current.day { best = rank }
                    } else if rank.picked != current.picked {
                        if rank.picked { best = rank }
                    } else if rank.canonical != current.canonical {
                        if rank.canonical { best = rank }
                    } else if rank.mtime > current.mtime {
                        best = rank
                    }
                } else {
                    best = rank
                }
            } catch {
                lastError = error
            }
        }
        guard let best else { throw lastError }
        return (best.db, best.url, best.day.isEmpty ? nil : best.day)
    }

    /// Una sola lettura coordinata, senza l’attesa doppia usata al salvataggio.
    private static func readEncBytesOnce(_ url: URL) throws -> Data {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
            result = Result {
                let fm = FileManager.default
                let tmp = fm.temporaryDirectory.appendingPathComponent("conti-light-pick-\(UUID().uuidString).enc")
                if fm.fileExists(atPath: tmp.path) {
                    try? fm.removeItem(at: tmp)
                }
                try fm.copyItem(at: readURL, to: tmp)
                defer { try? fm.removeItem(at: tmp) }
                let data = try Data(contentsOf: tmp, options: [.uncached])
                if data.isEmpty { throw ContiDBError.cannotReadEnc }
                return data
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else { throw ContiDBError.cannotReadEnc }
        return try result.get()
    }

    /// File `*_light.enc` per l’email; mai database completi e mai «conflicted copy».
    /// Preferisce l’URL restituito dall’elenco del File Provider (identità attuale), non un path ricostruito
    /// che può ancora puntare alla materializzazione vecchia.
    public nonisolated static func resolvePrimaryEncURL(inFolder folder: URL, email: String) -> URL? {
        let wanted = "\(userEncFilenameStem(forEmail: email))_light.enc"
        let listed = lightEncURLs(inFolder: folder).filter {
            $0.lastPathComponent.compare(wanted, options: [.caseInsensitive]) == .orderedSame
        }
        if let best = listed.max(by: { contentModificationDate($0) < contentModificationDate($1) }) {
            return best
        }
        return firstExistingURL(in: userDatabaseEncURLCandidates(inFolder: folder, email: email))
    }

    /// Cartella dati del desktop: chiave e database completo nella stessa directory.
    /// Un `*_light.enc` da solo non basta, così non si tratta come dati una cartella Dropbox qualsiasi.
    public nonisolated static func folderLooksLikeDesktopDataFolder(_ folder: URL) -> Bool {
        guard preferredKeyFileURL(inFolder: folder) != nil else { return false }
        return fullUserEncURL(inFolder: folder) != nil
    }

    /// `nil` se l’elenco non è leggibile, è vuoto, oppure c’è già la chiave o il database completo.
    /// Messaggio solo se la cartella ha altri file e non è quella dei dati (es. un `*_light.enc` finito altrove).
    public nonisolated static func rejectReasonIfNotDesktopDataFolder(_ folder: URL) -> String? {
        guard let listed = try? FileManager.default.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        if listed.isEmpty { return nil }
        if folderLooksLikeDesktopDataFolder(folder) { return nil }
        let hasKey = listed.contains { $0.pathExtension.lowercased() == "key" }
        if hasKey || fullUserEncURL(inFolder: folder) != nil { return nil }
        let name = folder.lastPathComponent
        return """
        La cartella «\(name)» non contiene conti_di_casa.key e il database completo. \
        I file dati stanno in Dropbox → ContiCursor. Riseleziona quella cartella: \
        il file .enc non viene cercato né creato altrove.
        """
    }

    /// Database completo `conti_utente_*.enc` (mai sidecar, backup o copia in conflitto).
    public nonisolated static func fullUserEncURL(inFolder folder: URL) -> URL? {
        let listed = (try? FileManager.default.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        for url in listed {
            let lower = url.lastPathComponent.lowercased()
            guard lower.hasPrefix("conti_utente_"), lower.hasSuffix(".enc") else { continue }
            if lower.contains("_light") || lower.hasSuffix("_backup.enc") { continue }
            if dropboxConflictedEncNamePatternMatches(url.lastPathComponent) { continue }
            return url
        }
        return nil
    }

    public nonisolated static func lightEncURLIsInsideDataFolder(_ encURL: URL, folder: URL) -> Bool {
        encURL.deletingLastPathComponent().standardizedFileURL.path
            == folder.standardizedFileURL.path
    }

    /// Un file `.key` nella cartella (preferenza `conti_di_casa.key`).
    public static func preferredKeyFileURL(inFolder folder: URL) -> URL? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let keys = urls.filter { $0.pathExtension.lowercased() == "key" }
        if let exact = keys.first(where: { $0.lastPathComponent == "conti_di_casa.key" }) {
            return exact
        }
        return keys.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }.first
    }

    /// Euristica Dropbox / Files (analoga a `cloud_sync_wait.path_looks_under_dropbox` del desktop).
    /// Su iPhone il path del File Provider è spesso `…/File Provider Storage/…` o `com.getdropbox.Dropbox`,
    /// **senza** `/Dropbox/` come sul Mac: senza questi match l’app trattava il file come locale e leggeva la cache.
    public nonisolated static func pathLooksUnderDropbox(_ url: URL) -> Bool {
        let p = url.standardizedFileURL.path.lowercased()
        if p.contains("/cloudstorage/dropbox") { return true }
        if p.contains("/dropbox/") { return true }
        if p.contains("/dropbox-") { return true }
        if p.contains("/dropbox (") { return true }
        if p.contains("dropbox") { return true }
        if p.contains("fileprovider") { return true }
        if p.contains("file provider storage") { return true }
        if p.contains("/file provider/") { return true }
        return false
    }

    /// `URL.removeAllCachedResourceValues()` è `mutating`; NSURL espone lo stesso senza copia del path.
    private nonisolated static func dropResourceValueCache(_ url: URL) {
        (url as NSURL).removeAllCachedResourceValues()
    }

    /// Elenco `*_light.enc` nella cartella (per riallineare anche senza email già inserita).
    public nonisolated static func lightEncURLs(inFolder folder: URL) -> [URL] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { url in
            let name = url.lastPathComponent
            guard name.lowercased().hasSuffix("_light.enc") else { return false }
            return !dropboxConflictedEncNamePatternMatches(name)
        }
        .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    private nonisolated static func contentModificationDate(_ url: URL) -> Date {
        dropResourceValueCache(url)
        if let d = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
            return d
        }
        return fileFingerprint(url)?.mtime ?? .distantPast
    }

    private nonisolated static func fingerprintsEqual(
        _ a: (size: NSNumber, mtime: Date)?,
        _ b: (size: NSNumber, mtime: Date)?
    ) -> Bool {
        switch (a, b) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.size.int64Value == rhs.size.int64Value
                && abs(lhs.mtime.timeIntervalSince(rhs.mtime)) < 0.001
        default:
            return false
        }
    }

    private nonisolated static func bumpFileProviderDirectoryListing(_ folder: URL) {
        dropResourceValueCache(folder)
        _ = try? FileManager.default.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: [
                .contentModificationDateKey,
                .fileSizeKey,
                .ubiquitousItemDownloadingStatusKey,
                .ubiquitousItemIsDownloadingKey,
            ],
            options: [.skipsHiddenFiles]
        )
    }

    /// Chiede al File Provider (Dropbox/Files) la copia **cloud**, non quella materializzata all’ultimo accesso.
    /// `forceEvict`: scarta la copia locale (spesso ferma all’app scaduta) e la riscarica; va usato al login / «Allinea».
    @discardableResult
    public nonisolated static func requestFreshCloudMaterialization(
        of url: URL,
        forceEvict: Bool,
        maxWaitSeconds: TimeInterval = 45
    ) -> TimeInterval {
        guard pathLooksUnderDropbox(url) else { return 0 }
        let t0 = Date().timeIntervalSinceReferenceDate
        dropResourceValueCache(url)
        bumpFileProviderDirectoryListing(url.deletingLastPathComponent())
        let before = fileFingerprint(url)

        if forceEvict {
            do {
                try FileManager.default.evictUbiquitousItem(at: url)
            } catch {
                // Non ubiquo, o provider che non espone evict: si continua con download + lettura.
            }
        }
        do {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
        } catch {
            // Stesso caso: la lettura coordinata può comunque idratare il placeholder.
        }

        let deadline = t0 + maxWaitSeconds
        let poll: TimeInterval = 0.25
        let minWait: TimeInterval = forceEvict ? 0.8 : 0
        // Dropbox spesso lascia lo stato ubiquo a nil: non trattarlo come «già aggiornato».
        let nilStatusGiveUp: TimeInterval = forceEvict ? 8 : 0
        var sawNotCurrent = false
        var stableSince = Date().timeIntervalSinceReferenceDate
        var lastFP = before
        while Date().timeIntervalSinceReferenceDate < deadline {
            dropResourceValueCache(url)
            let values = try? url.resourceValues(forKeys: [
                .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingStatusKey,
                .fileSizeKey,
            ])
            let downloading = values?.ubiquitousItemIsDownloading ?? false
            let status = values?.ubiquitousItemDownloadingStatus
            let exists = FileManager.default.fileExists(atPath: url.path)
            let fp = fileFingerprint(url)
            let size = fp?.size.int64Value ?? 0
            let waited = Date().timeIntervalSinceReferenceDate - t0
            if !fingerprintsEqual(fp, lastFP) {
                lastFP = fp
                stableSince = Date().timeIntervalSinceReferenceDate
            }
            let changed = !fingerprintsEqual(before, fp)
            let stableFor = Date().timeIntervalSinceReferenceDate - stableSince
            if status == .notDownloaded || status == .downloaded || downloading {
                sawNotCurrent = true
            }
            if waited >= minWait, exists, size > 0, !downloading {
                if !forceEvict {
                    break
                }
                if status == .current, sawNotCurrent || changed || before == nil {
                    break
                }
                // Il provider dice «current» ma i byte non sono cambiati: non bloccare l’accesso.
                if status == .current, !changed, stableFor >= 1.5 {
                    break
                }
                if changed, (status == nil || status == .current || status == .downloaded), stableFor >= 1.2 {
                    break
                }
                if status == .downloaded, !changed, waited >= 12 {
                    break
                }
                if status == nil, !changed, waited >= nilStatusGiveUp, stableFor >= 1.5 {
                    break
                }
            }
            Thread.sleep(forTimeInterval: poll)
        }
        return Date().timeIntervalSinceReferenceDate - t0
    }

    /// Evict + download dei `*_light.enc` (email nota, altrimenti tutti i sidecar nella cartella).
    public nonisolated static func realignLightEncFilesFromCloud(in folder: URL, email: String) -> String {
        bumpFileProviderDirectoryListing(folder)
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let targets: [URL]
        if !em.isEmpty, let one = resolvePrimaryEncURL(inFolder: folder, email: em) {
            targets = [one]
        } else {
            targets = lightEncURLs(inFolder: folder)
        }
        if targets.isEmpty {
            if em.isEmpty {
                return "Nessun file *_light.enc nella cartella. Inserisci l’email oppure controlla in File / Dropbox."
            }
            let stem = userEncFilenameStem(forEmail: em)
            return "File light non trovato (atteso: \(stem)_light.enc). Apri Dropbox, attendi la sync, poi riseleziona la cartella."
        }
        for u in targets {
            _ = requestFreshCloudMaterialization(of: u, forceEvict: true)
            _ = waitForFileStableIfDropbox(u, maxWaitSeconds: 60)
        }
        let names = targets.map(\.lastPathComponent).joined(separator: ", ")
        var msg = "Richiesta a Dropbox completata per \(names). Controlla la data «aggiornato» qui sotto: deve coincidere con quella in Dropbox, poi tocca Accedi."
        let ghosts = dropboxConflictedEncFilenames(inFolder: folder)
        if !ghosts.isEmpty {
            msg += "\n\nNella cache dell’app File compaiono \(ghosts.count) copie in conflitto che non sono nella cartella Dropbox: non vengono aperte."
        }
        return msg
    }

    private nonisolated static func fileFingerprint(_ url: URL) -> (size: NSNumber, mtime: Date)? {
        dropResourceValueCache(url)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber,
              let mtime = attrs[.modificationDate] as? Date else { return nil }
        return (size, mtime)
    }

    /// Attende che `(size, mtime)` del file resti invariato per `stableSeconds`.
    /// Torna i secondi di attesa effettivi (0 se non Dropbox o file già stabile).
    @discardableResult
    public nonisolated static func waitForFileStableIfDropbox(
        _ url: URL,
        stableSeconds: TimeInterval = 1.6,
        pollSeconds: TimeInterval = 0.25,
        maxWaitSeconds: TimeInterval = 180
    ) -> TimeInterval {
        guard pathLooksUnderDropbox(url) else { return 0 }
        let t0 = Date().timeIntervalSinceReferenceDate
        let deadline = t0 + maxWaitSeconds

        while Date().timeIntervalSinceReferenceDate < deadline {
            if FileManager.default.fileExists(atPath: url.path) { break }
            Thread.sleep(forTimeInterval: pollSeconds)
        }
        guard var fp0 = fileFingerprint(url) else {
            return Date().timeIntervalSinceReferenceDate - t0
        }
        var stableSince = Date().timeIntervalSinceReferenceDate
        while Date().timeIntervalSinceReferenceDate < deadline {
            Thread.sleep(forTimeInterval: pollSeconds)
            guard let fp1 = fileFingerprint(url) else {
                stableSince = Date().timeIntervalSinceReferenceDate
                continue
            }
            if fp1.size != fp0.size || fp1.mtime != fp0.mtime {
                fp0 = fp1
                stableSince = Date().timeIntervalSinceReferenceDate
                continue
            }
            if Date().timeIntervalSinceReferenceDate - stableSince >= stableSeconds {
                break
            }
        }
        return Date().timeIntervalSinceReferenceDate - t0
    }

    /// Attesa stabilità su più file Dropbox (es. `.key` e `.enc`), con dedup path.
    @discardableResult
    public static func waitForPathsStableIfDropbox(_ urls: [URL]) -> TimeInterval {
        var seen = Set<String>()
        var total: TimeInterval = 0
        for u in urls {
            let key = u.standardizedFileURL.path
            if seen.contains(key) { continue }
            seen.insert(key)
            total += waitForFileStableIfDropbox(u)
        }
        return total
    }

    /// Stesso nome del desktop: se il file esiste ed è fresco, la cartella dati è in uso sul Mac.
    /// Conti Light **non** crea né cancella questo file su Dropbox: create/delete/atomic sul File Provider
    /// generano conflicted copies (anche del segnaposto) e rendono inutilizzabile la cartella.
    private static let dataFolderInUseMarkerFilename = "conti_di_casa_folder_in_use.txt"
    /// Allineato a ``main_app._WORKSPACE_LOCK_STALE_SECONDS``.
    private static let workspaceLockStaleSeconds: TimeInterval = 180
    private static let localInstanceMutex = NSLock()
    /// Vero dopo ``acquireSessionWorkspaceLockForOpen`` in questa sessione (solo RAM; nessun file Dropbox).
    private static var sessionHoldsDataFolderMarkerOnDisk = false
    /// Contatore persist `.enc` in corso (thread-safe). Usato per non chiudere la sessione in background a metà scrittura.
    private static var activePersistCount = 0
    /// Aumenta a ogni copia locale della sessione, così una scrittura Dropbox non cancella una registrazione più nuova.
    private static var pendingLightGeneration = 0

    /// `true` mentre Conti Light sta scrivendo il `*_light.enc` (o altro persist esplicito).
    public static var isPersistInProgress: Bool {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        return activePersistCount > 0
    }

    private static func beginPersistGate() {
        localInstanceMutex.lock()
        activePersistCount += 1
        localInstanceMutex.unlock()
    }

    private static func endPersistGate() {
        localInstanceMutex.lock()
        activePersistCount = max(0, activePersistCount - 1)
        localInstanceMutex.unlock()
    }

    /// Mantiene vivo il processo iOS per il tempo della scrittura Dropbox/File Provider.
    private static func withPersistLifetimeProtection<T>(_ body: () throws -> T) rethrows -> T {
        beginPersistGate()
        defer { endPersistGate() }
        #if canImport(UIKit)
        var bgTaskId = UIBackgroundTaskIdentifier.invalid
        let startBg = {
            MainActor.assumeIsolated {
                bgTaskId = UIApplication.shared.beginBackgroundTask(withName: "ContiLightPersistEnc") {
                    let id = bgTaskId
                    bgTaskId = .invalid
                    if id != .invalid {
                        UIApplication.shared.endBackgroundTask(id)
                    }
                }
            }
        }
        if Thread.isMainThread {
            startBg()
        } else {
            DispatchQueue.main.sync(execute: startBg)
        }
        defer {
            let endBg = {
                MainActor.assumeIsolated {
                    if bgTaskId != .invalid {
                        UIApplication.shared.endBackgroundTask(bgTaskId)
                        bgTaskId = .invalid
                    }
                }
            }
            if Thread.isMainThread {
                endBg()
            } else {
                DispatchQueue.main.sync(execute: endBg)
            }
        }
        #endif
        return try body()
    }

    private static func dataFolderInUseMarkerURL(in folder: URL) -> URL {
        folder.standardizedFileURL.appendingPathComponent(dataFolderInUseMarkerFilename, isDirectory: false)
    }

    /// True solo se il desktop ha un segnaposto **canonico**, materializzato e non stantio.
    /// Ignora le «conflicted copy» / «copia in conflitto» (non sono un lock valido).
    private static func desktopWorkspaceLockIsActive(in folder: URL) -> Bool {
        let markerURL = dataFolderInUseMarkerURL(in: folder)
        let name = markerURL.lastPathComponent.lowercased()
        if name.contains("conflicted copy") || name.contains("copia in conflitto") {
            return false
        }
        guard regularNonEmptyFileExists(at: markerURL) else {
            return false
        }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: markerURL.path),
              let mtime = attrs[.modificationDate] as? Date else {
            return false
        }
        return Date().timeIntervalSince(mtime) <= workspaceLockStaleSeconds
    }

    private static func regularNonEmptyFileExists(at url: URL) -> Bool {
        let path = url.path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        guard let typ = attrs[.type] as? FileAttributeType, typ == .typeRegular else { return false }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return size > 0
    }

    public static func assertNoSessionWorkspaceLockBeforeOpen(in dataFolder: URL) throws {
        if desktopWorkspaceLockIsActive(in: dataFolder.standardizedFileURL) {
            throw ContiLightImmissioneError.message(
                "Avvio bloccato: l’app desktop risulta aperta sulla stessa cartella dati (file segnaposto fresco).\n\n"
                    + "Chiudi Conti di casa sul computer e attendi la sincronizzazione Dropbox, poi riprova."
            )
        }
    }

    /// Nomi delle copie Dropbox in conflitto ancora visibili al File Provider (anche se assenti sul server).
    public nonisolated static func dropboxConflictedEncFilenames(inFolder folder: URL) -> [String] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: folder.standardizedFileURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return urls.filter { u in
            u.pathExtension.lowercased() == "enc" && dropboxConflictedEncNamePatternMatches(u.lastPathComponent)
        }
        .map(\.lastPathComponent)
        .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Giorno `yyyy-MM-dd` di ``light_sidecar_generated_at``, se presente.
    public nonisolated static func lightSidecarGeneratedDay(_ db: [String: Any]) -> String? {
        let raw = (db["light_sidecar_generated_at"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard raw.count >= 10 else { return nil }
        let day = String(raw.prefix(10))
        guard day.allSatisfy({ $0.isNumber || $0 == "-" }) else { return nil }
        return day
    }

    /// Il timestamp del file è di almeno una settimana successivo al giorno scritto nel JSON:
    /// la cache ha consegnato byte vecchi di un file che sul provider risulta più recente.
    public nonisolated static func cloudFileLooksNewerThanSidecarContent(fileURL: URL, db: [String: Any]) -> Bool {
        guard let day = lightSidecarGeneratedDay(db) else { return false }
        let mtime = contentModificationDate(fileURL)
        guard mtime != .distantPast else { return false }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        guard let contentDate = formatter.date(from: day) else { return false }
        return mtime.timeIntervalSince(contentDate) > 7 * 24 * 60 * 60
    }

    /// Nome file stile Dropbox (`… (nome's conflicted copy).enc` o «copia in conflitto»).
    private static func dropboxConflictedEncNamePatternMatches(_ lastPathComponent: String) -> Bool {
        let n = lastPathComponent.lowercased()
        return n.contains("conflicted copy") || n.contains("copia in conflitto")
    }

    /// Dropbox: `stem (account's conflicted copy).enc` → nome del file «ufficiale» atteso accanto.
    private static func canonicalEncFilenameStrippingDropboxConflictSuffix(_ conflictFilename: String) -> String? {
        let l = conflictFilename.lowercased()
        guard l.hasSuffix(".enc") else { return nil }
        guard dropboxConflictedEncNamePatternMatches(conflictFilename) else { return nil }
        guard let open = conflictFilename.range(of: " (") else { return nil }
        let head = String(conflictFilename[..<open.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        if head.isEmpty { return nil }
        return head + ".enc"
    }

    /// Se nella cartella c’è già il `.enc` canonico (senza suffisso di conflitto Dropbox), la voce «… conflicted copy …»
    /// è un duplicato o un residuo del provider in **File**: non deve bloccare il salvataggio (anche se risulta ancora leggibile in cache).
    private static func dropboxConflictedEncIsIgnorableWhenCleanSiblingPresent(
        conflictURL: URL,
        folder: URL
    ) -> Bool {
        guard let cleanName = canonicalEncFilenameStrippingDropboxConflictSuffix(conflictURL.lastPathComponent) else {
            return false
        }
        guard !dropboxConflictedEncNamePatternMatches(cleanName) else { return false }
        let cleanURL = folder.standardizedFileURL.appendingPathComponent(cleanName)
        return FileManager.default.fileExists(atPath: cleanURL.path)
    }

    /// Il provider Dropbox in **File** può restituire ancora in elenco voci già eliminate sul server.
    /// Per non bloccare il salvataggio su «fantasmi», consideriamo il conflitto solo se esiste un file regolare non vuoto e leggibile.
    private static func materializedConflictedEncExists(at url: URL) -> Bool {
        let path = url.path
        guard FileManager.default.fileExists(atPath: path) else { return false }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return false }
        guard let typ = attrs[.type] as? FileAttributeType, typ == .typeRegular else { return false }
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else { return false }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let chunk = try? handle.read(upToCount: 1), !chunk.isEmpty else { return false }
        return true
    }

    private static func assertNoDropboxConflictedEncFiles(in folder: URL) throws {
        let fm = FileManager.default
        let folderURL = folder.standardizedFileURL
        guard let urls = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        let conflicts = urls.filter { u in
            guard u.pathExtension.lowercased() == "enc" else { return false }
            guard dropboxConflictedEncNamePatternMatches(u.lastPathComponent) else { return false }
            if dropboxConflictedEncIsIgnorableWhenCleanSiblingPresent(conflictURL: u, folder: folderURL) {
                return false
            }
            return materializedConflictedEncExists(at: u)
        }.sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
        if conflicts.isEmpty { return }
        let shown = conflicts.prefix(8).map { "- \($0.lastPathComponent)" }.joined(separator: "\n")
        let more = conflicts.count > 8 ? "\n... altri \(conflicts.count - 8) file" : ""
        throw ContiLightImmissioneError.message(
            "Salvataggio bloccato: nella cartella dati sono presenti copie Dropbox in conflitto.\n\n\(shown)\(more)\n\nArchivia prima le conflicted copies e riprova."
        )
    }

    private static func assertSafeToSave(_ encURL: URL) throws {
        let folder = encURL.deletingLastPathComponent().standardizedFileURL
        let name = encURL.lastPathComponent.lowercased()
        guard name.hasSuffix("_light.enc"),
              !dropboxConflictedEncNamePatternMatches(encURL.lastPathComponent) else {
            throw ContiLightImmissioneError.message(
                "Salvataggio bloccato: si aggiorna solo il file *_light.enc della cartella dati, non un altro .enc."
            )
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            throw ContiLightImmissioneError.message(
                "Salvataggio bloccato: la cartella del file light non esiste. Riseleziona Dropbox → ContiCursor."
            )
        }
        guard folderLooksLikeDesktopDataFolder(folder) else {
            throw ContiLightImmissioneError.message(
                "Salvataggio bloccato: questo file non è nella cartella dati (servono conti_di_casa.key e il database completo nella stessa cartella). Tocca «Cambia cartella…» e apri Dropbox → ContiCursor. Non viene creato un .enc in un’altra cartella."
            )
        }
        try assertNoSessionWorkspaceLockBeforeOpen(in: folder)
        try assertNoDropboxConflictedEncFiles(in: folder)
    }

    /// Dopo apertura riuscita del DB: stato sessione solo in RAM.
    /// Non scrive ``conti_di_casa_folder_in_use.txt`` su Dropbox (create/delete lì → conflicted copies).
    public static func acquireSessionWorkspaceLockForOpen(in dataFolder: URL, appKind: String = "") throws {
        _ = appKind
        let folder = dataFolder.standardizedFileURL
        try assertNoSessionWorkspaceLockBeforeOpen(in: folder)
        localInstanceMutex.lock()
        sessionHoldsDataFolderMarkerOnDisk = true
        localInstanceMutex.unlock()
    }

    /// Solo stato in RAM, senza toccare il segnaposto su disco.
    public static func clearLocalInstanceSessionState() {
        localInstanceMutex.lock()
        sessionHoldsDataFolderMarkerOnDisk = false
        localInstanceMutex.unlock()
    }

    /// Chiusura sessione light: azzera lo stato in RAM (nessun file Dropbox da rimuovere).
    public static func releaseSessionWorkspaceLockOnClose(in dataFolder: URL) {
        _ = dataFolder
        clearLocalInstanceSessionState()
    }

    /// Copia nel sandbox dell’app: `Data(contentsOf:)` sul URL File Provider può mmap la cache locale stantia.
    private static func copyProviderFileToTemporary(_ readURL: URL) throws -> URL {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory.appendingPathComponent(
            "conti-light-read-\(UUID().uuidString).enc",
            isDirectory: false
        )
        if fm.fileExists(atPath: tmp.path) {
            try fm.removeItem(at: tmp)
        }
        var lastError: Error = ContiDBError.cannotReadEnc
        for i in 0..<8 {
            do {
                if fm.fileExists(atPath: tmp.path) {
                    try fm.removeItem(at: tmp)
                }
                try fm.copyItem(at: readURL, to: tmp)
                let size = (try fm.attributesOfItem(atPath: tmp.path)[.size] as? NSNumber)?.int64Value ?? 0
                if size > 0 {
                    return tmp
                }
                lastError = ContiDBError.cannotReadEnc
            } catch {
                lastError = error
            }
            Thread.sleep(forTimeInterval: 0.35 + Double(i) * 0.25)
        }
        throw lastError
    }

    /// Lettura contenuto file dentro `coordinate`. Copia in temp + seconda passata: il File Provider Dropbox
    /// su iOS può consegnare a `Data(contentsOf:)` la stessa copia materializzata all’ultimo accesso.
    private static func coordinatedReadUncachedPreferringHydrated(dropboxEncURL readURL: URL) throws -> Data {
        precondition(pathLooksUnderDropbox(readURL))
        dropResourceValueCache(readURL)
        let tmp1 = try copyProviderFileToTemporary(readURL)
        defer { try? FileManager.default.removeItem(at: tmp1) }
        var data = try Data(contentsOf: tmp1, options: [.uncached])
        Thread.sleep(forTimeInterval: 0.7)
        let tmp2 = try copyProviderFileToTemporary(readURL)
        defer { try? FileManager.default.removeItem(at: tmp2) }
        let again = try Data(contentsOf: tmp2, options: [.uncached])
        if again != data {
            data = again
        }
        return data
    }

    public static func coordinatedDataContents(of url: URL) throws -> Data {
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
            result = Result {
                if pathLooksUnderDropbox(readURL) {
                    let p = readURL.path.lowercased()
                    if p.hasSuffix(".enc") {
                        return try coordinatedReadUncachedPreferringHydrated(dropboxEncURL: readURL)
                    }
                    var data = try Data(contentsOf: readURL, options: [.uncached])
                    Thread.sleep(forTimeInterval: 0.22)
                    let again = try Data(contentsOf: readURL, options: [.uncached])
                    if again != data {
                        data = again
                    }
                    return data
                }
                return try Data(contentsOf: readURL)
            }
        }
        if let coordinatorError { throw coordinatorError }
        guard let result else {
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadUnknown.rawValue)
        }
        return try result.get()
    }

    public static func coordinatedStringContents(of url: URL, encoding: String.Encoding = .utf8) throws -> String {
        let data = try coordinatedDataContents(of: url)
        guard let string = String(data: data, encoding: encoding) else {
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.fileReadCorruptFile.rawValue)
        }
        return string
    }

    /// Legge `.key` come UTF-8 (stringa Base64), `.enc` come dati del token Fernet.
    public static func loadEncryptedDB(encURL: URL, keyURL: URL) throws -> [String: Any] {
        let keyString: String
        do {
            keyString = try coordinatedStringContents(of: keyURL, encoding: .utf8)
        } catch {
            throw ContiDBError.cannotReadKey
        }
        let encData: Data
        do {
            encData = try coordinatedDataContents(of: encURL)
        } catch {
            throw ContiDBError.cannotReadEnc
        }
        return try decryptPayload(encData: encData, keyString: keyString, loginOnly: true)
    }

    /// Come `loadEncryptedDB`, ma forzando parse completo.
    public static func loadEncryptedDBFull(encURL: URL, keyURL: URL) throws -> [String: Any] {
        let keyString: String
        do {
            keyString = try coordinatedStringContents(of: keyURL, encoding: .utf8)
        } catch {
            throw ContiDBError.cannotReadKey
        }
        let encData: Data
        do {
            encData = try coordinatedDataContents(of: encURL)
        } catch {
            throw ContiDBError.cannotReadEnc
        }
        return try decryptPayload(encData: encData, keyString: keyString, loginOnly: false)
    }

    /// Decrittazione del solo file già scelto (sidecar light). Non carica mai il `.enc` pieno per-utente.
    public static func loadDBForEmail(
        primaryEncData: Data,
        keyString: String,
        primaryEncURL: URL
    ) throws -> ([String: Any], URL) {
        let db = try decryptPayload(encData: primaryEncData, keyString: keyString, loginOnly: true)
        return (db, primaryEncURL)
    }

    /// Come sopra, partendo da percorsi su disco.
    public static func loadDBForEmail(primaryEncURL: URL, keyURL: URL) throws -> ([String: Any], URL) {
        let db = try loadEncryptedDB(encURL: primaryEncURL, keyURL: keyURL)
        return (db, primaryEncURL)
    }

    /// Come `try_login` in `light_auth.py`.
    public static func tryLogin(db: [String: Any], email: String, password: String) -> ContiSession? {
        var work = db
        ensureSecurity(&work)
        guard let up = work["user_profile"] as? [String: Any] else { return nil }
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !em.isEmpty else { return nil }
        let hash = (up["password_hash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !hash.isEmpty else { return nil }
        let profileEmail = ((up["email"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard em == profileEmail else { return nil }
        let pwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard verifyPassword(userProfile: up, plain: pwd) else { return nil }
        let verified = jsonBool(up["registration_verified"])
        return ContiSession(isRegistered: verified, userEmail: em)
    }

    /// Dopo `JSONSerialization` i booleani possono arrivare come `NSNumber`.
    private static func jsonBool(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return false
    }

    private static func verifyPassword(userProfile: [String: Any], plain: String) -> Bool {
        let h = (userProfile["password_hash"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let s = (userProfile["salt"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !h.isEmpty, !s.isEmpty else { return false }
        guard let computed = PBKDF2.hashPasswordSHA256(password: plain, saltHex: s) else { return false }
        return computed.constantTimeEqualsString(h.lowercased())
    }

    /// Copia minima di `ensure_security` (solo merge chiavi mancanti su una copia mutabile).
    private static func ensureSecurity(_ db: inout [String: Any]) {
        var up = (db["user_profile"] as? [String: Any]) ?? [:]
        for (k, v) in defaultUserProfileDefaults() where up[k] == nil {
            up[k] = v
        }
        db["user_profile"] = up
        var sc = (db["security_config"] as? [String: Any]) ?? [:]
        for (k, v) in defaultSecurityConfigDefaults() where sc[k] == nil {
            sc[k] = v
        }
        db["security_config"] = sc
    }

    private static func defaultUserProfileDefaults() -> [String: Any] {
        [
            "display_name_suffix": "",
            "email": "",
            "password_hash": "",
            "salt": "",
            "registration_verified": false,
            "registration_poll_not_before_iso": "",
        ]
    }

    private static func defaultSecurityConfigDefaults() -> [String: Any] {
        ["admin_notify_email": "", "email_verified_ok": false]
    }

    public static func countRecords(in db: [String: Any]) -> Int {
        guard let years = db["years"] as? [[String: Any]] else { return 0 }
        return years.reduce(0) { acc, y in
            acc + ((y["records"] as? [Any])?.count ?? 0)
        }
    }

    private static func contiRecordRowFromMovementDict(
        _ r: [String: Any],
        year: Int
    ) -> ContiRecordRow? {
        if isDotazioneRecord(r) { return nil }
        if boolFromJSON(r["is_cancelled"]) { return nil }
        let si = intFromJSON(r["source_index"])
        let listKey = movimentiListKeyForSessionRecord(r, year: year)
        let clid = stringFromJSON(r[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
        let regNum = intFromJSON(r["registration_number"])
        let id = "\(year)-\(listKey)"
        let dateIso = String(stringFromJSON(r["date_iso"]).prefix(10))
        let amountEur = stringFromJSON(r["amount_eur"])
        let rawAmount = amountEur.isEmpty ? stringFromJSON(r["display_amount"]) : amountEur
        let catRaw = stripLeadingSignAndSpace(stringFromJSON(r["category_name"]))
        let catShow = Self.isHiddenDotazioneCategoryName(catRaw) ? "" : catRaw
        return ContiRecordRow(
            id: id,
            year: year,
            dateIso: dateIso,
            dateDisplay: italianDateDisplay(fromIsoDate: dateIso),
            categoryDisplay: catShow,
            accountPrimary: stringFromJSON(r["account_primary_name"]),
            accountSecondary: stringFromJSON(r["account_secondary_name"]),
            amountValue: parseLooseDecimal(rawAmount),
            amountRawFallback: rawAmount,
            note: stringFromJSON(r["note"]),
            isCancelled: boolFromJSON(r["is_cancelled"]),
            sourceIndex: si,
            registrationNumber: regNum,
            legacyRegistrationKey: listKey,
            contiLightRecordId: clid,
            canEditOnLight: true
        )
    }

    /// Appiattisce `years` → righe visibili; ordinamento: **numero di registrazione** (default) o **data**.
    public static func displayRecords(
        from db: [String: Any],
        sort: ContiMovimentiListSort = .registrationNewestFirst
    ) -> [ContiRecordRow] {
        guard let years = db["years"] as? [[String: Any]] else { return [] }
        var rows: [ContiRecordRow] = []
        for yd in years {
            let year = intFromJSON(yd["year"])
            for r in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if let row = contiRecordRowFromMovementDict(r, year: year) {
                    rows.append(row)
                }
            }
        }
        switch sort {
        case .dateNewestFirst:
            rows.sort {
                if $0.dateIso != $1.dateIso { return $0.dateIso > $1.dateIso }
                if $0.sourceIndex != $1.sourceIndex { return $0.sourceIndex > $1.sourceIndex }
                return $0.id > $1.id
            }
        case .registrationNewestFirst:
            rows.sort {
                if $0.registrationNumber != $1.registrationNumber { return $0.registrationNumber > $1.registrationNumber }
                if $0.dateIso != $1.dateIso { return $0.dateIso > $1.dateIso }
                if $0.sourceIndex != $1.sourceIndex { return $0.sourceIndex > $1.sourceIndex }
                return $0.id > $1.id
            }
        }
        return rows
    }

    /// Dizionario `years[].records[]` individuato da `legacyKey` (stesso testo di ``ContiRecordRow.legacyRegistrationKey``): chiave reale o `__row__:<anno>:<source_index>`.
    public static func recordDictionaryForLegacyKey(_ db: [String: Any], legacyKey: String) -> [String: Any]? {
        let k0 = legacyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k0.isEmpty else { return nil }
        guard let years = db["years"] as? [[String: Any]] else { return nil }
        if k0.hasPrefix(movimentiListSyntheticRowKeyPrefix) {
            let rest = String(k0.dropFirst(movimentiListSyntheticRowKeyPrefix.count))
            let parts = rest.split(separator: ":")
            guard parts.count == 2, let y = Int(parts[0]), let si = Int(parts[1]) else { return nil }
            guard let yd = years.first(where: { intFromJSON($0["year"]) == y }) else { return nil }
            for r in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if intFromJSON(r["source_index"]) == si { return r }
            }
            return nil
        }
        for yd in years {
            for r in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if stringFromJSON(r["legacy_registration_key"]) == k0 { return r }
            }
        }
        return nil
    }

    /// Valori iniziali per la scheda immissione in modalità modifica (stessa logica importo della nuova registrazione).
    public static func immissioneEditPrefill(
        db: [String: Any],
        legacyKey: String
    ) throws -> (
        date: Date,
        catCode: String,
        acc1: String,
        acc2: String,
        amountText: String,
        cheque: String,
        note: String,
        contiLightId: String
    ) {
        guard let rec = recordDictionaryForLegacyKey(db, legacyKey: legacyKey) else {
            throw ContiLightImmissioneError.message("Registrazione non trovata.")
        }
        let clid = stringFromJSON(rec[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
        if boolFromJSON(rec["is_cancelled"]) {
            throw ContiLightImmissioneError.message("Questa registrazione risulta già annullata.")
        }
        let giro = isGirocontoRecord(rec)
        let iso = String(stringFromJSON(rec["date_iso"]).prefix(10))
        let dateD: Date
        if let d = dateFromIsoCalendarLocal(iso) {
            let b = immissioneDateBoundsIso()
            let s = min(max(d, dateFromIsoCalendarLocal(b.minIso) ?? d), dateFromIsoCalendarLocal(b.maxIso) ?? d)
            dateD = s
        } else {
            dateD = Date()
        }
        let catCode = stringFromJSON(rec["category_code"])
        let a1 = stringFromJSON(rec["account_primary_code"])
        let a2 = stringFromJSON(rec["account_secondary_code"])
        let amtE = stringFromJSON(rec["amount_eur"])
        let dAmt = parseLooseDecimal(amtE) ?? .zero
        // Stesso formato che avrebbe il campo dopo l’editing (segno ASCII, virgola decimale, 2 cifre) come in nuova immissione.
        let rawDisplay = giro ? formatEuroTwoDecimals(abs(dAmt)) : formatEuroTwoDecimals(dAmt)
        let amountText = formatEuroImmissioneOnExit(amountText: rawDisplay, girataSelected: giro)
        var chq = stringFromJSON(rec["cheque"])
        if chq == "-" { chq = "" }
        var noteR = stringFromJSON(rec["note"])
        if noteR == "-" { noteR = "" }
        return (dateD, catCode, a1, a2, amountText, chq, noteR, clid)
    }

    /// Imposta ``is_cancelled`` (stesso significato dell’«annulla registrazione» sul desktop). Dopo ``persistSessionDbToEncryptedFiles``,
    /// ``upsertLightSessionRecordsInMain`` copia il record aggiornato nel ``.enc`` completo, quindi il programma per PC vede l’annullamento.
    public static func setSessionRecordCancelled(
        db: inout [String: Any],
        legacyKey: String,
        isCancelled: Bool
    ) throws {
        let k0 = legacyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k0.isEmpty else { throw ContiLightImmissioneError.message("Chiave mancante.") }
        guard let (yi0, ri0) = findSessionRecordIndicesByListKey(db, listKey: k0) else {
            throw ContiLightImmissioneError.message("Registrazione non trovata.")
        }
        guard var allYears = db["years"] as? [[String: Any]] else { throw ContiDBError.invalidJSON }
        var recs0 = coerceToArrayOfStringKeyedDicts(allYears[yi0]["records"])
        var r = recs0[ri0]
        r["is_cancelled"] = isCancelled
        recs0[ri0] = r
        allYears[yi0]["records"] = recs0
        db["years"] = allYears
    }

    /// Sostituisce o sposta in un altro anno la registrazione; `recordFromTemplate` = output di ``buildNewLightRecordTemplate`` (stesso ``conti_light_record_id`` se già assegnato, altrimenti nuovo UUID per la prima modifica da iOS su record desktop).
    public static func applyLightImmissioneUpdateInSession(
        db: inout [String: Any],
        legacyKey: String,
        recordFromTemplate: [String: Any]
    ) throws {
        let k0 = legacyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k0.isEmpty else { throw ContiLightImmissioneError.message("Chiave mancante.") }
        guard let (yi0, ri0) = findSessionRecordIndicesByListKey(db, listKey: k0) else {
            throw ContiLightImmissioneError.message("Registrazione non trovata.")
        }
        guard var allYears = db["years"] as? [[String: Any]] else { throw ContiDBError.invalidJSON }
        var recs0 = coerceToArrayOfStringKeyedDicts(allYears[yi0]["records"])
        let old = recs0[ri0]
        let oldClid = stringFromJSON(old[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
        let idNew = stringFromJSON(recordFromTemplate[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !idNew.isEmpty else {
            throw ContiLightImmissioneError.message("Identificativo interno mancante nel modello di salvataggio.")
        }
        if !oldClid.isEmpty, oldClid != idNew { throw ContiDBError.invalidJSON }
        if boolFromJSON(old["is_cancelled"]) {
            throw ContiLightImmissioneError.message("Non è possibile modificare una registrazione annullata.")
        }
        let oldY = intFromJSON(old["year"])
        let newY = intFromJSON(recordFromTemplate["year"])
        let preservedReg = intFromJSON(old["registration_number"])
        if oldY == newY {
            var m = recordFromTemplate
            m["source_index"] = old["source_index"]
            m["legacy_registration_number"] = old["legacy_registration_number"]
            m["legacy_registration_key"] = old["legacy_registration_key"]
            m["source_folder"] = stringFromJSON(old["source_folder"])
            m["source_file"] = stringFromJSON(old["source_file"])
            m[contiLightRecordIdKey] = idNew
            if preservedReg > 0 {
                m["registration_number"] = preservedReg
            }
            m.removeValue(forKey: contiLightEditSupersedesYearKey)
            m.removeValue(forKey: contiLightEditSupersedesLegacyKeyKey)
            m.removeValue(forKey: contiLightEditSupersedesSourceIndexKey)
            copyAccountVerificationFields(from: old, into: &m)
            recs0[ri0] = m
            allYears[yi0]["records"] = recs0
            db["years"] = allYears
        } else {
            recs0.remove(at: ri0)
            allYears[yi0]["records"] = recs0
            db["years"] = allYears
            _ = try ensureYearBucketForMerge(db: &db, targetYear: newY)
            guard var allY2 = db["years"] as? [[String: Any]],
                  let yi1 = allY2.firstIndex(where: { intFromJSON($0["year"]) == newY })
            else { throw ContiDBError.invalidJSON }
            var yb1 = allY2[yi1]
            var recs1 = coerceToArrayOfStringKeyedDicts(yb1["records"])
            let nextSi = (recs1.map { intFromJSON($0["source_index"]) }.max() ?? 0) + 1
            var m = recordFromTemplate
            m["source_index"] = nextSi
            m["legacy_registration_number"] = nextSi
            m[contiLightRecordIdKey] = idNew
            m["legacy_registration_key"] = "APP:conti_light:\(newY):\(idNew)"
            m["registration_number"] = preservedReg > 0 ? preservedReg : maxRegistrationNumber(db) + 1
            m["source_folder"] = stringFromJSON(old["source_folder"])
            m["source_file"] = stringFromJSON(old["source_file"])
            if oldClid.isEmpty {
                m[contiLightEditSupersedesYearKey] = oldY
                m[contiLightEditSupersedesLegacyKeyKey] = stringFromJSON(old["legacy_registration_key"])
                m[contiLightEditSupersedesSourceIndexKey] = intFromJSON(old["source_index"])
            } else {
                m.removeValue(forKey: contiLightEditSupersedesYearKey)
                m.removeValue(forKey: contiLightEditSupersedesLegacyKeyKey)
                m.removeValue(forKey: contiLightEditSupersedesSourceIndexKey)
            }
            copyAccountVerificationFields(from: old, into: &m)
            recs1.append(m)
            yb1["records"] = recs1
            allY2[yi1] = yb1
            db["years"] = allY2
        }
    }

    /// Data locale `yyyy-MM-dd` (stessa logica del cutoff «saldi oggi» sul desktop).
    public static func todayIsoLocal() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day], from: Date())
        guard let y = c.year, let m = c.month, let d = c.day else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Testo intestazione: suffisso nome utente se presente, altrimenti email.
    public static func displayNameForHeader(db: [String: Any], email: String) -> String {
        let up = db["user_profile"] as? [String: Any]
        let suffix = (up?["display_name_suffix"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !suffix.isEmpty { return suffix }
        return email.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func dictionaryFromAnyRoot(_ root: Any?) -> [String: Any]? {
        guard let root else { return nil }
        if let d = root as? [String: Any] { return d }
        guard let ns = root as? NSDictionary else { return nil }
        if let swift = ns as? [String: Any] { return swift }
        var out: [String: Any] = [:]
        for key in ns.allKeys {
            guard let ks = key as? String else { continue }
            if let v = ns.object(forKey: key) {
                out[ks] = v
            }
        }
        return out
    }

    /// Dopo `JSONSerialization` o `NSDictionary` annidati, `as? [[String:Any]]` può fallire: normalizza qui.
    private static func coerceToArrayOfStringKeyedDicts(_ value: Any?) -> [[String: Any]] {
        guard let value, !(value is NSNull) else { return [] }
        if let arr = value as? [[String: Any]] { return arr }
        if let arr = value as? [Any] {
            return arr.compactMap { el -> [String: Any]? in
                if let d = el as? [String: Any] { return d }
                if let d = el as? NSDictionary { return d as? [String: Any] }
                return nil
            }
        }
        if let ns = value as? NSArray {
            return (0 ..< ns.count).compactMap { i -> [String: Any]? in
                let el = ns[i]
                if let d = el as? [String: Any] { return d }
                if let d = el as? NSDictionary { return d as? [String: Any] }
                return nil
            }
        }
        return []
    }

    /// Saldi da qualsiasi radice JSON (`[String:Any]`, `NSDictionary` dopo login).
    public static func saldiDueForme(sessionDb: Any?, todayIso: String) -> [ContiSaldRiga] {
        guard let db = dictionaryFromAnyRoot(sessionDb) else { return [] }
        return saldiDueForme(db: db, todayIso: todayIso)
    }

    /// Metadati del blocco ``light_saldi`` (se presente), scritto dal desktop sul DB completo.
    public static func lightSaldiSnapshotMeta(sessionDb: Any?) -> (dateIso: String, yearBasis: Int)? {
        guard let db = dictionaryFromAnyRoot(sessionDb) else { return nil }
        guard let block = dictionaryFromAnyRoot(db["light_saldi"]) else { return nil }
        let rows = coerceToArrayOfStringKeyedDicts(block["rows"])
        guard !rows.isEmpty else { return nil }
        let d = stringFromJSON(block["snapshot_date_iso"])
        if d.isEmpty { return nil }
        return (d, intFromJSON(block["year_basis"]))
    }

    /// Totali riga «non carta» dal blocco ``light_saldi`` (opzionale, file generato da desktop/iOS recente).
    public static func lightSaldiTotalsNonCc(sessionDb: Any?) -> LightSaldiTotalsNonCc? {
        guard let db = dictionaryFromAnyRoot(sessionDb) else { return nil }
        guard let block = dictionaryFromAnyRoot(db["light_saldi"]),
              let t = dictionaryFromAnyRoot(block["totals"])
        else { return nil }
        guard let abs = parseLooseDecimal(stringFromJSON(t["saldo_assoluti_non_cc"])),
              let sf = parseLooseDecimal(stringFromJSON(t["spese_future_non_cc"]))
        else { return nil }
        let scc = parseLooseDecimal(stringFromJSON(t["impegni_carte_non_cc"]))
            ?? parseLooseDecimal(stringFromJSON(t["spese_cc_non_cc"]))
            ?? .zero
        let disp = parseLooseDecimal(stringFromJSON(t["disponibilita_assoluta_non_cc"]))
            ?? parseLooseDecimal(stringFromJSON(t["disponibilita_non_cc"]))
            ?? (abs + scc)
        let dispOggi = parseLooseDecimal(stringFromJSON(t["disponibilita_oggi_non_cc"])) ?? (abs - sf)
        return (abs, sf, dispOggi, scc, disp)
    }

    /// Aggiorna ``light_saldi`` in memoria dopo una nuova registrazione (stesse regole del desktop). Da chiamare al salvataggio iOS prima di ricifrare.
    public static func applyNewRecordToLightSaldi(db: inout [String: Any], record: [String: Any], cutoffDateIso: String) {
        guard var block = dictionaryFromAnyRoot(db["light_saldi"]) else { return }
        let rowDicts = coerceToArrayOfStringKeyedDicts(block["rows"])
        let n = rowDicts.count
        guard n > 0 else { return }

        func rowIndexMatchingAccountCode(_ code: String) -> Int? {
            let t = code.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty else { return nil }
            for i in 0 ..< n {
                let rc = stringFromJSON(rowDicts[i]["account_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if rc == t { return i }
                if let a = Int(rc), let b = Int(t), a == b { return i }
            }
            return nil
        }

        var absB = (0 ..< n).map { parseLooseDecimal(stringFromJSON(rowDicts[$0]["saldo_assoluto"])) ?? .zero }
        var dayB = (0 ..< n).map { parseLooseDecimal(stringFromJSON(rowDicts[$0]["saldo_alla_data"])) ?? .zero }

        if boolFromJSON(record["is_cancelled"]) || boolFromJSON(record["is_virtuale_discharge"]) { return }
        let y = intFromJSON(record["year"])
        if isDotazioneRecord(record), y != legacyDotazioneYear { return }

        let amount = parseLooseDecimal(stringFromJSON(record["amount_eur"])) ?? .zero
        let c1 = stringFromJSON(record["account_primary_code"])
        let c2 = stringFromJSON(record["account_secondary_code"])
        let i1 = rowIndexMatchingAccountCode(c1)
        let i2 = rowIndexMatchingAccountCode(c2)

        func applyAmount(_ arr: inout [Decimal]) {
            if let ix = i1, ix >= 0, ix < n { arr[ix] += amount }
            if isGirocontoRecord(record), let ix = i2, ix >= 0, ix < n { arr[ix] -= amount }
        }

        applyAmount(&absB)
        let rDate = stringFromJSON(record["date_iso"])
        if rDate.isEmpty || rDate <= cutoffDateIso {
            applyAmount(&dayB)
        }

        var newRows: [[String: Any]] = []
        for i in 0 ..< n {
            let code = stringFromJSON(rowDicts[i]["account_code"])
            let nm = stringFromJSON(rowDicts[i]["account_name"])
            var row: [String: Any] = [
                "account_code": code.isEmpty ? String(i + 1) : code,
                "account_name": nm,
                "saldo_assoluto": decimalStringForLightJson(absB[i]),
                "saldo_alla_data": decimalStringForLightJson(dayB[i]),
            ]
            if rowDicts[i]["credit_card"] != nil { row["credit_card"] = boolFromJSON(rowDicts[i]["credit_card"]) }
            if rowDicts[i]["spese_cc"] != nil { row["spese_cc"] = stringFromJSON(rowDicts[i]["spese_cc"]) }
            if rowDicts[i]["spese_future"] != nil { row["spese_future"] = stringFromJSON(rowDicts[i]["spese_future"]) }
            if rowDicts[i]["disponibilita"] != nil { row["disponibilita"] = stringFromJSON(rowDicts[i]["disponibilita"]) }
            newRows.append(row)
        }
        block["rows"] = newRows
        refreshLightSaldiRowDerivedFromAbsDay(&block)
        db["light_saldi"] = block
    }

    // MARK: - Sync dual .enc + saldi (allineato a light_enc_sidecar.py / main_app)

    /// Finestra mobile: oggi − 365 giorni (come `light_window_start_iso`).
    public static func lightWindowStartIsoForExport() -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        guard let d = cal.date(byAdding: .day, value: -365, to: Date()) else { return "" }
        let c = cal.dateComponents([.year, .month, .day], from: d)
        guard let y = c.year, let m = c.month, let da = c.day else { return "" }
        return String(format: "%04d-%02d-%02d", y, m, da)
    }

    private static func recordInLightWindowExport(_ rec: [String: Any], windowStart: String) -> Bool {
        let d = String(stringFromJSON(rec["date_iso"]).prefix(10))
        guard d.count == 10 else { return false }
        return d >= String(windowStart.prefix(10))
    }

    private static func recordSortKeyNewestFirst(_ rec: [String: Any]) -> (String, Int) {
        let d = String(stringFromJSON(rec["date_iso"]).prefix(10))
        let si = intFromJSON(rec["source_index"])
        return (d, si)
    }

    private static func recordMergeSortKey(_ r: [String: Any]) -> (Int, Int, String, String, Int) {
        let y = intFromJSON(r["year"])
        let folder = stringFromJSON(r["source_folder"])
        let rank = folder == "APP" ? 1 : 0
        let file = stringFromJSON(r["source_file"])
        let idx = intFromJSON(r["source_index"])
        return (y, rank, folder, file, idx)
    }

    private static let legacyDotazioneYear = 1990
    private static let planReferenceYear = 2026

    /// Ricalcola ``light_saldi`` dal DB **completo** (stesso modello di ``saldi_footer_amount_vectors`` / ``compute_light_saldi_snapshot`` in ``main_app.py``).
    public static func recomputeLightSaldiFromFullDb(_ db: inout [String: Any]) {
        guard let snap = buildLightSaldiSnapshotDict(from: db) else { return }
        db["light_saldi"] = snap
    }

    private static func yearBucketForCalendar(db: [String: Any], year: Int) -> [String: Any]? {
        guard let years = db["years"] as? [[String: Any]] else { return nil }
        return years.first { intFromJSON($0["year"]) == year }
    }

    private static func mergedPlanAccounts(db: [String: Any]) -> [[String: Any]] {
        if let yb = yearBucketForCalendar(db: db, year: planReferenceYear) {
            return coerceToArrayOfStringKeyedDicts(yb["accounts"])
        }
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return [] }
        let latest = years.max { intFromJSON($0["year"]) < intFromJSON($1["year"]) }!
        return coerceToArrayOfStringKeyedDicts(latest["accounts"])
    }

    private static func saldiVisibleIndices(
        db: [String: Any],
        latestAccounts: [[String: Any]],
        namesFull: [String]
    ) -> [Int] {
        let frozenCodes = Set(
            mergedPlanAccounts(db: db).compactMap { a -> String? in
                guard boolFromJSON(a["frozen"]) else { return nil }
                let c = stringFromJSON(a["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
                return c.isEmpty ? nil : c
            }
        )
        var out: [Int] = []
        for i in 0 ..< min(namesFull.count, latestAccounts.count) {
            let code = stringFromJSON(latestAccounts[i]["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if frozenCodes.contains(code) { continue }
            out.append(i)
        }
        return out
    }

    private static func importedRecordBalanceTwinKey(_ rec: [String: Any]) -> (String, String, String, String) {
        let d = String(stringFromJSON(rec["date_iso"]).prefix(10))
        let c1 = stringFromJSON(rec["account_primary_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let c2 = stringFromJSON(rec["account_secondary_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
        var amtS = stringFromJSON(rec["amount_eur"]).trimmingCharacters(in: .whitespacesAndNewlines)
        if amtS.isEmpty, let v = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) {
            amtS = NSDecimalNumber(decimal: v).stringValue
        }
        return (d, c1, c2, amtS)
    }

    private static func importCancelTwinBalanceKeys(db: [String: Any]) -> Set<String> {
        var imp: [[String: Any]] = []
        guard let years = db["years"] as? [[String: Any]] else { return [] }
        for yd in years {
            for rec in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if !stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    imp.append(rec)
                }
            }
        }
        var cKeys = Set<String>()
        var aKeys = Set<String>()
        for r in imp {
            let k = importedRecordBalanceTwinKey(r)
            let tag = "\(k.0)|\(k.1)|\(k.2)|\(k.3)"
            if boolFromJSON(r["is_cancelled"]) {
                cKeys.insert(tag)
            } else {
                aKeys.insert(tag)
            }
        }
        return cKeys.intersection(aKeys)
    }

    private static func twinKeyTag(_ k: (String, String, String, String)) -> String {
        "\(k.0)|\(k.1)|\(k.2)|\(k.3)"
    }

    /// Allineato a ``account_column_index_in_latest_chart`` in ``main_app.py``: colonna = codice nel piano, non posizione ``codice-1``.
    private static func accountColumnIndexInLatestChart(_ chartAccounts: [[String: Any]], _ codeRaw: String) -> Int {
        let r = codeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return -1 }
        return accountChartIndexForReferenceCode(accs: chartAccounts, refCode: r) ?? -1
    }

    private static func indicesTouchedByImportTwinActives(
        db: [String: Any],
        twinTags: Set<String>,
        nAccounts: Int,
        chartAccounts: [[String: Any]]
    ) -> Set<Int> {
        guard !twinTags.isEmpty else { return Set() }
        var out = Set<Int>()
        guard let years = db["years"] as? [[String: Any]] else { return out }
        for yd in years {
            for rec in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if boolFromJSON(rec["is_cancelled"]) { continue }
                if stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                let tag = twinKeyTag(importedRecordBalanceTwinKey(rec))
                if !twinTags.contains(tag) { continue }
                let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
                let c1 = stringFromJSON(rec["account_primary_code"])
                let c2 = stringFromJSON(rec["account_secondary_code"])
                let i1 = accountColumnIndexInLatestChart(chartAccounts, c1)
                let i2 = accountColumnIndexInLatestChart(chartAccounts, c2)
                if i1 >= 0, i1 < nAccounts, amount != .zero { out.insert(i1) }
                if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts, amount != .zero { out.insert(i2) }
            }
        }
        return out
    }

    private static func accountCodesEqualForRecords(_ a: String, _ b: String) -> Bool {
        let x = a.trimmingCharacters(in: .whitespacesAndNewlines)
        let y = b.trimmingCharacters(in: .whitespacesAndNewlines)
        if x.isEmpty || y.isEmpty { return false }
        if x == y { return true }
        if x.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
           y.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
           let ix = Int(x), let iy = Int(y), ix == iy {
            return true
        }
        return false
    }

    private static func accountHasNonCancelledMovementTouchingCode(db: [String: Any], accountCode: String) -> Bool {
        let code = accountCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if code.isEmpty { return false }
        guard let years = db["years"] as? [[String: Any]] else { return false }
        for yd in years {
            for rec in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if boolFromJSON(rec["is_cancelled"]) { continue }
                if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
                let c1 = stringFromJSON(rec["account_primary_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if accountCodesEqualForRecords(c1, code) { return true }
                if isGirocontoRecord(rec) {
                    let c2 = stringFromJSON(rec["account_secondary_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if accountCodesEqualForRecords(c2, code) { return true }
                }
            }
        }
        return false
    }

    private static let legacyDatRecordLen = 121

    private static func canonicalLegacySaldoCodeKey(_ ck: String) -> String {
        let s = ck.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { return "" }
        if s.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }), let n = Int(s) {
            return String(n)
        }
        return s
    }

    /// Saldi *sld.aco* (snapshot all’import) rimappati per **codice conto** all’ultimo anno.
    private static func legacyAbsoluteAmounts(db: [String: Any], nAccounts: Int) -> [Decimal]? {
        guard let yb = yearBucketForCalendar(db: db, year: planReferenceYear) else { return nil }
        guard let ls = dictionaryFromAnyRoot(yb["legacy_saldi"]),
              let raw = ls["amounts"] as? [Any],
              !raw.isEmpty
        else { return nil }
        let accsRef = coerceToArrayOfStringKeyedDicts(yb["accounts"])
        var legacyByCode: [String: Decimal] = [:]
        for j in 0 ..< min(accsRef.count, raw.count) {
            let ck = stringFromJSON(accsRef[j]["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ck.isEmpty else { continue }
            let key = canonicalLegacySaldoCodeKey(ck)
            guard !key.isEmpty else { continue }
            legacyByCode[key] = parseLooseDecimal(stringFromJSON(raw[j])) ?? .zero
        }
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return nil }
        let latestYear = years.map { intFromJSON($0["year"]) }.max() ?? 0
        guard let yearData = years.first(where: { intFromJSON($0["year"]) == latestYear }) else { return nil }
        let accountsLatest = coerceToArrayOfStringKeyedDicts(yearData["accounts"])
        var out: [Decimal] = []
        for i in 0 ..< nAccounts {
            if i >= accountsLatest.count {
                out.append(.zero)
                continue
            }
            var ck = stringFromJSON(accountsLatest[i]["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if ck.isEmpty { ck = String(i + 1) }
            out.append(legacyByCode[canonicalLegacySaldoCodeKey(ck)] ?? .zero)
        }
        return out
    }

    /// Effetto delle sole righe **create in app** (``raw_record`` vuoto), inclusa ogni loro modifica/annullo.
    private static func computeNewRecordsEffect(db: [String: Any], nAccounts: Int, chartAccounts: [[String: Any]]) -> [Decimal] {
        var balances = Array(repeating: Decimal.zero, count: nAccounts)
        guard let years = db["years"] as? [[String: Any]] else { return balances }
        for yd in years {
            for rec in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if boolFromJSON(rec["is_cancelled"]) { continue }
                if !stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
                let y = intFromJSON(rec["year"])
                if isDotazioneRecord(rec), y != legacyDotazioneYear { continue }
                let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
                let i1 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_primary_code"]))
                let i2 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_secondary_code"]))
                if i1 >= 0, i1 < nAccounts { balances[i1] += amount }
                if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts { balances[i2] -= amount }
            }
        }
        return balances
    }

    /// Compensa nel *sld* l’effetto delle righe **importate annullate** in app.
    private static func computeCancelledImportedAdjustment(
        db: [String: Any],
        latestYear: Int,
        nAccounts: Int,
        cutoff: String,
        chartAccounts: [[String: Any]]
    ) -> [Decimal] {
        var adj = Array(repeating: Decimal.zero, count: nAccounts)
        guard let years = db["years"] as? [[String: Any]] else { return adj }
        var pool: [[String: Any]] = []
        for yd in years {
            let y = intFromJSON(yd["year"])
            if y > latestYear { continue }
            pool.append(contentsOf: coerceToArrayOfStringKeyedDicts(yd["records"]))
        }
        pool.sort { recordMergeSortKey($0) < recordMergeSortKey($1) }
        for rec in pool {
            if !boolFromJSON(rec["is_cancelled"]) { continue }
            if stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
            if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
            let y = intFromJSON(rec["year"])
            if isDotazioneRecord(rec), y != legacyDotazioneYear { continue }
            let rDate = stringFromJSON(rec["date_iso"])
            if !rDate.isEmpty, rDate > cutoff { continue }
            let amount = -(parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero)
            let i1 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_primary_code"]))
            let i2 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_secondary_code"]))
            if i1 >= 0, i1 < nAccounts { adj[i1] += amount }
            if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts { adj[i2] -= amount }
        }
        return adj
    }

    private static func parseAmountLegacyDatField(_ value: String) -> Decimal? {
        let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "E", with: "")
            .replacingOccurrences(of: "L", with: "")
        if clean.isEmpty { return .zero }
        let pattern = "[+-]?\\d[\\d\\.]*([,\\.]\\d+)?"
        guard let re = try? NSRegularExpression(pattern: pattern, options: []),
              let m = re.firstMatch(in: clean, options: [], range: NSRange(location: 0, length: clean.utf16.count)),
              let sr = Range(m.range, in: clean) else { return nil }
        let num = String(clean[sr])
            .replacingOccurrences(of: ".", with: "")
            .replacingOccurrences(of: ",", with: ".")
        if num.isEmpty { return nil }
        return Decimal(string: num)
    }

    private static func syntheticRecordFromLegacyDatRaw(_ rawLine: String, hostYear: Int) -> [String: Any]? {
        let line = rawLine
        guard line.count >= legacyDatRecordLen else { return nil }
        let i23 = line.index(line.startIndex, offsetBy: 23)
        let i37 = line.index(line.startIndex, offsetBy: 37)
        let i39 = line.index(line.startIndex, offsetBy: 39)
        let i40 = line.index(line.startIndex, offsetBy: 40)
        let i42 = line.index(line.startIndex, offsetBy: 42)
        let i43 = line.index(line.startIndex, offsetBy: 43)
        guard let amt = parseAmountLegacyDatField(String(line[i23..<i37])) else { return nil }
        let catRaw = String(line[i37..<i39]).trimmingCharacters(in: .whitespacesAndNewlines)
        let acc1 = String(line[i39..<i40]).trimmingCharacters(in: .whitespacesAndNewlines)
        let acc2 = String(line[i42..<i43]).trimmingCharacters(in: .whitespacesAndNewlines)
        let catStr = (!catRaw.isEmpty && catRaw.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) })) ? catRaw : "0"
        let acc1c = acc1.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) ? acc1 : ""
        let acc2c = acc2.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) ? acc2 : ""
        return [
            "year": hostYear,
            "amount_eur": decimalStringForLightJson(amt),
            "category_code": catStr,
            "category_name": "",
            "account_primary_code": acc1c,
            "account_secondary_code": acc2c,
        ]
    }

    private static func recordContributionToBalanceVector(
        _ rec: [String: Any], nAccounts: Int, chartAccounts: [[String: Any]]
    ) -> [Decimal] {
        var out = Array(repeating: Decimal.zero, count: nAccounts)
        let y = intFromJSON(rec["year"])
        if isDotazioneRecord(rec), y != legacyDotazioneYear { return out }
        let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
        let i1 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_primary_code"]))
        let i2 = accountColumnIndexInLatestChart(chartAccounts, stringFromJSON(rec["account_secondary_code"]))
        if i1 >= 0, i1 < nAccounts { out[i1] += amount }
        if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts { out[i2] -= amount }
        return out
    }

    /// Differenza ``contrib(stato attuale) − contrib(blocco .dat originale)`` per ogni riga importata ancora attiva
    /// e modificata in app: rende visibili nei saldi le modifiche su righe legacy senza ricalcolare il *sld*.
    private static func computeImportedActiveEditAdjustment(
        db: [String: Any], latestYear: Int, nAccounts: Int, chartAccounts: [[String: Any]]
    ) -> [Decimal] {
        var adj = Array(repeating: Decimal.zero, count: nAccounts)
        guard let years = db["years"] as? [[String: Any]] else { return adj }
        for yd in years {
            let y = intFromJSON(yd["year"])
            if y > latestYear { continue }
            for rec in coerceToArrayOfStringKeyedDicts(yd["records"]) {
                if boolFromJSON(rec["is_cancelled"]) { continue }
                if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
                let raw = stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty { continue }
                if raw.count < legacyDatRecordLen { continue }
                guard let synth = syntheticRecordFromLegacyDatRaw(raw, hostYear: y) else { continue }
                let v0 = recordContributionToBalanceVector(synth, nAccounts: nAccounts, chartAccounts: chartAccounts)
                let v1 = recordContributionToBalanceVector(rec, nAccounts: nAccounts, chartAccounts: chartAccounts)
                for i in 0 ..< nAccounts { adj[i] += v1[i] - v0[i] }
            }
        }
        return adj
    }

    /// Saldo assoluto = ``*sld.aco`` + righe app + annulli su righe import + correzione modifiche su righe import.
    /// Per le colonne con twin import (riga annullata + ancora attiva) si sostituisce col replay che esclude il duplicato.
    private static func hybridAbsoluteBalancesForSaldi(db: [String: Any], todayCancelCutoff: String) -> [Decimal]? {
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return nil }
        let latestYear = years.map { intFromJSON($0["year"]) }.max() ?? 0
        guard let yearData = years.first(where: { intFromJSON($0["year"]) == latestYear }) else { return nil }
        let accounts = coerceToArrayOfStringKeyedDicts(yearData["accounts"])
        let n = accounts.count
        guard n > 0 else { return nil }
        let todayC = String(todayCancelCutoff.prefix(10))

        guard let la = legacyAbsoluteAmounts(db: db, nAccounts: n) else {
            let tk = importCancelTwinBalanceKeys(db: db)
            return computeBalancesAsOf(
                db: db, latestYear: latestYear, nAccounts: n, cutoff: todayC,
                excludeImportTwinActives: !tk.isEmpty, chartAccounts: accounts
            )
        }
        let nfx = computeNewRecordsEffect(db: db, nAccounts: n, chartAccounts: accounts)
        let canc = computeCancelledImportedAdjustment(
            db: db, latestYear: latestYear, nAccounts: n, cutoff: todayC, chartAccounts: accounts
        )
        let editAdj = computeImportedActiveEditAdjustment(
            db: db, latestYear: latestYear, nAccounts: n, chartAccounts: accounts
        )
        var out: [Decimal] = []
        out.reserveCapacity(n)
        for i in 0 ..< n {
            var v: Decimal = la[i]
            if i < nfx.count { v += nfx[i] }
            if i < canc.count { v += canc[i] }
            if i < editAdj.count { v += editAdj[i] }
            out.append(v)
        }
        let twinTags = importCancelTwinBalanceKeys(db: db)
        guard !twinTags.isEmpty else { return out }
        let aff = indicesTouchedByImportTwinActives(db: db, twinTags: twinTags, nAccounts: n, chartAccounts: accounts)
        guard !aff.isEmpty else { return out }
        let replayExcl = computeBalancesAsOf(
            db: db, latestYear: latestYear, nAccounts: n, cutoff: "9999-12-31",
            excludeImportTwinActives: true, chartAccounts: accounts
        )
        for i in aff where i < out.count && i < replayExcl.count {
            out[i] = replayExcl[i]
        }
        return out
    }

    private static func computeBalancesAsOf(
        db: [String: Any],
        latestYear: Int,
        nAccounts: Int,
        cutoff: String,
        excludeImportTwinActives: Bool = false,
        chartAccounts: [[String: Any]]
    ) -> [Decimal] {
        let twinTagSet: Set<String> = excludeImportTwinActives ? importCancelTwinBalanceKeys(db: db) : Set()
        var pool: [[String: Any]] = []
        if let years = db["years"] as? [[String: Any]] {
            for yd in years {
                let y = intFromJSON(yd["year"])
                if y > latestYear { continue }
                pool.append(contentsOf: coerceToArrayOfStringKeyedDicts(yd["records"]))
            }
        }
        pool.sort { recordMergeSortKey($0) < recordMergeSortKey($1) }
        var balances = Array(repeating: Decimal.zero, count: nAccounts)
        for rec in pool {
            if boolFromJSON(rec["is_cancelled"]) { continue }
            if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
            if !twinTagSet.isEmpty,
               !stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               twinTagSet.contains(twinKeyTag(importedRecordBalanceTwinKey(rec))) {
                continue
            }
            let y = intFromJSON(rec["year"])
            if isDotazioneRecord(rec), y != legacyDotazioneYear { continue }
            let rDate = stringFromJSON(rec["date_iso"])
            if !rDate.isEmpty, rDate > cutoff { continue }
            let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
            let c1 = stringFromJSON(rec["account_primary_code"])
            let c2 = stringFromJSON(rec["account_secondary_code"])
            let i1 = accountColumnIndexInLatestChart(chartAccounts, c1)
            let i2 = accountColumnIndexInLatestChart(chartAccounts, c2)
            if i1 >= 0, i1 < nAccounts { balances[i1] += amount }
            if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts { balances[i2] -= amount }
        }
        return balances
    }

    private static func computeFutureDatedOnly(
        db: [String: Any],
        latestYear: Int,
        nAccounts: Int,
        today: String,
        excludeImportTwinActives: Bool = false,
        chartAccounts: [[String: Any]]
    ) -> [Decimal] {
        let twinTagSet: Set<String> = excludeImportTwinActives ? importCancelTwinBalanceKeys(db: db) : Set()
        var pool: [[String: Any]] = []
        if let years = db["years"] as? [[String: Any]] {
            for yd in years {
                let y = intFromJSON(yd["year"])
                if y > latestYear { continue }
                pool.append(contentsOf: coerceToArrayOfStringKeyedDicts(yd["records"]))
            }
        }
        pool.sort { recordMergeSortKey($0) < recordMergeSortKey($1) }
        var balances = Array(repeating: Decimal.zero, count: nAccounts)
        for rec in pool {
            if boolFromJSON(rec["is_cancelled"]) { continue }
            if boolFromJSON(rec["is_virtuale_discharge"]) { continue }
            if !twinTagSet.isEmpty,
               !stringFromJSON(rec["raw_record"]).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               twinTagSet.contains(twinKeyTag(importedRecordBalanceTwinKey(rec))) {
                continue
            }
            let y = intFromJSON(rec["year"])
            if isDotazioneRecord(rec), y != legacyDotazioneYear { continue }
            let rDate = stringFromJSON(rec["date_iso"])
            if rDate.isEmpty || rDate <= today { continue }
            let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
            let c1 = stringFromJSON(rec["account_primary_code"])
            let c2 = stringFromJSON(rec["account_secondary_code"])
            let i1 = accountColumnIndexInLatestChart(chartAccounts, c1)
            let i2 = accountColumnIndexInLatestChart(chartAccounts, c2)
            if i1 >= 0, i1 < nAccounts { balances[i1] += amount }
            if isGirocontoRecord(rec), i2 >= 0, i2 < nAccounts { balances[i2] -= amount }
        }
        return balances
    }

    private static func accountChartIndexForReferenceCode(accs: [[String: Any]], refCode: String) -> Int? {
        let r = refCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !r.isEmpty else { return nil }
        for (ix, acc) in accs.enumerated() {
            let c = stringFromJSON(acc["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if c.isEmpty { continue }
            if c == r { return ix }
            if c.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
               r.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
               let ic = Int(c), let ir = Int(r), ic == ir {
                return ix
            }
        }
        return nil
    }

    private static func computeSpeseCcFooterAmounts(
        db: [String: Any],
        saldoAssoluti: [Decimal],
        accounts: [[String: Any]]
    ) -> [Decimal] {
        let n = saldoAssoluti.count
        var out = (0 ..< n).map { _ in Decimal.zero }
        guard n > 0 else { return out }
        for i in 0 ..< min(n, accounts.count) {
            if !boolFromJSON(accounts[i]["credit_card"]) { continue }
            let ref = stringFromJSON(accounts[i]["credit_card_reference_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !ref.isEmpty else { continue }
            guard let j = accountChartIndexForReferenceCode(accs: accounts, refCode: ref), j >= 0, j < n, j != i else { continue }
            let cardCode = stringFromJSON(accounts[i]["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !accountHasNonCancelledMovementTouchingCode(db: db, accountCode: cardCode) { continue }
            out[j] = out[j] + saldoAssoluti[i]
        }
        return out
    }

    private static func composeLightSaldiFiveRows(
        saldoAssoluti: [Decimal],
        speseFuture: [Decimal],
        speseCc: [Decimal],
        isCreditCard: [Bool]
    ) -> LightSaldiFiveRows {
        let n = saldoAssoluti.count
        let sfVals = (0 ..< n).map { i in i < speseFuture.count ? speseFuture[i] : .zero }
        let sccVals = (0 ..< n).map { i in i < speseCc.count ? speseCc[i] : .zero }
        let ccFlags = (0 ..< n).map { i in i < isCreditCard.count ? isCreditCard[i] : false }
        let saldoOggi = (0 ..< n).map { saldoAssoluti[$0] - sfVals[$0] }
        let disponibilitaOggi = (0 ..< n).map { ccFlags[$0] ? Decimal.zero : saldoOggi[$0] }
        let disponibilita = (0 ..< n).map { ccFlags[$0] ? Decimal.zero : saldoAssoluti[$0] + sccVals[$0] }

        var tAbs = Decimal.zero
        var tSf = Decimal.zero
        var tScc = Decimal.zero
        for i in 0 ..< n where !ccFlags[i] {
            tAbs += saldoAssoluti[i]
            tSf += sfVals[i]
            tScc += sccVals[i]
        }
        return (
            saldoOggi: saldoOggi,
            speseFuture: sfVals,
            disponibilitaOggi: disponibilitaOggi,
            speseCc: sccVals,
            disponibilita: disponibilita,
            totals: (
                abs: tAbs,
                sf: tSf,
                dispOggi: tAbs - tSf,
                scc: tScc,
                disp: tAbs + tScc
            )
        )
    }

    private static func refreshLightSaldiRowDerivedFromAbsDay(_ block: inout [String: Any]) {
        var rows = coerceToArrayOfStringKeyedDicts(block["rows"])
        guard !rows.isEmpty else { return }
        let absVals = rows.map { parseLooseDecimal(stringFromJSON($0["saldo_assoluto"])) ?? .zero }
        let dayVals = rows.map {
            parseLooseDecimal(stringFromJSON($0["saldo_alla_data"]))
                ?? parseLooseDecimal(stringFromJSON($0["saldo_oggi"]))
                ?? .zero
        }
        let sfVals = (0 ..< rows.count).map { i in
            parseLooseDecimal(stringFromJSON(rows[i]["spese_future"])) ?? (absVals[i] - dayVals[i])
        }
        let sccVals = rows.map {
            parseLooseDecimal(stringFromJSON($0["impegni_carte"]))
                ?? parseLooseDecimal(stringFromJSON($0["spese_cc"]))
                ?? .zero
        }
        let ccFlags = rows.map { boolFromJSON($0["credit_card"]) }
        let fiveRows = composeLightSaldiFiveRows(
            saldoAssoluti: absVals,
            speseFuture: sfVals,
            speseCc: sccVals,
            isCreditCard: ccFlags
        )
        var newRows: [[String: Any]] = []
        for (i, var m) in rows.enumerated() {
            m["saldo_alla_data"] = decimalStringForLightJson(fiveRows.saldoOggi[i])
            m["spese_future"] = decimalStringForLightJson(fiveRows.speseFuture[i])
            m["disponibilita_oggi"] = decimalStringForLightJson(fiveRows.disponibilitaOggi[i])
            m["spese_cc"] = decimalStringForLightJson(fiveRows.speseCc[i])
            m["impegni_carte"] = decimalStringForLightJson(fiveRows.speseCc[i])
            m["disponibilita"] = decimalStringForLightJson(fiveRows.disponibilita[i])
            m["disponibilita_assoluta"] = decimalStringForLightJson(fiveRows.disponibilita[i])
            newRows.append(m)
        }
        rows = newRows
        let totals = fiveRows.totals
        block["rows"] = rows
        block["totals"] = [
            "saldo_assoluti_non_cc": decimalStringForLightJson(totals.abs),
            "spese_future_non_cc": decimalStringForLightJson(totals.sf),
            "disponibilita_oggi_non_cc": decimalStringForLightJson(totals.dispOggi),
            "spese_cc_non_cc": decimalStringForLightJson(totals.scc),
            "impegni_carte_non_cc": decimalStringForLightJson(totals.scc),
            "disponibilita_non_cc": decimalStringForLightJson(totals.disp),
            "disponibilita_assoluta_non_cc": decimalStringForLightJson(totals.disp),
        ]
    }

    private static func buildLightSaldiSnapshotDict(from db: [String: Any]) -> [String: Any]? {
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return nil }
        let latestYear = years.map { intFromJSON($0["year"]) }.max() ?? 0
        guard let yearData = years.first(where: { intFromJSON($0["year"]) == latestYear }),
              let accounts = yearData["accounts"] as? [[String: Any]] else { return nil }
        let n = accounts.count
        guard n > 0 else { return nil }
        let today = todayIsoLocal()
        let namesFull = accounts.map { stringFromJSON($0["name"]) }
        let twinTags = importCancelTwinBalanceKeys(db: db)
        let excludeTwin = !twinTags.isEmpty
        let fut = computeFutureDatedOnly(
            db: db, latestYear: latestYear, nAccounts: n, today: today, excludeImportTwinActives: excludeTwin,
            chartAccounts: accounts
        )
        guard fut.count == n else { return nil }
        guard let saldoAbsFull = hybridAbsoluteBalancesForSaldi(db: db, todayCancelCutoff: today), saldoAbsFull.count == n else { return nil }

        let speseCcFull = computeSpeseCcFooterAmounts(db: db, saldoAssoluti: saldoAbsFull, accounts: accounts)
        let ccFlags = (0 ..< n).map { i in i < accounts.count ? boolFromJSON(accounts[i]["credit_card"]) : false }
        let fiveRows = composeLightSaldiFiveRows(
            saldoAssoluti: saldoAbsFull,
            speseFuture: fut,
            speseCc: speseCcFull,
            isCreditCard: ccFlags
        )
        let keep = saldiVisibleIndices(db: db, latestAccounts: accounts, namesFull: namesFull)

        var rows: [[String: Any]] = []
        for i in keep {
            let a = saldoAbsFull[i]
            let cc = i < ccFlags.count ? ccFlags[i] : false
            let code = stringFromJSON(accounts[i]["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            rows.append([
                "account_code": code.isEmpty ? String(i + 1) : code,
                "account_name": namesFull[i],
                "saldo_assoluto": decimalStringForLightJson(a),
                "saldo_alla_data": decimalStringForLightJson(fiveRows.saldoOggi[i]),
                "spese_future": decimalStringForLightJson(fiveRows.speseFuture[i]),
                "disponibilita_oggi": decimalStringForLightJson(fiveRows.disponibilitaOggi[i]),
                "spese_cc": decimalStringForLightJson(fiveRows.speseCc[i]),
                "impegni_carte": decimalStringForLightJson(fiveRows.speseCc[i]),
                "disponibilita": decimalStringForLightJson(fiveRows.disponibilita[i]),
                "disponibilita_assoluta": decimalStringForLightJson(fiveRows.disponibilita[i]),
                "credit_card": cc,
            ])
        }
        let keptAbs = keep.map { saldoAbsFull[$0] }
        let keptFuture = keep.map { fiveRows.speseFuture[$0] }
        let keptCards = keep.map { fiveRows.speseCc[$0] }
        let keptCc = keep.map { $0 < ccFlags.count ? ccFlags[$0] : false }
        let totals = composeLightSaldiFiveRows(
            saldoAssoluti: keptAbs,
            speseFuture: keptFuture,
            speseCc: keptCards,
            isCreditCard: keptCc
        ).totals
        return [
            "snapshot_date_iso": today,
            "year_basis": latestYear,
            "rows": rows,
            "totals": [
                "saldo_assoluti_non_cc": decimalStringForLightJson(totals.abs),
                "spese_future_non_cc": decimalStringForLightJson(totals.sf),
                "disponibilita_oggi_non_cc": decimalStringForLightJson(totals.dispOggi),
                "spese_cc_non_cc": decimalStringForLightJson(totals.scc),
                "impegni_carte_non_cc": decimalStringForLightJson(totals.scc),
                "disponibilita_non_cc": decimalStringForLightJson(totals.disp),
                "disponibilita_assoluta_non_cc": decimalStringForLightJson(totals.disp),
            ],
        ]
    }

    private static func attachLightSaldiFromFull(into lightDb: inout [String: Any], fullDb: [String: Any]) {
        guard let snap = buildLightSaldiSnapshotDict(from: fullDb) else { return }
        lightDb["light_saldi"] = snap
    }

    /// Costruisce il JSON da scrivere in ``*_light.enc`` (finestra mobile + ``light_saldi`` dal completo).
    public static func buildLightDatabaseForExport(from fullDb: [String: Any]) throws -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: fullDb, options: []),
              var out = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ContiDBError.invalidJSON
        }
        let window = lightWindowStartIsoForExport()
        guard let yearsIn = out["years"] as? [[String: Any]], !yearsIn.isEmpty else {
            attachLightSaldiFromFull(into: &out, fullDb: fullDb)
            return out
        }
        let maxYear = yearsIn.map { intFromJSON($0["year"]) }.max() ?? 0
        var yearsOut: [[String: Any]] = []
        var seenMax = false
        for y in yearsIn {
            let yn = intFromJSON(y["year"])
            let recs = coerceToArrayOfStringKeyedDicts(y["records"])
            let filtered = recs.filter { recordInLightWindowExport($0, windowStart: window) }
            var sorted = filtered
            sorted.sort { a, b in
                let ka = recordSortKeyNewestFirst(a)
                let kb = recordSortKeyNewestFirst(b)
                if ka.0 != kb.0 { return ka.0 > kb.0 }
                return ka.1 > kb.1
            }
            if yn != maxYear, sorted.isEmpty { continue }
            var yc = y
            yc["records"] = sorted
            yearsOut.append(yc)
            if yn == maxYear { seenMax = true }
        }
        if !seenMax {
            guard let tmpl = yearsIn.first(where: { intFromJSON($0["year"]) == maxYear }) else {
                throw ContiDBError.invalidJSON
            }
            var yc: [String: Any] = [
                "year": maxYear,
                "accounts": tmpl["accounts"] as Any,
                "categories": tmpl["categories"] as Any,
                "records": [] as [[String: Any]],
            ]
            for (k, v) in tmpl where yc[k] == nil {
                yc[k] = v
            }
            yearsOut.append(yc)
        }
        yearsOut.sort { intFromJSON($0["year"]) < intFromJSON($1["year"]) }
        out["years"] = yearsOut
        let head = String(todayIsoLocal().prefix(10))
        out["light_sidecar_generated_at"] = head
        out["light_sidecar_window_start"] = window
        attachLightSaldiFromFull(into: &out, fullDb: fullDb)
        return out
    }

    private static func maxRegistrationNumber(_ db: [String: Any]) -> Int {
        guard let years = db["years"] as? [[String: Any]] else { return 0 }
        var m = 0
        for y in years {
            for r in coerceToArrayOfStringKeyedDicts(y["records"]) {
                let v = intFromJSON(r["registration_number"])
                if v > m { m = v }
            }
        }
        return m
    }

    private static func collectLightIds(_ db: [String: Any]) -> Set<String> {
        guard let years = db["years"] as? [[String: Any]] else { return Set() }
        var s = Set<String>()
        for y in years {
            for r in coerceToArrayOfStringKeyedDicts(y["records"]) {
                let rid = stringFromJSON(r[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !rid.isEmpty { s.insert(rid) }
            }
        }
        return s
    }

    private static func ensureYearBucketForMerge(db: inout [String: Any], targetYear: Int) throws -> [String: Any] {
        var years = db["years"] as? [[String: Any]] ?? []
        if let y = years.first(where: { intFromJSON($0["year"]) == targetYear }) {
            return y
        }
        guard let latest = years.max(by: { intFromJSON($0["year"]) < intFromJSON($1["year"]) }) else {
            throw ContiDBError.invalidJSON
        }
        var newY: [String: Any] = [
            "year": targetYear,
            "accounts": latest["accounts"] as Any,
            "categories": latest["categories"] as Any,
            "records": [] as [[String: Any]],
        ]
        for (k, v) in latest where newY[k] == nil {
            newY[k] = v
        }
        years.append(newY)
        years.sort { intFromJSON($0["year"]) < intFromJSON($1["year"]) }
        db["years"] = years
        return newY
    }

    /// Come ``merge_light_new_records_into_main`` in ``light_enc_sidecar.py``.
    public static func mergeLightNewRecordsIntoMain(main: inout [String: Any], light: [String: Any]) -> Int {
        guard let lightYears = light["years"] as? [[String: Any]] else { return 0 }
        var existing = collectLightIds(main)
        var nextReg = maxRegistrationNumber(main) + 1
        var added = 0
        for yl in lightYears {
            let ynum = intFromJSON(yl["year"])
            for rec in coerceToArrayOfStringKeyedDicts(yl["records"]) {
                let rid = stringFromJSON(rec[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rid.isEmpty, !existing.contains(rid) else { continue }
                guard let jsonData = try? JSONSerialization.data(withJSONObject: rec, options: []),
                      var recCopy = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else { continue }
                do {
                    _ = try ensureYearBucketForMerge(db: &main, targetYear: ynum)
                } catch {
                    continue
                }
                guard var allYears = main["years"] as? [[String: Any]],
                      let idx = allYears.firstIndex(where: { intFromJSON($0["year"]) == ynum }) else { continue }
                var yb = allYears[idx]
                var recs = coerceToArrayOfStringKeyedDicts(yb["records"])
                let nextSi = (recs.map { intFromJSON($0["source_index"]) }.max() ?? 0) + 1
                recCopy["source_index"] = nextSi
                recCopy["legacy_registration_number"] = nextSi
                recCopy["legacy_registration_key"] = "APP:conti_light:\(ynum):\(rid)"
                recCopy["registration_number"] = nextReg
                nextReg += 1
                recs.append(recCopy)
                yb["records"] = recs
                allYears[idx] = yb
                main["years"] = allYears
                existing.insert(rid)
                added += 1
            }
        }
        return added
    }

    private static func recordWithoutIosSupersedesForMainWrite(_ rec: [String: Any]) -> [String: Any] {
        var m = rec
        m.removeValue(forKey: contiLightEditSupersedesYearKey)
        m.removeValue(forKey: contiLightEditSupersedesLegacyKeyKey)
        m.removeValue(forKey: contiLightEditSupersedesSourceIndexKey)
        return m
    }

    /// Campi «verifica conto» (asterischi sul desktop). L’app light non li imposta in UI: vanno preservati dal record già nel main o dalla riga sessione pre-modifica.
    private static let accountVerificationFieldKeys: [String] = [
        "account_primary_flags",
        "account_primary_with_flags",
        "account_secondary_flags",
        "account_secondary_with_flags",
    ]

    /// Copia i campi verifica da ``existing`` su ``merged`` se presenti in ``existing`` (non sovrascrivere con template vuoti da immissione light).
    private static func copyAccountVerificationFields(from existing: [String: Any], into merged: inout [String: Any]) {
        for k in accountVerificationFieldKeys {
            if existing[k] != nil {
                merged[k] = existing[k]
            }
        }
    }

    /// Dopo un merge light → main: ``incoming`` porta i dati modificabili da iOS; ``existingInMain`` è la riga attuale nel file completo (appena letto).
    private static func lightIncomingRecordMergedWithMainVerification(
        existingInMain: [String: Any],
        incoming: [String: Any]
    ) -> [String: Any] {
        var merged = incoming
        copyAccountVerificationFields(from: existingInMain, into: &merged)
        return merged
    }

    /// Toglie dal completo la riga «vecchia» quando una modifica iOS sposta l’anno (prima: desktop senza `conti_light_id`).
    private static func removeMainRecordForIosSupersede(
        main: inout [String: Any],
        year: Int,
        legacyKey: String,
        sourceIndex: Int
    ) -> Bool {
        let k = legacyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var allYears = main["years"] as? [[String: Any]],
              let yi = allYears.firstIndex(where: { intFromJSON($0["year"]) == year })
        else { return false }
        var recs = coerceToArrayOfStringKeyedDicts(allYears[yi]["records"])
        guard !recs.isEmpty else { return false }
        let j: Int? = {
            if !k.isEmpty {
                return recs.firstIndex { stringFromJSON($0["legacy_registration_key"]) == k }
            }
            return recs.firstIndex { intFromJSON($0["source_index"]) == sourceIndex }
        }()
        guard let rj = j else { return false }
        recs.remove(at: rj)
        var yb = allYears[yi]
        yb["records"] = recs
        allYears[yi] = yb
        main["years"] = allYears
        return true
    }

    private static func findInMainIndexByContiLightId(
        _ main: [String: Any],
        contiId: String
    ) -> (yi: Int, ri: Int)? {
        let id = contiId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, let allYears = main["years"] as? [[String: Any]] else { return nil }
        for (yi, yd) in allYears.enumerated() {
            for (ri, r) in coerceToArrayOfStringKeyedDicts(yd["records"]).enumerated() {
                let m = stringFromJSON(r[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
                if m == id { return (yi, ri) }
            }
        }
        return nil
    }

    private static func findInMainIndexByYearAndLegacy(
        _ main: [String: Any],
        year: Int,
        legacyKey: String
    ) -> (yi: Int, ri: Int)? {
        let lk = legacyKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lk.isEmpty, let allYears = main["years"] as? [[String: Any]],
              let yi = allYears.firstIndex(where: { intFromJSON($0["year"]) == year })
        else { return nil }
        for (ri, r) in coerceToArrayOfStringKeyedDicts(allYears[yi]["records"]).enumerated() {
            if stringFromJSON(r["legacy_registration_key"]) == lk { return (yi, ri) }
        }
        return nil
    }

    private static func appendRecordToMainYear(main: inout [String: Any], year: Int, rec: [String: Any]) throws {
        _ = try ensureYearBucketForMerge(db: &main, targetYear: year)
        guard var allY = main["years"] as? [[String: Any]],
              let yi = allY.firstIndex(where: { intFromJSON($0["year"]) == year })
        else { return }
        var yb = allY[yi]
        var recs = coerceToArrayOfStringKeyedDicts(yb["records"])
        recs.append(rec)
        yb["records"] = recs
        allY[yi] = yb
        main["years"] = allY
    }

    /**
     Sostituisce o sposta in main le righe del light (per `conti_light_record_id` e/o stessa `legacy_registration_key` nello stesso anno, anche record desktop), dopo eventuale rimozione con ``conti_light_edit_supersedes_*``.

     Per ogni riga già presente nel file **completo**, i campi di verifica conto (asterischi) sono presi dalla copia **main** appena letta, non dalla sessione light: così una sessione iOS non può azzerare verifiche fatte sul desktop se l’utente non ha modificato quelle righe dal form.
     */
    public static func upsertLightSessionRecordsInMain(main: inout [String: Any], light: [String: Any]) -> Int {
        guard let lightYears = light["years"] as? [[String: Any]] else { return 0 }
        var flat: [[String: Any]] = []
        for yl in lightYears {
            for recL in coerceToArrayOfStringKeyedDicts(yl["records"]) {
                if let d = try? JSONSerialization.data(withJSONObject: recL, options: []),
                   let c = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                    flat.append(c)
                }
            }
        }
        var updated = 0
        for rec0 in flat where rec0[contiLightEditSupersedesYearKey] != nil {
            let yS = intFromJSON(rec0[contiLightEditSupersedesYearKey])
            let kS = stringFromJSON(rec0[contiLightEditSupersedesLegacyKeyKey])
            let siS = intFromJSON(rec0[contiLightEditSupersedesSourceIndexKey])
            if yS != 0, removeMainRecordForIosSupersede(main: &main, year: yS, legacyKey: kS, sourceIndex: siS) {
                updated += 1
            }
        }
        for rec0 in flat {
            let recL = recordWithoutIosSupersedesForMainWrite(rec0)
            let yNew = intFromJSON(recL["year"])
            let rid = stringFromJSON(recL[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
            let legacy = stringFromJSON(recL["legacy_registration_key"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard yNew > 0 else { continue }
            guard !rid.isEmpty || !legacy.isEmpty else { continue }
            var found: (yi: Int, ri: Int)?
            if !rid.isEmpty {
                found = findInMainIndexByContiLightId(main, contiId: rid)
            }
            if found == nil, !legacy.isEmpty {
                found = findInMainIndexByYearAndLegacy(main, year: yNew, legacyKey: legacy)
            }
            guard var allYears = main["years"] as? [[String: Any]] else { continue }
            if let (fyi, fri) = found {
                let yOld = intFromJSON(allYears[fyi]["year"])
                if yOld == yNew {
                    var recs = coerceToArrayOfStringKeyedDicts(allYears[fyi]["records"])
                    let prevMain = recs[fri]
                    recs[fri] = lightIncomingRecordMergedWithMainVerification(existingInMain: prevMain, incoming: recL)
                    var yb = allYears[fyi]
                    yb["records"] = recs
                    allYears[fyi] = yb
                    main["years"] = allYears
                    updated += 1
                } else {
                    var recsOld = coerceToArrayOfStringKeyedDicts(allYears[fyi]["records"])
                    let removedFromOldYear = recsOld[fri]
                    recsOld.remove(at: fri)
                    var ybOld = allYears[fyi]
                    ybOld["records"] = recsOld
                    allYears[fyi] = ybOld
                    main["years"] = allYears
                    do {
                        _ = try ensureYearBucketForMerge(db: &main, targetYear: yNew)
                    } catch {
                        continue
                    }
                    guard var allY2 = main["years"] as? [[String: Any]],
                          let yiN = allY2.firstIndex(where: { intFromJSON($0["year"]) == yNew })
                    else { continue }
                    var ybN = allY2[yiN]
                    var recsN = coerceToArrayOfStringKeyedDicts(ybN["records"])
                    if !rid.isEmpty, let j = recsN.firstIndex(where: {
                        stringFromJSON($0[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines) == rid
                    }) {
                        let prevNj = recsN[j]
                        recsN[j] = lightIncomingRecordMergedWithMainVerification(existingInMain: prevNj, incoming: recL)
                    } else {
                        recsN.append(lightIncomingRecordMergedWithMainVerification(existingInMain: removedFromOldYear, incoming: recL))
                    }
                    ybN["records"] = recsN
                    allY2[yiN] = ybN
                    main["years"] = allY2
                    updated += 1
                }
            } else if !rid.isEmpty {
                do {
                    try appendRecordToMainYear(main: &main, year: yNew, rec: recL)
                    updated += 1
                } catch {
                    continue
                }
            }
        }
        return updated
    }

    // MARK: - Immissione light → .enc (merge completo + saldi)

    private static let maxRecordNoteLen = 100
    private static let maxChequeLen = 12

    /// Copia profonda del dizionario DB (mutazioni sicure).
    public static func deepCopyDb(_ db: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: db, options: [])
        guard let copy = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ContiDBError.invalidJSON
        }
        return copy
    }

    /// Come ``immissione_date_bounds`` / ``format_money`` sul desktop.
    public static func immissioneDateBoundsIso() -> (minIso: String, maxIso: String) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let today = Date()
        let dMin = cal.date(byAdding: .year, value: -1, to: today) ?? today
        let dMax = cal.date(byAdding: .year, value: 1, to: today) ?? today
        func iso(_ d: Date) -> String {
            let c = cal.dateComponents([.year, .month, .day], from: d)
            guard let y = c.year, let m = c.month, let da = c.day else { return todayIsoLocal() }
            return String(format: "%04d-%02d-%02d", y, m, da)
        }
        return (iso(dMin), iso(dMax))
    }

    /// Calendario immissione: da stringa `yyyy-MM-dd` a mezzanotte nel fuso locale.
    public static func dateFromIsoCalendarLocal(_ iso: String) -> Date? {
        let p = String(iso.prefix(10))
        let parts = p.split(separator: "-")
        guard parts.count == 3,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2])
        else { return nil }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        return cal.date(from: DateComponents(year: y, month: m, day: d))
    }

    public static func isoDateStringFromDateLocal(_ date: Date) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let c = cal.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { return todayIsoLocal() }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// True se l’importo è valido per il salvataggio (non zero, formato accettato).
    public static func lightImmissioneAmountIsValidNonZero(amountText: String, girataSelected: Bool) -> Bool {
        (try? parseAmountForNewRecordImmissione(amountText: amountText, girata: girataSelected)) != nil
    }

    /// Testo iniziale / dopo cancella: segno `−` (default uscite), come da convenzione immissione.
    public static let lightImmissioneDefaultAmountText: String = "-"

    /// Filtra l’immissione al volo: un solo `+`/`-` iniziale, cifre, una sola `,` decimale, al massimo 2 cifre frazionarie. `,` iniziale → `0,`. Rimuove i `.` migliaia se c’è già `,`.
    public static func normalizedEuroImmissioneAmountFieldText(_ input: String) -> String {
        var s0 = input.replacingOccurrences(of: "\u{2212}", with: "-")
        s0 = s0.replacingOccurrences(of: "\u{00A0}", with: "")
        s0 = s0.replacingOccurrences(of: " ", with: "")
        if s0.isEmpty { return "" }
        var sign: Character?
        if let f = s0.first, f == "+" || f == "-" {
            sign = f
            s0 = String(s0.dropFirst())
        }
        var s = String()
        s.reserveCapacity(s0.count)
        for ch in s0 {
            if ch == "+" || ch == "-" { continue }
            s.append(ch)
        }
        if s.isEmpty { return sign.map { String($0) } ?? "" }
        if s.contains(",") {
            s = s.replacingOccurrences(of: ".", with: "")
        } else {
            let nDots = s.filter { $0 == "." }.count
            if nDots == 1 { s = s.replacingOccurrences(of: ".", with: ",") } else if nDots > 1 { s = s.replacingOccurrences(of: ".", with: "") }
        }
        if s.first == "," { s = "0" + s }
        if s.isEmpty, sign != nil { return String(sign!) }
        var intB = String()
        var fracB = String()
        var hasComma = false
        for ch in s {
            if ("0"..."9").contains(ch) {
                if !hasComma { intB.append(ch) } else if fracB.count < 2 { fracB.append(ch) }
            } else if ch == "," {
                if !hasComma { hasComma = true } else { break }
            }
        }
        if hasComma, intB.isEmpty { intB = "0" }
        var body = intB
        if hasComma {
            body += ","
            body += fracB
        }
        if let sg = sign { return String(sg) + body }
        return body
    }

    /// Dopo l’editing: formato italiano con 2 decimali (stesso criterio di ``formatEuroTwoDecimals``). Girata: modulo positivo. Campo «solo -» o vuoto: torna a ``lightImmissioneDefaultAmountText``.
    public static func formatEuroImmissioneOnExit(amountText: String, girataSelected: Bool) -> String {
        let t = normalizedEuroImmissioneAmountFieldText(amountText)
        if t.isEmpty { return lightImmissioneDefaultAmountText }
        if t == lightImmissioneDefaultAmountText { return lightImmissioneDefaultAmountText }
        var s = t
        var neg = false
        if s.first == "-" {
            neg = true
            s.removeFirst()
        } else if s.first == "+" {
            neg = false
            s.removeFirst()
        } else {
            neg = false
        }
        if s == "," { s = "0" }
        guard let mag = parseLooseDecimal(s) else { return t }
        if girataSelected { return formatEuroTwoDecimals(mag) }
        let v = neg ? -mag : mag
        return formatEuroTwoDecimals(v)
    }

    /// Ritorna `true` se la parte frazionaria (dopo l’ultima `,` o avendo normalizzato) ha almeno 2 cifre decimali, per chiudere la tastiera e passare al campo successivo.
    public static func euroImmissioneAmountHasAtLeastTwoDecimalDigits(_ amountText: String) -> Bool {
        let t = normalizedEuroImmissioneAmountFieldText(amountText)
        var s = t
        if let f = s.first, f == "+" || f == "-" {
            s.removeFirst()
        }
        guard let idx = s.lastIndex(where: { $0 == "," || $0 == "." }) else { return false }
        let frac = s[s.index(after: idx)...]
        guard !frac.isEmpty else { return false }
        return frac.count >= 2
            && frac.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
    }

    /// Serializzazione importo: due decimali, punto (stesso schema JSON del desktop).
    public static func formatMoneyForDb(_ value: Decimal) -> String {
        let n = NSDecimalNumber(decimal: value)
        let h = NSDecimalNumberHandler(
            roundingMode: .plain,
            scale: 2,
            raiseOnExactness: false,
            raiseOnOverflow: false,
            raiseOnUnderflow: false,
            raiseOnDivideByZero: false
        )
        let r = n.rounding(accordingToBehavior: h)
        let f = NumberFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f.string(from: r) ?? "0.00"
    }

    private static func sanitizeLightImmissioneLine(_ raw: String, maxLen: Int) -> String {
        let t = raw
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count <= maxLen { return t }
        return String(t.prefix(maxLen))
    }

    private static func accountCodeFrozenInDb(db: [String: Any], accountCode: String) -> Bool {
        let code = accountCode.trimmingCharacters(in: .whitespacesAndNewlines)
        if code.isEmpty { return false }
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return false }
        let yMax = years.map { intFromJSON($0["year"]) }.max() ?? 0
        guard let yd = years.first(where: { intFromJSON($0["year"]) == yMax }) else { return false }
        let accs = coerceToArrayOfStringKeyedDicts(yd["accounts"])
        for a in accs {
            let c = stringFromJSON(a["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            if accountCodesEqualForRecords(c, code) {
                return boolFromJSON(a["frozen"])
            }
        }
        return false
    }

    /// Importo: girata → sempre negativa in modulo; altrimenti segno da prefisso `+` / `−` / `-` sul testo.
    private static func parseAmountForNewRecordImmissione(amountText: String, girata: Bool) throws -> Decimal {
        var s = normalizedEuroImmissioneAmountFieldText(amountText.trimmingCharacters(in: .whitespacesAndNewlines))
        var signNeg = false
        if let f = s.first {
            if f == "-" || f == "−" {
                signNeg = true
                s.removeFirst()
            } else if f == "+" {
                s.removeFirst()
            }
        }
        guard let mag = parseLooseDecimal(s), mag != .zero else {
            throw ContiLightImmissioneError.message("Importo non valido o a zero.")
        }
        let a = abs(mag)
        if girata { return -a }
        return signNeg ? -a : a
    }

    /**
     Costruisce il dizionario registrazione (prima dell’append in sessione): ``conti_light_record_id`` UUID,
     campi allineati a ``_collect_new_record_payload`` in ``main_app.py``.
     */
    public static func buildNewLightRecordTemplate(
        db: [String: Any],
        catCode: String,
        acc1Code: String,
        acc2Code: String,
        dateText: String,
        amountText: String,
        chequeText: String,
        noteText: String,
        lightRecordId: String,
        isVirtualeDischarge: Bool = false
    ) throws -> [String: Any] {
        let rid = lightRecordId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rid.isEmpty else {
            throw ContiLightImmissioneError.message("Identificativo interno mancante.")
        }
        guard let lists = immissionePickLists(from: db) else {
            throw ContiLightImmissioneError.message("Dati piano (categorie/conti) non disponibili.")
        }
        let catTrim = catCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cat = lists.categorie.first(where: { $0.code == catTrim }) else {
            throw ContiLightImmissioneError.message("Seleziona una categoria.")
        }
        let acc1Trim = acc1Code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let acc1 = lists.conti.first(where: { $0.code == acc1Trim }) else {
            throw ContiLightImmissioneError.message("Seleziona un conto.")
        }
        let girata = isGirataContoContoDisplayName(cat.displayName)
        if isVirtualeDischarge, girata {
            throw ContiLightImmissioneError.message(
                "Durante lo scarico del saldo virtuale non è possibile registrare una Girata conto/conto."
            )
        }
        let acc2Trim = acc2Code.trimmingCharacters(in: .whitespacesAndNewlines)
        let acc2 = girata ? lists.conti.first(where: { $0.code == acc2Trim }) : nil
        if girata {
            guard let a2 = acc2 else {
                throw ContiLightImmissioneError.message("Nel giroconto serve il secondo conto.")
            }
            if a2.code == acc1.code {
                throw ContiLightImmissioneError.message("Il secondo conto deve essere diverso dal primo.")
            }
            if a2.isCreditCard {
                throw ContiLightImmissioneError.message(
                    "Nelle girate conto/conto il secondo conto non può essere un conto carta di credito."
                )
            }
        }
        guard let dIsoFull = parseItalianOrIsoDateToIso(dateText) else {
            throw ContiLightImmissioneError.message("Data non valida (gg/mm/aaaa).")
        }
        let dIso = String(dIsoFull.prefix(10))
        let bounds = immissioneDateBoundsIso()
        if dIso < bounds.minIso || dIso > bounds.maxIso {
            throw ContiLightImmissioneError.message("Data fuori intervallo consentito (da −1 anno a +1 anno da oggi).")
        }
        if accountCodeFrozenInDb(db: db, accountCode: acc1.code) {
            throw ContiLightImmissioneError.message("Uno dei conti selezionati è congelato: non è possibile registrare su quel conto.")
        }
        if girata, let a2f = acc2, accountCodeFrozenInDb(db: db, accountCode: a2f.code) {
            throw ContiLightImmissioneError.message("Uno dei conti selezionati è congelato: non è possibile registrare su quel conto.")
        }
        var amt = try parseAmountForNewRecordImmissione(amountText: amountText, girata: girata)
        if isVirtualeDischarge {
            let residual = virtualeOpenResidual(from: db)
            amt = virtualeCorrectClosingAmount(residual: residual, item: amt)
        }
        let acc1IsCassa = acc1.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("cassa") == .orderedSame
        let acc1IsVirtuale = acc1.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
            || acc1.code.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
        let chqOut: String = {
            if acc1IsCassa || acc1IsVirtuale { return "-" }
            if acc1.isCreditCard { return sanitizeLightImmissioneLine("ccarta", maxLen: maxChequeLen) }
            let t = sanitizeLightImmissioneLine(chequeText, maxLen: maxChequeLen).trimmingCharacters(in: .whitespacesAndNewlines)
            return t.isEmpty ? "-" : t
        }()
        let noteSan = sanitizeLightImmissioneLine(noteText, maxLen: maxRecordNoteLen)
        let noteOut = noteSan.isEmpty ? "-" : noteSan
        guard let targetYear = Int(String(dIso.prefix(4))), (1500 ... 3000).contains(targetYear) else {
            throw ContiLightImmissioneError.message("Data non valida.")
        }
        let amtStr = formatMoneyForDb(amt)
        let acc2Name: String
        let acc2CodeOut: String
        if girata, let g2 = acc2 {
            acc2Name = g2.name
            acc2CodeOut = g2.code
        } else {
            acc2Name = ""
            acc2CodeOut = ""
        }
        var rec: [String: Any] = [
            "year": targetYear,
            "source_folder": "APP",
            "source_file": "conti_light",
            "source_index": 0,
            "legacy_registration_number": 0,
            "legacy_registration_key": "",
            "registration_number": 0,
            "date_iso": dIso,
            "category_code": cat.code,
            "category_name": cat.storageName,
            "category_note": cat.planNote == "-" ? "" : cat.planNote,
            "account_primary_code": acc1.code,
            "account_primary_flags": "",
            "account_primary_with_flags": acc1.code,
            "account_primary_name": acc1.name,
            "account_secondary_code": acc2CodeOut,
            "account_secondary_flags": "",
            "account_secondary_with_flags": acc2CodeOut,
            "account_secondary_name": acc2Name,
            "amount_eur": amtStr,
            "amount_lire_original": NSNull(),
            "note": noteOut,
            "cheque": chqOut,
            "raw_flags": "",
            "is_cancelled": false,
            "source_currency": "E",
            "display_currency": "E",
            "display_amount": amtStr,
            "raw_record": "",
            "is_virtuale_discharge": isVirtualeDischarge,
            contiLightRecordIdKey: rid,
        ]
        return rec
    }

    /// Aggiunge la registrazione all’albero ``years`` della sessione (indici e numerazione coerenti con il merge desktop).
    @discardableResult
    public static func appendLightSessionRecord(db: inout [String: Any], recordTemplate: [String: Any]) throws -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: recordTemplate, options: []),
              var rec = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ContiDBError.invalidJSON
        }
        let y = intFromJSON(rec["year"])
        _ = try ensureYearBucketForMerge(db: &db, targetYear: y)
        guard var allYears = db["years"] as? [[String: Any]],
              let idx = allYears.firstIndex(where: { intFromJSON($0["year"]) == y }) else {
            throw ContiDBError.invalidJSON
        }
        var yb = allYears[idx]
        var recs = coerceToArrayOfStringKeyedDicts(yb["records"])
        let nextSi = (recs.map { intFromJSON($0["source_index"]) }.max() ?? 0) + 1
        rec["source_index"] = nextSi
        rec["legacy_registration_number"] = nextSi
        let rid = stringFromJSON(rec[contiLightRecordIdKey]).trimmingCharacters(in: .whitespacesAndNewlines)
        rec["legacy_registration_key"] = "APP:conti_light:\(y):\(rid)"
        rec["registration_number"] = maxRegistrationNumber(db) + 1
        recs.append(rec)
        yb["records"] = recs
        allYears[idx] = yb
        db["years"] = allYears
        return rec
    }

    /**
     Scrive su disco **solo** ``*_light.enc``.

     Il ``conti_utente_*.enc`` completo resta di proprietà del desktop (merge delle righe light all’avvio).
     Così si evitano overwrite ravvicinati del completo via Dropbox File Provider e si riducono le conflicted copy.

     ``recordForSaldi`` resta per compatibilità con i chiamanti; i saldi sul light vengono ricalcolati dai movimenti in sessione.
     ``password`` / ``email`` non sono usati per autenticare il completo in questo percorso (sola scrittura light).
     */
    public static func persistSessionDbToEncryptedFiles(
        sessionDb: [String: Any],
        recordForSaldi: [String: Any],
        lightEncURL: URL,
        keyURL: URL,
        email: String,
        password: String
    ) throws -> (sessionLight: [String: Any], mergedIntoFull: Int, note: String) {
        _ = recordForSaldi
        _ = email
        _ = password
        return try withPersistLifetimeProtection {
            _ = waitForPathsStableIfDropbox([keyURL, lightEncURL])
            let keyString = try coordinatedStringContents(of: keyURL, encoding: .utf8)
            var lightOnly = try deepCopyDb(sessionDb)
            guard dictionaryFromAnyRoot(lightOnly["light_saldi"]) != nil else {
                throw ContiLightImmissioneError.message(
                    "Nel file light manca il blocco «light_saldi». Rigenera il file *_light.enc salvando sul desktop, poi riprova."
                )
            }
            recomputeLightSaldiFromFullDb(&lightOnly)
            try saveEncryptedDbToDisk(db: lightOnly, encURL: lightEncURL, keyString: keyString)
            let msg = """
            Salvato il file light nella cartella dati. \
            Il database completo verrà aggiornato al prossimo avvio dell’app desktop (import delle registrazioni Conti light).
            """
            return (lightOnly, 0, msg)
        }
    }

    /// Cifratura Fernet + scrittura che **preserva l’identità** del file Dropbox.
    /// ``Data.write(.atomic)`` nella cartella File Provider crea un file nuovo (temp+rename) → conflicted copy.
    private static func writeFernetEncryptedDb(db: [String: Any], encURL: URL, keyString: String) throws {
        guard let enc = FernetEncryptor(keyFileContents: keyString) else {
            throw ContiDBError.cannotEncrypt
        }
        let opts: JSONSerialization.WritingOptions = [.prettyPrinted]
        let jsonData = try JSONSerialization.data(withJSONObject: db, options: opts)
        let tokenUtf8 = try enc.encryptToUTF8String(plaintext: jsonData)
        let parent = encURL.deletingLastPathComponent()
        if pathLooksUnderDropbox(encURL) {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDir), isDir.boolValue else {
                throw ContiLightImmissioneError.message(
                    "Cartella dati non trovata. Riseleziona Dropbox → ContiCursor. Il file .enc non viene creato in un’altra cartella."
                )
            }
        } else {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        guard let outData = tokenUtf8.data(using: .utf8) else { throw ContiDBError.cannotEncrypt }
        try writeDataPreservingCloudIdentity(outData, to: encURL)
    }

    /// Crea o sostituisce il segnaposto con la stessa scrittura del file ``*_light.enc``.
    /// Quella è la scrittura che Dropbox pubblica. ``UIDocument`` e ``.forReplacing`` hanno lasciato
    /// il file fermo alla versione precedente.
    public nonisolated static func createMarkerFile(_ data: Data, at url: URL) throws {
        if pathLooksUnderDropbox(url) {
            hydrateMarkerFileIfNeeded(url)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            try data.write(to: url, options: [])
            return
        }
        try writeDataPreservingCloudIdentity(data, to: url)
    }

    /// Il file cloud esiste ma non è ancora sul telefono. Si scarica prima di scrivere, non dopo:
    /// una lettura successiva riscaricherebbe lo 0 e cancellerebbe l'1 appena scritto.
    private nonisolated static func hydrateMarkerFileIfNeeded(_ url: URL) {
        dropResourceValueCache(url)
        if markerBytesAvailable(url) { return }
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            if markerBytesAvailable(url) { return }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }

    private nonisolated static func markerBytesAvailable(_ url: URL) -> Bool {
        dropResourceValueCache(url)
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        let values = try? url.resourceValues(forKeys: [
            .ubiquitousItemDownloadingStatusKey,
            .ubiquitousItemIsDownloadingKey,
            .fileSizeKey,
        ])
        if values?.ubiquitousItemIsDownloading == true { return false }
        if values?.ubiquitousItemDownloadingStatus == .notDownloaded { return false }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return false }
        return (values?.fileSize ?? 0) > 0
    }

    /// Fuori da Dropbox: scrittura atomica classica. Su Dropbox/File Provider: overwrite **in-place**.
    /// ``.forReplacing`` e ``replaceItemAt`` danno al file una identità nuova: Dropbox tiene la versione
    /// precedente come conflicted copy, una per ogni salvataggio.
    private static func writeDataPreservingCloudIdentity(_ data: Data, to destURL: URL) throws {
        if !pathLooksUnderDropbox(destURL) {
            try data.write(to: destURL, options: .atomic)
            return
        }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinatorError: NSError?
        var writeError: Error?
        coordinator.coordinate(
            writingItemAt: destURL,
            options: [],
            error: &coordinatorError
        ) { writeURL in
            do {
                try writeBytesInPlace(data, to: writeURL)
            } catch {
                writeError = error
            }
        }
        if let coordinatorError {
            throw coordinatorError
        }
        if let writeError {
            throw writeError
        }
    }

    /// Sovrascrive i byte del file esistente. Non usa ``replaceItemAt``: quel replace è la conflicted copy.
    private static func writeBytesInPlace(_ data: Data, to writeURL: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: writeURL.path) {
            if pathLooksUnderDropbox(writeURL) {
                // Dopo un evict il file manca in locale ma esiste sul cloud: riscaricare e sovrascrivere.
                // Creare un file nuovo sul File Provider lo carica in una cartella Dropbox diversa.
                try? fm.startDownloadingUbiquitousItem(at: writeURL)
                let deadline = Date().addingTimeInterval(8)
                while !fm.fileExists(atPath: writeURL.path), Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }
            if !fm.fileExists(atPath: writeURL.path) {
                if pathLooksUnderDropbox(writeURL) {
                    throw ContiLightImmissioneError.message(
                        "Salvataggio bloccato: il file *_light.enc non è nella cartella dati. Non ne creo uno nuovo. Riseleziona Dropbox → ContiCursor e attendi la sincronizzazione."
                    )
                }
                try data.write(to: writeURL, options: [])
                return
            }
        }
        do {
            let handle = try FileHandle(forWritingTo: writeURL)
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: data)
            try handle.truncate(atOffset: UInt64(data.count))
            try handle.synchronize()
        } catch {
            try data.write(to: writeURL, options: [])
        }
    }

    /// Copia cifrata della sessione **fuori** da Dropbox. Ogni registrazione la aggiorna subito;
    /// il ``*_light.enc`` nella cartella dati si scrive una sola volta all’uscita (o al prossimo accesso).
    public static func pendingLightSessionEncURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ContiLight", isDirectory: true)
        return base.appendingPathComponent("pending_light_session.enc", isDirectory: false)
    }

    public static func pendingLightSessionExists() -> Bool {
        FileManager.default.fileExists(atPath: pendingLightSessionEncURL().path)
    }

    /// Registrazioni non ancora confermate dal Mac. Restano sul telefono, non su Dropbox.
    public static func lanUnsentSessionEncURL() -> URL {
        pendingLightSessionEncURL()
            .deletingLastPathComponent()
            .appendingPathComponent("lan_unsent_session.enc", isDirectory: false)
    }

    /// Ultimo elenco confermato dal Mac. Serve per aprire Light quando il Mac è spento.
    public static func lanLastSessionEncURL() -> URL {
        pendingLightSessionEncURL()
            .deletingLastPathComponent()
            .appendingPathComponent("lan_last_session.enc", isDirectory: false)
    }

    public static func saveLanLastSession(db: [String: Any], keyString: String) throws {
        try writeFernetEncryptedDb(db: db, encURL: lanLastSessionEncURL(), keyString: keyString)
    }

    public static func loadLanLastSession(keyString: String) throws -> [String: Any]? {
        let url = lanLastSessionEncURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decryptPayload(encData: data, keyString: keyString, loginOnly: true)
    }

    private static var lanUnsentGeneration = 0

    public static func saveLanUnsentSession(db: [String: Any], keyString: String) throws -> Int {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        lanUnsentGeneration += 1
        let generation = lanUnsentGeneration
        try writeFernetEncryptedDb(db: db, encURL: lanUnsentSessionEncURL(), keyString: keyString)
        return generation
    }

    public static func lanUnsentGenerationNow() -> Int {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        return lanUnsentGeneration
    }

    public static func loadLanUnsentSession(keyString: String) throws -> [String: Any]? {
        let url = lanUnsentSessionEncURL()
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        return try decryptPayload(encData: data, keyString: keyString, loginOnly: true)
    }

    public static func removeLanUnsentSession(ifGeneration generation: Int) {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        guard generation == lanUnsentGeneration else { return }
        try? FileManager.default.removeItem(at: lanUnsentSessionEncURL())
    }

    /// Decifra la copia locale in sospeso. `nil` se il file non c’è.
    public static func loadPendingLightSessionDB(keyString: String) throws -> [String: Any]? {
        localInstanceMutex.lock()
        let data: Data?
        do {
            let pending = pendingLightSessionEncURL()
            if FileManager.default.fileExists(atPath: pending.path) {
                data = try Data(contentsOf: pending)
            } else {
                data = nil
            }
            localInstanceMutex.unlock()
        } catch {
            localInstanceMutex.unlock()
            throw error
        }
        guard let data else { return nil }
        return try decryptPayload(encData: data, keyString: keyString, loginOnly: true)
    }

    /// La copia locale va usata solo se il file sul telefono è più recente del `*_light.enc`.
    /// Il giorno scritto in ``light_sidecar_generated_at`` resta quello dell’ultimo salvataggio desktop
    /// e non dice se l’utente ha poi inserito registrazioni: si guarda la data del file locale.
    /// Una copia più vecchia del file in cartella non viene riapplicata.
    public static func pendingLightSessionShouldReplaceCloud(
        cloudDB: [String: Any],
        pendingDB: [String: Any],
        cloudURL: URL
    ) -> Bool {
        _ = cloudDB
        _ = pendingDB
        guard let pendingMtime = fileFingerprint(pendingLightSessionEncURL())?.mtime,
              let cloudMtime = fileFingerprint(cloudURL)?.mtime else {
            return false
        }
        return pendingMtime.timeIntervalSince(cloudMtime) > 2
    }

    /// Sposta la copia locale superata dal file Dropbox, così gli accessi successivi non la riapplicano.
    public static func quarantineStalePendingLightSession() {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        let fm = FileManager.default
        let pending = pendingLightSessionEncURL()
        guard fm.fileExists(atPath: pending.path) else { return }
        let stale = pending.deletingLastPathComponent()
            .appendingPathComponent("pending_light_session.stale.enc", isDirectory: false)
        if fm.fileExists(atPath: stale.path) {
            try? fm.removeItem(at: stale)
        }
        try? fm.moveItem(at: pending, to: stale)
    }

    /// Generazione della copia locale. La scrittura Dropbox cancella il file solo se nel frattempo non è arrivata un’altra registrazione.
    public static func savePendingLightSession(db: [String: Any], keyURL: URL) throws -> Int {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        pendingLightGeneration += 1
        let generation = pendingLightGeneration
        let keyString = try coordinatedStringContents(of: keyURL, encoding: .utf8)
        try writeFernetEncryptedDb(db: db, encURL: pendingLightSessionEncURL(), keyString: keyString)
        return generation
    }

    public static func pendingLightGenerationNow() -> Int {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        return pendingLightGeneration
    }

    public static func removePendingLightSession(ifGeneration generation: Int) {
        localInstanceMutex.lock()
        defer { localInstanceMutex.unlock() }
        guard generation == pendingLightGeneration else { return }
        try? FileManager.default.removeItem(at: pendingLightSessionEncURL())
    }

    /// Se l’app è stata chiusa prima della scrittura Dropbox, riversa la copia locale sul ``*_light.enc``.
    public static func writePendingLightSessionIfPresent(to lightEncURL: URL) throws {
        localInstanceMutex.lock()
        let pending = pendingLightSessionEncURL()
        let generation = pendingLightGeneration
        let data: Data?
        do {
            if FileManager.default.fileExists(atPath: pending.path) {
                data = try Data(contentsOf: pending)
            } else {
                data = nil
            }
        } catch {
            localInstanceMutex.unlock()
            throw error
        }
        localInstanceMutex.unlock()
        guard let data else { return }
        try assertSafeToSave(lightEncURL)
        try writeDataPreservingCloudIdentity(data, to: lightEncURL)
        removePendingLightSession(ifGeneration: generation)
    }

    /// Scrive un database cifrato (stesso formato del desktop). Usato da Conti Light solo per ``*_light.enc``.
    public static func saveEncryptedDbToDisk(db: [String: Any], encURL: URL, keyString: String) throws {
        try assertSafeToSave(encURL)
        try writeFernetEncryptedDb(db: db, encURL: encURL, keyString: keyString)
    }

    /**
     Allineamento opzionale in sola lettura rispetto al ``conti_utente_*.enc`` completo (se presente).

     **Non scrive** né il completo né il light: le scritture restano solo in ``persistSessionDbToEncryptedFiles``
     (solo light). Il merge nel completo è compito del desktop all’avvio.
     */
    public static func syncDualEncAtStartup(
        lightDb: [String: Any],
        lightEncURL: URL,
        keyURL: URL,
        email: String,
        password: String
    ) throws -> (sessionLight: [String: Any], mergedRows: Int, note: String) {
        let em = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let fullURL = perUserEncURL(primaryEnc: lightEncURL, email: em)
        guard FileManager.default.fileExists(atPath: fullURL.path) else {
            return (lightDb, 0, "Nessun file completo \(fullURL.lastPathComponent); uso solo il light.")
        }
        _ = waitForPathsStableIfDropbox([keyURL, fullURL, lightEncURL])
        let fullDb = try loadEncryptedDBFull(encURL: fullURL, keyURL: keyURL)
        guard tryLogin(db: fullDb, email: em, password: password) != nil else {
            return (lightDb, 0, "File completo presente ma accesso non riuscito; uso solo il light.")
        }
        // Sola lettura: nessuna riscrittura Dropbox da questo percorso.
        let alignedLight = try buildLightDatabaseForExport(from: fullDb)
        return (alignedLight, 0, "Database completo presente: nessuna scrittura all’avvio (il merge è sul desktop).")
    }

    /// Solo dal blocco ``light_saldi`` scritto dal desktop sul DB completo. Nessun ricalcolo dai movimenti nel file light.
    public static func saldiDueForme(db: [String: Any], todayIso: String) -> [ContiSaldRiga] {
        _ = todayIso
        return saldiRigheFromLightSaldiJson(db: db) ?? []
    }

    private static func saldiRigheFromLightSaldiJson(db: [String: Any]) -> [ContiSaldRiga]? {
        guard let block = dictionaryFromAnyRoot(db["light_saldi"]) else { return nil }
        let rows = coerceToArrayOfStringKeyedDicts(block["rows"])
        guard !rows.isEmpty else { return nil }
        return rows.enumerated().map { i, r in
            let code = stringFromJSON(r["account_code"])
            let name = stringFromJSON(r["account_name"])
            let abs = parseLooseDecimal(stringFromJSON(r["saldo_assoluto"])) ?? .zero
            let alla = parseLooseDecimal(stringFromJSON(r["saldo_alla_data"]))
                ?? parseLooseDecimal(stringFromJSON(r["saldo_oggi"]))
                ?? .zero
            let isCc = boolFromJSON(r["credit_card"])
            let sf = parseLooseDecimal(stringFromJSON(r["spese_future"])) ?? (abs - alla)
            let scc = parseLooseDecimal(stringFromJSON(r["impegni_carte"]))
                ?? parseLooseDecimal(stringFromJSON(r["spese_cc"]))
                ?? .zero
            let disp = parseLooseDecimal(stringFromJSON(r["disponibilita_assoluta"]))
                ?? parseLooseDecimal(stringFromJSON(r["disponibilita"]))
                ?? (isCc ? .zero : (abs + scc))
            let id = code.isEmpty ? "acc-\(i)" : "acc-\(code)"
            return ContiSaldRiga(
                id: id,
                accountName: name,
                saldoAssoluto: abs,
                saldoOggi: alla,
                isCreditCard: isCc,
                speseFuture: sf,
                speseCC: scc,
                disponibilita: disp
            )
        }
    }

    private static func decimalStringForLightJson(_ value: Decimal) -> String {
        NSDecimalNumber(decimal: value).stringValue
    }

    private static func categoryCodeInt(_ r: [String: Any]) -> Int? {
        let raw = stringFromJSON(r["category_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }) else { return nil }
        return Int(raw)
    }

    /// Solo legacy (import): categoria codice 0. Non è prevista per l’uso corrente — valorizzare un conto con una girata conto/conto.
    private static func isDotazioneRecord(_ r: [String: Any]) -> Bool {
        categoryCodeInt(r) == 0
    }

    private static func isGirocontoRecord(_ r: [String: Any]) -> Bool {
        if categoryCodeInt(r) == 1 { return true }
        let cat = stringFromJSON(r["category_name"]).uppercased()
        return cat.contains("GIRATA.CONTO/CONTO") || cat.contains("GIRATA CONTO/CONTO")
    }

    /// Come `category_display_name` in `main_app.py` (nome piano senza prefisso segno categoria).
    public static func categoryPlanDisplayName(_ raw: String) -> String {
        let base = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c0 = base.first else { return "" }
        if "+-=".contains(c0) {
            return String(base.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return base
    }

    /// Chiave di confronto allineata a ``_norm_cat`` in ``main_app.py`` (ordinamento categorie immissione).
    public static func normalizedCategorySortKey(_ displayName: String) -> String {
        let low = displayName.lowercased().replacingOccurrences(of: ".", with: " ")
        return low.replacingOccurrences(of: "/", with: " / ")
            .split { $0.isWhitespace }.map(String.init).joined(separator: " ")
    }

    /// Residuo ancora da scaricare, con le stesse regole del Mac.
    public static func virtualeOpenResidual(from db: [String: Any]) -> Decimal {
        var records: [[String: Any]] = []
        let years = db["years"] as? [[String: Any]] ?? []
        for yd in years {
            records.append(contentsOf: coerceToArrayOfStringKeyedDicts(yd["records"]))
        }
        records.sort { virtualeRecordSortKey($0) < virtualeRecordSortKey($1) }
        var residual = Decimal.zero
        for rec in records {
            if boolFromJSON(rec["is_cancelled"]) { continue }
            let src = virtualeSide(rec, which: "primary")
            let dst = virtualeSide(rec, which: "secondary")
            if boolFromJSON(rec["is_virtuale_discharge"]) {
                if residual != 0 {
                    let item = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
                    residual = virtualeApplyDischarge(residual, item: item)
                }
                continue
            }
            if residual == 0, isGirocontoRecord(rec), src != dst {
                let amount = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
                residual = src ? virtualeQuantize(amount) : virtualeQuantize(virtualeAbs(amount))
            }
        }
        return virtualeQuantize(residual)
    }

    /// Se lo scarico finale ha il segno sbagliato, lo inverte così azzera il residuo.
    public static func virtualeCorrectClosingAmount(residual: Decimal, item: Decimal) -> Decimal {
        let r = virtualeQuantize(residual)
        let a = virtualeQuantize(item)
        if r == 0 || a == 0 { return a }
        if virtualeAbs(a) != virtualeAbs(r) { return a }
        if virtualeApplyDischarge(r, item: a) == 0 { return a }
        let flipped = virtualeQuantize(-a)
        if virtualeApplyDischarge(r, item: flipped) == 0 { return flipped }
        return a
    }

    private static func virtualeRecordSortKey(_ rec: [String: Any]) -> (Int, Int, String, String, Int) {
        let folder = stringFromJSON(rec["source_folder"])
        let rank = folder == "APP" ? 1 : 0
        return (
            intFromJSON(rec["year"]),
            rank,
            rank == 0 ? folder : "",
            rank == 0 ? stringFromJSON(rec["source_file"]) : "",
            intFromJSON(rec["source_index"])
        )
    }

    private static func virtualeSide(_ rec: [String: Any], which: String) -> Bool {
        let name = stringFromJSON(rec["account_\(which)_name"]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let code = stringFromJSON(rec["account_\(which)_code"]).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        return name == "VIRTUALE" || code == "VIRTUALE"
    }

    private static func virtualeQuantize(_ value: Decimal) -> Decimal {
        var input = value
        var result = Decimal()
        NSDecimalRound(&result, &input, 2, .plain)
        return result
    }

    private static func virtualeAbs(_ value: Decimal) -> Decimal {
        value < 0 ? -value : value
    }

    private static func virtualeApplyDischarge(_ residual: Decimal, item: Decimal) -> Decimal {
        let r = virtualeQuantize(residual)
        let a = virtualeQuantize(item)
        if r > 0 {
            return virtualeQuantize(max(Decimal.zero, r - virtualeAbs(a)))
        }
        if r < 0 {
            let next = virtualeQuantize(r + a)
            return next > 0 ? Decimal.zero : next
        }
        return Decimal.zero
    }

    /// True se la categoria (nome piano già «display») è «Girata conto/conto», come sul desktop.
    public static func isGirataContoContoDisplayName(_ displayName: String) -> Bool {
        let nn = normalizedCategorySortKey(displayName)
        return nn.contains("girata conto / conto") || nn.contains("girata conto conto")
    }

    /// Come `is_hidden_dotazione_category_name` in `main_app.py`: mai mostrare «dotazione iniziale».
    public static func isHiddenDotazioneCategoryName(_ raw: String) -> Bool {
        let d = categoryPlanDisplayName(raw).lowercased()
        let n = d.replacingOccurrences(of: ".", with: " ")
        return n.contains("dotazione")
    }

    /// `gg/mm/aaaa` da prefisso `yyyy-MM-dd` (o stringa già corta).
    public static func italianDateDisplayFromIso(_ iso: String) -> String {
        let head = String(iso.prefix(10))
        return italianDateDisplay(fromIsoDate: head)
    }

    /// Accetta `gg/mm/aaaa` o `yyyy-MM-dd` → `yyyy-MM-dd`.
    public static func parseItalianOrIsoDateToIso(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { return nil }
        if t.contains("-") {
            let parts = t.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count >= 3, parts[0].count == 4,
                  let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]),
                  (1 ... 12).contains(m), (1 ... 31).contains(d)
            else { return nil }
            return String(format: "%04d-%02d-%02d", y, m, d)
        }
        let parts = t.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let d = Int(parts[0]), let m = Int(parts[1]), let y = Int(parts[2]),
              (1 ... 12).contains(m), (1 ... 31).contains(d)
        else { return nil }
        return String(format: "%04d-%02d-%02d", y, m, d)
    }

    /// Categorie e conti dell’**ultimo anno** nel DB (es. form «Nuove registrazioni»). Esclude categoria codice `0`.
    public static func immissionePickLists(from db: [String: Any]) -> (categorie: [ContiImmissioneCategoria], conti: [ContiImmissioneConto])? {
        guard let years = db["years"] as? [[String: Any]], !years.isEmpty else { return nil }
        let yearInts = years.compactMap { intFromJSON($0["year"]) }
        guard let yMax = yearInts.max(),
              let yd = years.first(where: { intFromJSON($0["year"]) == yMax })
        else { return nil }

        let cats = yd["categories"] as? [[String: Any]] ?? []
        let accs = yd["accounts"] as? [[String: Any]] ?? []

        var categorie: [ContiImmissioneCategoria] = []
        for (i, c) in cats.enumerated() {
            let codeRaw = stringFromJSON(c["code"])
            let code = codeRaw.isEmpty ? "\(i)" : codeRaw
            if code == "0" { continue }
            let rawName = stringFromJSON(c["name"])
            if Self.isHiddenDotazioneCategoryName(rawName) { continue }
            let n1 = stringFromJSON(c["note"])
            let n2 = stringFromJSON(c["category_note"])
            let noteRaw = n1.isEmpty ? n2 : n1
            let noteTrim = noteRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            let planNote = noteTrim.isEmpty ? "-" : noteTrim
            categorie.append(
                ContiImmissioneCategoria(
                    code: code,
                    displayName: categoryPlanDisplayName(rawName),
                    storageName: rawName,
                    planNote: planNote
                )
            )
        }

        /// Come ``_cat_rank`` in ``main_app.py``: Consumi ordinari e Girata conto/conto in testa, poi alfabetico.
        func catRank(_ name: String) -> Int {
            let nn = Self.normalizedCategorySortKey(name)
            if nn.contains("consumi ordinari") { return 0 }
            if Self.isGirataContoContoDisplayName(name) { return 1 }
            return 2
        }
        categorie.sort { a, b in
            let ra = catRank(a.displayName), rb = catRank(b.displayName)
            if ra != rb { return ra < rb }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }

        func accountNameForCode(_ refCode: String) -> String {
            let rc = refCode.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rc.isEmpty else { return "" }
            for a in accs {
                let c = stringFromJSON(a["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
                if c == rc { return stringFromJSON(a["name"]).trimmingCharacters(in: .whitespacesAndNewlines) }
                if c.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
                   rc.unicodeScalars.allSatisfy({ CharacterSet.decimalDigits.contains($0) }),
                   let ic = Int(c), let ir = Int(rc), ic == ir {
                    return stringFromJSON(a["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return ""
        }

        var conti: [ContiImmissioneConto] = []
        for (i, a) in accs.enumerated() {
            let codeRaw = stringFromJSON(a["code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let code = codeRaw.isEmpty ? String(i + 1) : codeRaw
            let name = stringFromJSON(a["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let isCc = boolFromJSON(a["credit_card"])
            let refCode = stringFromJSON(a["credit_card_reference_code"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let refName = isCc ? accountNameForCode(refCode) : ""
            conti.append(
                ContiImmissioneConto(code: code, name: name, isCreditCard: isCc, referenceAccountName: refName)
            )
        }
        conti.sort { a, b in
            if a.name.lowercased() == "cassa" { return true }
            if b.name.lowercased() == "cassa" { return false }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        let hasVirtuale = conti.contains {
            $0.name.localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
                || $0.code.localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
        }
        if !hasVirtuale {
            conti.append(
                ContiImmissioneConto(code: "VIRTUALE", name: "VIRTUALE", isCreditCard: false, referenceAccountName: "")
            )
        }

        return (categorie, conti)
    }

    /// Euro italiano con esattamente 2 decimali (es. `-1.234,56`).
    public static func formatEuroTwoDecimals(_ value: Decimal) -> String {
        let n = NSDecimalNumber(decimal: value)
        let f = NumberFormatter()
        f.locale = Locale(identifier: "it_IT")
        f.numberStyle = .decimal
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f.string(from: n) ?? "\(value)"
    }

    private static func italianDateDisplay(fromIsoDate iso: String) -> String {
        let parts = iso.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count >= 3,
              parts[0].count == 4,
              let y = Int(parts[0]),
              let m = Int(parts[1]),
              let d = Int(parts[2])
        else { return iso }
        return String(format: "%02d/%02d/%04d", d, m, y)
    }

    /// Come `category_display_name` in `main_app.py`: toglie prefissi `+`, `-`, `=` (e spazi iniziali).
    private static func stripLeadingSignAndSpace(_ s: String) -> String {
        var t = s
        while let c = t.first {
            if c.isWhitespace || c == "+" || c == "-" || c == "−" || c == "=" { t.removeFirst() } else { break }
        }
        return t
    }

    /// Interpreta stringhe tipo `1234.567` (Python), `1.234,56` / `-12,50` (IT).
    private static func parseLooseDecimal(_ raw: String) -> Decimal? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        var s = trimmed
        var negative = false
        if s.first == "−" || s.first == "-" {
            negative = true
            s.removeFirst()
        }
        s = s.replacingOccurrences(of: " ", with: "")
        s = s.replacingOccurrences(of: "−", with: "-")
        let hasComma = s.contains(",")
        let hasDot = s.contains(".")
        if hasComma, hasDot {
            if let li = s.lastIndex(of: ","), let lj = s.lastIndex(of: ".") {
                if li > lj {
                    s = s.replacingOccurrences(of: ".", with: "")
                    s = s.replacingOccurrences(of: ",", with: ".")
                } else {
                    s = s.replacingOccurrences(of: ",", with: "")
                }
            }
        } else if hasComma {
            s = s.replacingOccurrences(of: ".", with: "")
            s = s.replacingOccurrences(of: ",", with: ".")
        }
        guard let d = Decimal(string: s, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return negative ? -d : d
    }

    private static func stringFromJSON(_ v: Any?) -> String {
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return ""
    }

    private static func intFromJSON(_ v: Any?) -> Int {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        if let s = v as? String, let i = Int(s) { return i }
        return 0
    }

    private static func boolFromJSON(_ v: Any?) -> Bool {
        if let b = v as? Bool { return b }
        if let n = v as? NSNumber { return n.boolValue }
        return false
    }

    // MARK: - Registrazioni periodiche (allineato a ``periodiche.py`` / avvio ``main_app.py``)

    private static let periodicCadenceIds: Set<String> = [
        "daily", "weekly", "monthly", "bimonthly", "quarterly", "quadrimestral", "semiannual", "annual",
    ]

    /// Come ``ensure_periodic_registrations``.
    public static func ensurePeriodicRegistrationsInDb(_ db: inout [String: Any]) {
        if let arr = db["periodic_registrations"] as? [[String: Any]] {
            var out: [[String: Any]] = []
            for var r in arr {
                if stringFromJSON(r["cadence"]) == "biweekly" {
                    r["cadence"] = "weekly"
                }
                out.append(r)
            }
            db["periodic_registrations"] = out
            return
        }
        if let anyArr = db["periodic_registrations"] as? [Any] {
            let coerced = anyArr.compactMap { $0 as? [String: Any] }
            db["periodic_registrations"] = coerced
            ensurePeriodicRegistrationsInDb(&db)
            return
        }
        db["periodic_registrations"] = [] as [[String: Any]]
    }

    private static func periodicCalendar() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }

    private static func periodicStartOfDay(_ d: Date) -> Date {
        periodicCalendar().startOfDay(for: d)
    }

    private static func periodicParseIsoDate(_ s: String?) -> Date? {
        let t = (s ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count >= 10 else { return nil }
        return dateFromIsoCalendarLocal(String(t.prefix(10)))
    }

    private static func periodicAdvanceByCadence(from start: Date, cadence: String) -> Date? {
        let cal = periodicCalendar()
        let d0 = periodicStartOfDay(start)
        switch cadence {
        case "daily":
            return cal.date(byAdding: .day, value: 1, to: d0)
        case "weekly":
            return cal.date(byAdding: .day, value: 7, to: d0)
        case "monthly":
            return cal.date(byAdding: .month, value: 1, to: d0)
        case "bimonthly":
            return cal.date(byAdding: .month, value: 2, to: d0)
        case "quarterly":
            return cal.date(byAdding: .month, value: 3, to: d0)
        case "quadrimestral":
            return cal.date(byAdding: .month, value: 4, to: d0)
        case "semiannual":
            return cal.date(byAdding: .month, value: 6, to: d0)
        case "annual":
            return cal.date(byAdding: .month, value: 12, to: d0)
        default:
            return cal.date(byAdding: .day, value: 1, to: d0)
        }
    }

    /// Come ``rule.get("active", True)`` in Python: assenza del campo = attiva.
    private static func periodicRuleIsActive(_ rule: [String: Any]) -> Bool {
        if rule["active"] == nil { return true }
        return boolFromJSON(rule["active"])
    }

    private static func periodicNextDueDate(rule: [String: Any]) -> Date? {
        if !periodicRuleIsActive(rule) { return nil }
        let cad = stringFromJSON(rule["cadence"]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard periodicCadenceIds.contains(cad) else { return nil }
        guard let anchor = periodicParseIsoDate(rule["start_anchor_iso"] as? String) else { return nil }
        let lastM = periodicParseIsoDate(rule["last_materialized_iso"] as? String)
        let next: Date
        if lastM == nil {
            next = periodicStartOfDay(anchor)
        } else {
            guard let adv = periodicAdvanceByCadence(from: lastM!, cadence: cad) else { return nil }
            next = periodicStartOfDay(adv)
        }
        return next
    }

    private static func periodicCountAllRecords(_ db: [String: Any]) -> Int {
        guard let years = db["years"] as? [[String: Any]] else { return 0 }
        return years.reduce(0) { acc, y in
            acc + coerceToArrayOfStringKeyedDicts(y["records"]).count
        }
    }

    private static func periodicMaxSourceIndexForYear(_ db: [String: Any], year: Int) -> Int {
        guard let years = db["years"] as? [[String: Any]],
              let yd = years.first(where: { intFromJSON($0["year"]) == year })
        else { return 0 }
        return coerceToArrayOfStringKeyedDicts(yd["records"]).map { intFromJSON($0["source_index"]) }.max() ?? 0
    }

    private static func periodicSanitizeLine(_ s: String, maxLen: Int?) -> String {
        var o = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if let m = maxLen, o.count > m { o = String(o.prefix(m)) }
        return o
    }

    private static func periodicAutoNoteSuffix(cadence: String, year: Int, movementDateIso: String) -> String? {
        let c = cadence
        let head = String(movementDateIso.prefix(10))
        guard head.count >= 7, let mo = Int(head.dropFirst(5).prefix(2)) else { return nil }
        if ["monthly", "bimonthly", "quarterly"].contains(c) {
            return String(format: "%04d/%02d", year, mo)
        }
        if c == "annual" { return String(format: "%04d", year) }
        return nil
    }

    private static func periodicBuildRecord(
        db: inout [String: Any],
        rule: [String: Any],
        movementDateIso: String,
        registrationNumber: Int
    ) throws -> [String: Any] {
        let tpl = dictionaryFromAnyRoot(rule["template"]) ?? [:]
        let y = Int(String(movementDateIso.prefix(4))) ?? 0
        let si = periodicMaxSourceIndexForYear(db, year: y) + 1
        let rid = stringFromJSON(rule["id"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let ridOut = rid.isEmpty ? UUID().uuidString : rid
        let legacyKey = "APP:periodic:\(ridOut):\(String(movementDateIso.prefix(10))):\(si)"
        let giro = boolFromJSON(tpl["is_giroconto"])
        let acc2Code = giro ? stringFromJSON(tpl["account_secondary_code"]) : ""
        let acc2Name = giro ? stringFromJSON(tpl["account_secondary_name"]) : ""
        let acc2Flags = stringFromJSON(tpl["account_secondary_flags"])
        var chq = periodicSanitizeLine(stringFromJSON(tpl["cheque"]), maxLen: maxChequeLen)
        if chq.isEmpty { chq = "-" }
        var note = periodicSanitizeLine(stringFromJSON(tpl["note"]), maxLen: maxRecordNoteLen)
        if note.isEmpty { note = "-" }
        let cad = stringFromJSON(rule["cadence"])
        if let sfx = periodicAutoNoteSuffix(cadence: cad, year: y, movementDateIso: movementDateIso) {
            let base = note.trimmingCharacters(in: .whitespacesAndNewlines)
            if base.isEmpty || base == "-" {
                note = sfx
            } else {
                let merged = "\(base) \(sfx)"
                note = periodicSanitizeLine(merged, maxLen: maxRecordNoteLen)
                if note.isEmpty { note = sfx }
            }
        }
        let amtRaw = stringFromJSON(tpl["amount_eur"])
        let amtDec = parseLooseDecimal(amtRaw.replacingOccurrences(of: ",", with: ".")) ?? .zero
        let amtStr = formatMoneyForDb(amtDec)
        let apw = stringFromJSON(tpl["account_primary_with_flags"])
        let apc = stringFromJSON(tpl["account_primary_code"])
        let acc2wf: String
        if !acc2Code.isEmpty, !acc2Flags.isEmpty {
            acc2wf = acc2Code + acc2Flags
        } else {
            acc2wf = acc2Code
        }
        return [
            "year": y,
            "source_folder": "APP",
            "source_file": "periodic",
            "source_index": si,
            "legacy_registration_number": si,
            "legacy_registration_key": legacyKey,
            "registration_number": registrationNumber,
            "periodic_rule_id": ridOut,
            "date_iso": String(movementDateIso.prefix(10)),
            "category_code": stringFromJSON(tpl["category_code"]),
            "category_name": stringFromJSON(tpl["category_name"]),
            "category_note": stringFromJSON(tpl["category_note"]),
            "account_primary_code": stringFromJSON(tpl["account_primary_code"]),
            "account_primary_flags": stringFromJSON(tpl["account_primary_flags"]),
            "account_primary_with_flags": apw.isEmpty ? apc : apw,
            "account_primary_name": stringFromJSON(tpl["account_primary_name"]),
            "account_secondary_code": acc2Code,
            "account_secondary_flags": acc2Flags,
            "account_secondary_with_flags": acc2wf,
            "account_secondary_name": acc2Name,
            "amount_eur": amtStr,
            "amount_lire_original": NSNull(),
            "note": note,
            "cheque": chq,
            "raw_flags": "",
            "is_cancelled": false,
            "source_currency": "E",
            "display_currency": "E",
            "display_amount": amtStr,
            "raw_record": "",
        ]
    }

    private static func periodicMaterializeOneOccurrence(
        db: inout [String: Any],
        rule: inout [String: Any],
        today: Date
    ) throws -> [String: Any]? {
        ensurePeriodicRegistrationsInDb(&db)
        if !periodicRuleIsActive(rule) { return nil }
        guard let nd = periodicNextDueDate(rule: rule) else { return nil }
        let todayStart = periodicStartOfDay(today)
        if nd > todayStart { return nil }
        let iso = isoDateStringFromDateLocal(nd)
        let regN = periodicCountAllRecords(db) + 1
        let rec = try periodicBuildRecord(db: &db, rule: rule, movementDateIso: iso, registrationNumber: regN)
        let yRec = intFromJSON(rec["year"])
        _ = try ensureYearBucketForMerge(db: &db, targetYear: yRec)
        guard var allYears = db["years"] as? [[String: Any]],
              let yi = allYears.firstIndex(where: { intFromJSON($0["year"]) == yRec })
        else { throw ContiDBError.invalidJSON }
        var yb = allYears[yi]
        var recs = coerceToArrayOfStringKeyedDicts(yb["records"])
        recs.append(rec)
        yb["records"] = recs
        allYears[yi] = yb
        db["years"] = allYears
        rule["last_materialized_iso"] = iso
        return rec
    }

    /// Come ``periodiche.materialize_all_due``: crea tutte le occorrenze in arretrato (max 2000), aggiorna le regole in ``db``.
    public static func materializeAllPeriodicDue(db: inout [String: Any], today: Date) throws -> (count: Int, created: [[String: Any]]) {
        ensurePeriodicRegistrationsInDb(&db)
        guard var rules = db["periodic_registrations"] as? [[String: Any]], !rules.isEmpty else {
            return (0, [])
        }
        var created: [[String: Any]] = []
        let maxTotal = 2000
        while created.count < maxTotal {
            var progressed = false
            for i in 0 ..< rules.count {
                var rule = rules[i]
                if let newRec = try periodicMaterializeOneOccurrence(db: &db, rule: &rule, today: today) {
                    created.append(newRec)
                    rules[i] = rule
                    db["periodic_registrations"] = rules
                    progressed = true
                }
            }
            if !progressed { break }
        }
        return (created.count, created)
    }

    /// Testo dettaglio singola registrazione (come ``_periodic_created_record_detail_message`` in ``main_app.py``).
    public static func periodicCreatedRecordDetailMessage(_ rec: [String: Any]) -> String {
        let amtDec = parseLooseDecimal(stringFromJSON(rec["amount_eur"])) ?? .zero
        let amt = formatEuroTwoDecimals(amtDec) + " €"
        let cat = stringFromJSON(rec["category_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let catOut = cat.isEmpty ? "—" : cat
        let conto: String
        if isGirocontoRecord(rec) {
            let a1 = stringFromJSON(rec["account_primary_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            let a2 = stringFromJSON(rec["account_secondary_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            conto = "Dal conto: \(a1.isEmpty ? "—" : a1)\nAl conto:   \(a2.isEmpty ? "—" : a2)"
        } else {
            let a1 = stringFromJSON(rec["account_primary_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            conto = "Conto: \(a1.isEmpty ? "—" : a1)"
        }
        let notaRaw = stringFromJSON(rec["note"]).trimmingCharacters(in: .whitespacesAndNewlines)
        let nota = notaRaw.isEmpty ? "—" : notaRaw
        let regN = intFromJSON(rec["registration_number"])
        let head = regN > 0 ? "Reg. n. \(regN)\n\n" : ""
        return "\(head)Importo: \(amt)\nCategoria: \(catOut)\n\(conto)\nNota: \(nota)"
    }

    /// Riepilogo + dettagli per un solo alert (equivalente alla sequenza di ``showinfo`` sul desktop).
    public static func periodicStartupUserMessage(created: [[String: Any]]) -> String {
        let n = created.count
        guard n > 0 else { return "" }
        var parts: [String] = [
            "Sono state create \(n) registrazioni da scadenze periodiche in sospeso.",
            "",
        ]
        for rec in created {
            parts.append("— Registrazione periodica creata —")
            parts.append(periodicCreatedRecordDetailMessage(rec))
            parts.append("")
        }
        return parts.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private extension String {
    func constantTimeEqualsString(_ other: String) -> Bool {
        let a = Array(self.utf8)
        let b = Array(other.utf8)
        guard a.count == b.count else { return false }
        var d: UInt8 = 0
        for i in a.indices { d |= a[i] ^ b[i] }
        return d == 0
    }
}
