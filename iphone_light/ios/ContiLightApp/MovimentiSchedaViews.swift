import SwiftUI
import UIKit

/// Destinazioni push da Movimenti (stile schede desktop, non sheet modali).
enum MovimentiSchedaRoute: Hashable {
    case saldi
    case nuoviDati
    case modifica(legacyKey: String)
}

// MARK: - Filtri: lista con tap immediato (evita Picker «a tendina» lento in Form)

struct MovimentiFilterStringPickView: View {
    let title: String
    let noneLabel: String
    let choices: [String]
    @Binding var selection: String
    /// Se valorizzato, viene chiamato al posto di `dismiss()` (es. `pop` nello stack filtri).
    var afterSelect: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    /// Init esplicito: con `@Environment` l’inizializzatore sintetizzato può omettere `afterSelect` e dare «Extra argument» a compile time.
    init(
        title: String,
        noneLabel: String,
        choices: [String],
        selection: Binding<String>,
        afterSelect: (() -> Void)? = nil
    ) {
        self.title = title
        self.noneLabel = noneLabel
        self.choices = choices
        self._selection = selection
        self.afterSelect = afterSelect
    }

    var body: some View {
        ContiLightUIKitStringPickRepresentable(
            title: title,
            noneLabel: noneLabel,
            choices: choices,
            selection: $selection,
            afterSelect: afterSelect ?? { dismiss() }
        )
    }
}

// MARK: - Saldi

struct ContiLightSaldiSchedaView: View {
    /// `NSDictionary` dal login o dizionario Swift: il core normalizza i tipi annidati.
    let sessionDb: Any?

    private var rows: [ContiSaldRiga] {
        ContiDatabase.saldiDueForme(sessionDb: sessionDb, todayIso: ContiDatabase.todayIsoLocal())
    }

    /// Totali «non carta» come nel footer desktop (se presenti nel JSON light).
    private var totalsNonCc: ContiDatabase.LightSaldiTotalsNonCc? {
        ContiDatabase.lightSaldiTotalsNonCc(sessionDb: sessionDb)
    }

    private var saldiIntroText: String {
        if let meta = ContiDatabase.lightSaldiSnapshotMeta(sessionDb: sessionDb) {
            return """
            Stessi importi della pagina Saldi del desktop (incluse colonne legate alle carte di credito). \
            Nessuna funzione di verifica su iPhone. \
            Riferimento \(meta.dateIso), anno piano \(meta.yearBasis). \
            Dopo immissioni su iOS, al salvataggio si aggiornano in locale; salva sul desktop per rigenerare il light.
            """
        }
        return "Dati mancanti: nel file non c’è il blocco «light_saldi». Rigenera il file *_light.enc dal desktop (salvataggio app desktop)."
    }

    private var sommaAssoluti: Decimal {
        if let t = totalsNonCc { return t.abs }
        return rows.filter { !$0.isCreditCard }.reduce(Decimal.zero) { $0 + $1.saldoAssoluto }
    }

    private var sommaAllaData: Decimal {
        if let t = totalsNonCc { return t.dispOggi }
        return rows.filter { !$0.isCreditCard }.reduce(Decimal.zero) { $0 + $1.saldoOggi }
    }

    private var sommaImpegniFuturi: Decimal {
        if let t = totalsNonCc { return t.sf }
        return rows.filter { !$0.isCreditCard }.reduce(Decimal.zero) { $0 + $1.speseFuture }
    }

    private var sommaImpegniCarte: Decimal {
        if let t = totalsNonCc { return t.scc }
        return rows.filter { !$0.isCreditCard }.reduce(Decimal.zero) { $0 + $1.speseCC }
    }

    private var sommaDisponibilitaAssoluta: Decimal {
        if let t = totalsNonCc { return t.disp }
        return rows.filter { !$0.isCreditCard }.reduce(Decimal.zero) { $0 + $1.disponibilita }
    }

    var body: some View {
        List {
            Section {
                Text(saldiIntroText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if rows.isEmpty {
                Section {
                    ContentUnavailableView(
                        sessionDb == nil ? "Sessione assente" : "Dati mancanti",
                        systemImage: "exclamationmark.triangle",
                        description: Text(
                            sessionDb == nil
                                ? "Sessione dati assente. Esci e accedi di nuovo."
                                : ContiDatabase.lightSaldiSnapshotMeta(sessionDb: sessionDb) == nil
                                    ? "Il file light non contiene «light_saldi» (saldi calcolati sul database completo). Salva sul desktop per rigenerare il file *_light.enc nella cartella dati."
                                    : "Lo snapshot «light_saldi» non ha righe valide. Rigenera il file light dal desktop."
                        )
                    )
                    .frame(minHeight: 120)
                }
            } else {
                Section("Totali (conti non carta)") {
                    HStack {
                        Text("Somma saldi assoluti")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ContiDatabase.formatEuroTwoDecimals(sommaAssoluti))
                            .monospacedDigit()
                            .foregroundStyle(amountColor(sommaAssoluti))
                    }
                    .font(.subheadline.weight(.medium))
                    HStack {
                        Text("Di cui, impegni futuri")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ContiDatabase.formatEuroTwoDecimals(sommaImpegniFuturi))
                            .monospacedDigit()
                            .foregroundStyle(amountColor(sommaImpegniFuturi))
                    }
                    .font(.subheadline.weight(.medium))
                    HStack {
                        Text("Disponibilità oggi")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ContiDatabase.formatEuroTwoDecimals(sommaAllaData))
                            .monospacedDigit()
                            .foregroundStyle(amountColor(sommaAllaData))
                    }
                    .font(.subheadline.weight(.medium))
                    HStack {
                        Text("Impegni per carte")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ContiDatabase.formatEuroTwoDecimals(sommaImpegniCarte))
                            .monospacedDigit()
                            .foregroundStyle(amountColor(sommaImpegniCarte))
                    }
                    .font(.subheadline.weight(.medium))
                    HStack {
                        Text("Disponibilità assoluta")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(ContiDatabase.formatEuroTwoDecimals(sommaDisponibilitaAssoluta))
                            .monospacedDigit()
                            .foregroundStyle(amountColor(sommaDisponibilitaAssoluta))
                    }
                    .font(.subheadline.weight(.medium))
                    Text("Le carte non entrano nei totali dei conti ordinari. Disponibilità oggi = saldi assoluti - impegni futuri; disponibilità assoluta = saldi assoluti + impegni per carte. Sulle colonne carta: —.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                Section {
                    ForEach(rows) { r in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(r.accountName)
                                    .font(.subheadline.weight(.semibold))
                                if r.isCreditCard {
                                    Text("Carta")
                                        .font(.caption2)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.blue.opacity(0.15))
                                        .clipShape(Capsule())
                                }
                            }
                            HStack {
                                Text("Assoluto")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(ContiDatabase.formatEuroTwoDecimals(r.saldoAssoluto))
                                    .monospacedDigit()
                                    .foregroundStyle(amountColor(r.saldoAssoluto))
                            }
                            .font(.subheadline)
                            HStack {
                                Text("Di cui, impegni futuri")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if r.isCreditCard {
                                    Text("—")
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text(ContiDatabase.formatEuroTwoDecimals(r.speseFuture))
                                        .monospacedDigit()
                                        .foregroundStyle(amountColor(r.speseFuture))
                                }
                            }
                            .font(.subheadline)
                            HStack {
                                Text("Disponibilità oggi")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if r.isCreditCard {
                                    Text("—")
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text(ContiDatabase.formatEuroTwoDecimals(r.saldoOggi))
                                        .monospacedDigit()
                                        .foregroundStyle(amountColor(r.saldoOggi))
                                }
                            }
                            .font(.subheadline)
                            HStack {
                                Text("Impegni per carte")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if r.isCreditCard {
                                    Text("—")
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text(ContiDatabase.formatEuroTwoDecimals(r.speseCC))
                                        .monospacedDigit()
                                        .foregroundStyle(amountColor(r.speseCC))
                                }
                            }
                            .font(.subheadline)
                            HStack {
                                Text("Disponibilità assoluta")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if r.isCreditCard {
                                    Text("—")
                                        .foregroundStyle(.tertiary)
                                } else {
                                    Text(ContiDatabase.formatEuroTwoDecimals(r.disponibilita))
                                        .monospacedDigit()
                                        .foregroundStyle(amountColor(r.disponibilita))
                                }
                            }
                            .font(.subheadline)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
        }
        .navigationTitle("Saldi")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func amountColor(_ value: Decimal) -> Color {
        if value < .zero { return Color.red }
        if value > .zero { return Color.green }
        return Color.secondary
    }
}

// MARK: - Nuove registrazioni (layout tipo desktop; senza memoria/saldo cassa, v. LIGHT_UI_SPEC)

private struct ImmissioneCodePickView: View {
    let title: String
    let rows: [(code: String, label: String, subtitle: String?)]
    let includeNone: Bool
    let noneLabel: String
    @Binding var selectedCode: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ContiLightUIKitCodePickRepresentable(
            title: title,
            rowItems: rows,
            includeNone: includeNone,
            noneLabel: noneLabel,
            selectedCode: $selectedCode,
            afterSelect: { dismiss() }
        )
    }
}

// MARK: - Campo importo € (decimal pad + logica allineata al desktop: segno, virgola, 2 decimali, formattazione in uscita)

private struct ContiLightEuroAmountField: UIViewRepresentable {
    @Binding var text: String
    var girataSelected: Bool
    var onRequestAdvance: () -> Void

    func makeUIView(context: Context) -> UITextField {
        let t = UITextField()
        t.placeholder = "0,00"
        t.keyboardType = .decimalPad
        t.textAlignment = .right
        t.autocorrectionType = .no
        t.spellCheckingType = .no
        t.font = UIFont.preferredFont(forTextStyle: .body)
        t.delegate = context.coordinator
        t.addTarget(context.coordinator, action: #selector(Coordinator.editingChanged(_:)), for: .editingChanged)
        t.text = text
        return t
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func updateUIView(_ uiView: UITextField, context: Context) {
        context.coordinator.parent = self
        guard uiView.text != text else { return }
        uiView.text = text
        if uiView.isFirstResponder {
            let b = uiView.beginningOfDocument
            if let e = uiView.position(from: b, offset: (text as NSString).length) {
                uiView.selectedTextRange = uiView.textRange(from: e, to: e)
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: ContiLightEuroAmountField

        init(_ parent: ContiLightEuroAmountField) {
            self.parent = parent
        }

        private static let unicodeMinus = Character("\u{2212}")

        private func isLeadingSign(_ c: Character) -> Bool {
            c == "+" || c == "-" || c == Self.unicodeMinus
        }

        /// Cursore subito dopo il segno iniziale (stesso criterio offset UTF-16 usato da UITextField).
        private func placeCaretAfterLeadingSign(_ textField: UITextField) {
            let t = textField.text ?? ""
            guard let f = t.first, isLeadingSign(f) else { return }
            let b = textField.beginningOfDocument
            let u16 = (String(f) as NSString).length
            if let p = textField.position(from: b, offset: u16) {
                textField.selectedTextRange = textField.textRange(from: p, to: p)
            }
        }

        /// Al focus: se c’è solo il segno, cursore subito dopo; altrimenti selezione del solo importo (senza segno) per correggere.
        private func selectAmountBodyExcludingSign(_ textField: UITextField) {
            var t = textField.text ?? ""
            if t.isEmpty {
                t = ContiDatabase.lightImmissioneDefaultAmountText
                textField.text = t
                parent.text = t
            }
            let n = ContiDatabase.normalizedEuroImmissioneAmountFieldText(t)
            if n != t {
                textField.text = n
                parent.text = n
            }
            t = textField.text ?? ""
            guard !t.isEmpty else { return }
            let b = textField.beginningOfDocument
            let u = t as NSString
            let len = u.length
            guard len > 0 else { return }
            guard let fc = t.first, isLeadingSign(fc) else {
                textField.selectAll(textField)
                return
            }
            let signLen = (String(fc) as NSString).length
            if signLen >= len {
                placeCaretAfterLeadingSign(textField)
                return
            }
            if let sPos = textField.position(from: b, offset: signLen),
               let ePos = textField.position(from: b, offset: len) {
                textField.selectedTextRange = textField.textRange(from: sPos, to: ePos)
            }
        }

        @objc func editingChanged(_ textField: UITextField) {
            var t = textField.text ?? ""
            if t.isEmpty { t = ContiDatabase.lightImmissioneDefaultAmountText }
            var n = ContiDatabase.normalizedEuroImmissioneAmountFieldText(t)
            if n.isEmpty { n = ContiDatabase.lightImmissioneDefaultAmountText }
            if n != t {
                textField.text = n
                parent.text = n
            } else {
                parent.text = t
            }
            if textField.isFirstResponder,
               ContiDatabase.euroImmissioneAmountHasAtLeastTwoDecimalDigits(parent.text) {
                parent.onRequestAdvance()
            }
        }

        func textField(
            _ textField: UITextField,
            shouldChangeCharactersIn range: NSRange,
            replacementString string: String
        ) -> Bool {
            let current = textField.text ?? ""
            // Backspace / taglio che toglierebbe il solo segno: mantieni «-» e cursore dopo il segno.
            if string.isEmpty, range.length > 0, range.location == 0, current.count == 1,
               let c = current.first, isLeadingSign(c) {
                let d = ContiDatabase.lightImmissioneDefaultAmountText
                textField.text = d
                parent.text = d
                placeCaretAfterLeadingSign(textField)
                return false
            }
            // Cancellazione del segno iniziale con cifre dopo: vietata (il tasto cancella non rimuove il segno).
            if string.isEmpty, range.length == 1, range.location == 0, current.count > 1,
               let c = current.first, isLeadingSign(c) {
                return false
            }
            let rawNew = (current as NSString).replacingCharacters(in: range, with: string)
            // Selezione intera e cancella: l’esito vuoto va forzato a «-» qui (altrimenti con return true iOS applica stringa vuota).
            if rawNew.isEmpty {
                let d = ContiDatabase.lightImmissioneDefaultAmountText
                textField.text = d
                parent.text = d
                placeCaretAfterLeadingSign(textField)
                return false
            }
            let new = rawNew
            var norm = ContiDatabase.normalizedEuroImmissioneAmountFieldText(new)
            if norm.isEmpty { norm = ContiDatabase.lightImmissioneDefaultAmountText }
            if norm != new {
                textField.text = norm
                parent.text = norm
                let b = textField.beginningOfDocument
                if let p = textField.position(from: b, offset: (norm as NSString).length) {
                    textField.selectedTextRange = textField.textRange(from: p, to: p)
                }
                return false
            }
            return true
        }

        func textFieldDidBeginEditing(_ textField: UITextField) {
            if (textField.text ?? "").isEmpty {
                textField.text = ContiDatabase.lightImmissioneDefaultAmountText
                parent.text = ContiDatabase.lightImmissioneDefaultAmountText
            }
            selectAmountBodyExcludingSign(textField)
            // Dopo il primo tocco iOS può ancora posizionare il cursore in base al punto toccato (es. prima del «-»).
            // Ripetere la selezione sul run loop successivo allinea il comportamento a ogni apertura del campo.
            DispatchQueue.main.async { [weak textField] in
                guard let tf = textField, tf.isFirstResponder else { return }
                self.selectAmountBodyExcludingSign(tf)
            }
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            let raw = textField.text ?? ""
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let d = ContiDatabase.lightImmissioneDefaultAmountText
                textField.text = d
                parent.text = d
                return
            }
            let f = ContiDatabase.formatEuroImmissioneOnExit(
                amountText: raw,
                girataSelected: parent.girataSelected
            )
            textField.text = f
            parent.text = f
        }
    }
}

struct ContiLightNuovoMovimentoSchedaView: View {
    let sessionDb: [String: Any]?
    let dataFolderURL: URL?
    let keyURL: URL?
    let lightEncURL: URL?
    /// La riga va al Mac sulla rete locale, senza file Dropbox.
    var savesOverLan: Bool = false
    let email: String
    let password: String
    let onPersisted: ([String: Any], [ContiRecordRow], String) async -> String
    /// Se valorizzata, stessa form in modalità modifica (solo righe inserite da Conti light).
    var editingLegacyKey: String? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var dateText = ""
    @State private var catCode = ""
    @State private var acc1Code = ""
    @State private var acc2Code = ""
    @State private var amountText: String = ContiDatabase.lightImmissioneDefaultAmountText
    @State private var chequeText = ""
    @State private var noteText = ""
    @State private var isSaving = false
    @State private var showSavingNotice = false
    @State private var showSaveConfirmDialog = false
    @State private var commitPreviewLine = ""
    @State private var girataAccountRuleLock = false
    @State private var lastGirataAccountTouched = "acc2"
    @State private var virtualeDischargeActive = false
    @State private var virtualeResidual: Decimal = 0
    @State private var pendingLightRecordId = ""
    @State private var showErrorAlert = false
    @State private var errorAlertMessage = ""
    @State private var showSuccessAlert = false
    @State private var successAlertMessage = ""
    @State private var showDeleteRecordConfirm = false
    @State private var pickedDate: Date = Date()
    @State private var didRunInitialDefaults = false
    @FocusState private var focusedField: ImmissioneField?

    private var isEditMode: Bool { editingLegacyKey != nil }

    private enum ImmissioneField: Hashable {
        case cheque
        case note
    }

    private var lists: (categorie: [ContiImmissioneCategoria], conti: [ContiImmissioneConto])? {
        guard let db = sessionDb else { return nil }
        return ContiDatabase.immissionePickLists(from: db)
    }

    private var catRows: [(code: String, label: String, subtitle: String?)] {
        let all = lists?.categorie ?? []
        let shown = virtualeDischargeActive && !isEditMode
            ? all.filter { !ContiDatabase.isGirataContoContoDisplayName($0.displayName) }
            : all
        return shown.map { ($0.code, $0.displayName, nil) }
    }

    private func isVirtualeConto(_ conto: ContiImmissioneConto?) -> Bool {
        guard let conto else { return false }
        let name = conto.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = conto.code.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
            || code.localizedCaseInsensitiveCompare("VIRTUALE") == .orderedSame
    }

    /// Come sul Mac: VIRTUALE solo nella Girata, in ultima posizione. Fuori dalla Girata non compare.
    private func girataConti(includeCreditCards: Bool) -> [ContiImmissioneConto] {
        let all = lists?.conti ?? []
        let virtuale = all.filter { isVirtualeConto($0) }
        var rest = all.filter { !isVirtualeConto($0) }
        if !includeCreditCards {
            rest = rest.filter { !$0.isCreditCard }
        }
        return rest + virtuale
    }

    private func accountPickerRows(_ conti: [ContiImmissioneConto]) -> [(code: String, label: String, subtitle: String?)] {
        conti.map { c in
            let sub: String?
            if c.isCreditCard {
                sub = c.referenceAccountName.isEmpty
                    ? "Carta di credito"
                    : "Carta · riferimento: \(c.referenceAccountName)"
            } else {
                sub = nil
            }
            return (c.code, c.name, sub)
        }
    }

    private var accRows: [(code: String, label: String, subtitle: String?)] {
        if virtualeDischargeActive && !isEditMode {
            return accountPickerRows((lists?.conti ?? []).filter { isVirtualeConto($0) })
        }
        let conti = girataSelected
            ? girataConti(includeCreditCards: true)
            : (lists?.conti ?? []).filter { !isVirtualeConto($0) }
        return accountPickerRows(conti)
    }

    private var virtualeBalanceLine: String {
        let shown = ContiDatabase.formatEuroTwoDecimals(virtualeResidual)
        if virtualeResidual < 0 {
            return "Saldo virtuale: \(shown) € (rimborso da splittare). Le voci positive lo riducono; le voci negative lo aumentano."
        }
        return "Saldo virtuale: \(shown) €. Registra per ridurre o scarica."
    }

    /// Girata: stesso elenco del primo conto, senza carte; VIRTUALE in fondo.
    private var accRowsGirataSecondo: [(code: String, label: String, subtitle: String?)] {
        accountPickerRows(girataConti(includeCreditCards: false))
    }

    private var selectedCatNote: String {
        lists?.categorie.first { $0.code == catCode }?.planNote ?? "—"
    }

    private var catLabel: String {
        lists?.categorie.first { $0.code == catCode }?.displayName ?? "—"
    }

    private var acc1Row: ContiImmissioneConto? {
        lists?.conti.first { $0.code == acc1Code }
    }

    private var acc1Label: String {
        acc1Row?.name ?? "—"
    }

    private var acc1IsCassa: Bool {
        acc1Row?.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("cassa") == .orderedSame
    }

    private var acc1IsVirtuale: Bool {
        acc1Row?.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("virtuale") == .orderedSame
    }

    private var acc1IsCreditCard: Bool {
        acc1Row?.isCreditCard == true
    }

    /// Carta: niente campo assegno in UI; valore fisso «ccarta» (come desktop).
    private var showAssegnoSection: Bool {
        !acc1IsCassa && !acc1IsVirtuale && !acc1IsCreditCard
    }

    private var girataSelected: Bool {
        guard let c = lists?.categorie.first(where: { $0.code == catCode }) else { return false }
        return ContiDatabase.isGirataContoContoDisplayName(c.displayName)
    }

    private var acc2Row: ContiImmissioneConto? {
        lists?.conti.first { $0.code == acc2Code }
    }

    private var hasVirtualeInGirataPair: Bool {
        guard girataSelected else { return false }
        let n1 = acc1Row?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let n2 = acc2Row?.name.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return n1.localizedCaseInsensitiveCompare("virtuale") == .orderedSame
            || n2.localizedCaseInsensitiveCompare("virtuale") == .orderedSame
    }

    private var acc2Label: String {
        if acc2Code.isEmpty { return "—" }
        return lists?.conti.first { $0.code == acc2Code }?.name ?? "—"
    }

    private var immissioneDateClosedRange: ClosedRange<Date> {
        let b = ContiDatabase.immissioneDateBoundsIso()
        let lo = ContiDatabase.dateFromIsoCalendarLocal(b.minIso) ?? Date.distantPast
        let hi = ContiDatabase.dateFromIsoCalendarLocal(b.maxIso) ?? Date.distantFuture
        return lo...hi
    }

    private var formReadyForSave: Bool {
        !catCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !acc1Code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && ContiDatabase.lightImmissioneAmountIsValidNonZero(amountText: amountText, girataSelected: girataSelected)
    }

    var body: some View {
        Group {
            if lists == nil {
                ContentUnavailableView(
                    "Dati non disponibili",
                    systemImage: "tray",
                    description: Text("Apri di nuovo la sessione o verifica il file light.")
                )
            } else {
                Form {
                    Section {
                        NavigationLink {
                            ImmissioneCodePickView(
                                title: "Categoria",
                                rows: catRows,
                                includeNone: false,
                                noneLabel: "",
                                selectedCode: $catCode
                            )
                        } label: {
                            LabeledContent("Categoria", value: catLabel)
                        }
                        .disabled(catRows.isEmpty)

                        Text(selectedCatNote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        DatePicker(
                            "Data",
                            selection: $pickedDate,
                            in: immissioneDateClosedRange,
                            displayedComponents: [.date]
                        )
                        .datePickerStyle(.graphical)
                        Button("Oggi") {
                            var cal = Calendar(identifier: .gregorian)
                            cal.timeZone = .current
                            let t = cal.startOfDay(for: Date())
                            let r = immissioneDateClosedRange
                            pickedDate = min(max(t, r.lowerBound), r.upperBound)
                        }
                    }
                    Section {
                        NavigationLink {
                            ImmissioneCodePickView(
                                title: "Conto",
                                rows: accRows,
                                includeNone: false,
                                noneLabel: "",
                                selectedCode: $acc1Code
                            )
                        } label: {
                            LabeledContent("Conto", value: acc1Label)
                        }
                        .disabled(accRows.isEmpty || (virtualeDischargeActive && !isEditMode))

                        if girataSelected {
                            NavigationLink {
                                ImmissioneCodePickView(
                                    title: "Secondo conto",
                                    rows: accRowsGirataSecondo,
                                    includeNone: true,
                                    noneLabel: "Nessuno",
                                    selectedCode: $acc2Code
                                )
                            } label: {
                                LabeledContent("Secondo conto", value: acc2Label)
                            }
                            .disabled(accRowsGirataSecondo.isEmpty)
                        }
                    }
                    Section {
                        LabeledContent("Importo (€)") {
                            ContiLightEuroAmountField(
                                text: $amountText,
                                girataSelected: girataSelected,
                                onRequestAdvance: {
                                    dismissNumericKeyboard()
                                    focusedField = showAssegnoSection ? .cheque : .note
                                }
                            )
                        }
                        HStack {
                            Spacer()
                            Button {
                                setImmissioneSign(negative: false)
                            } label: {
                                Text("+")
                            }
                            .buttonStyle(.borderless)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(uiColor: .systemTeal).opacity(0.2))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            Button {
                                setImmissioneSign(negative: true)
                            } label: {
                                Text("−")
                            }
                            .buttonStyle(.borderless)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                    }
                    if virtualeDischargeActive && !isEditMode {
                        Section {
                            Text(virtualeBalanceLine)
                                .font(.subheadline)
                            Button("Scarica saldo virtuale") {
                                amountText = virtualeClosingAmountText()
                            }
                        }
                    }
                    if showAssegnoSection {
                        Section {
                            LabeledContent("Assegno") {
                                TextField("—", text: $chequeText)
                                    .textInputAutocapitalization(.characters)
                                    .focused($focusedField, equals: .cheque)
                                    .onSubmit { focusedField = .note }
                            }
                        }
                    }
                    Section {
                        LabeledContent("Nota") {
                            TextField("Nota registrazione", text: $noteText)
                                .focused($focusedField, equals: .note)
                                .onChange(of: focusedField) { _, field in
                                    guard field == .note else { return }
                                    placeCursorAfterAutNote()
                                }
                        }
                    }
                    Section {
                        Label {
                            Text("Durante il salvataggio l’app resta bloccata: non chiuderla e non bloccare lo schermo finché non compare la conferma.")
                                .font(.footnote)
                                .foregroundStyle(.primary)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        .labelStyle(.titleAndIcon)
                        .accessibilityLabel("Avviso: non chiudere l’app durante il salvataggio")

                        Button(isEditMode ? "Conferma modifiche" : "Conferma immissione") {
                            prepareCommitDialog()
                        }
                        .frame(maxWidth: .infinity)
                        .disabled(isSaving || !canAttemptSave || !formReadyForSave)
                        if isEditMode {
                            Button("Annulla questa registrazione", role: .destructive) {
                                showDeleteRecordConfirm = true
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(isSaving)
                        } else {
                            Button("Cancella valori", role: .destructive) {
                                clearForm()
                            }
                            .frame(maxWidth: .infinity)
                            .disabled(isSaving)
                        }
                    }
                }
            }
        }
        .alert("Salvataggio", isPresented: $showSavingNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(savingNoticeMessage)
        }
        .interactiveDismissDisabled(isSaving || (virtualeDischargeActive && !isEditMode))
        .navigationBarBackButtonHidden(isSaving || (virtualeDischargeActive && !isEditMode))
        .navigationTitle(isEditMode ? "Modifica registrazione" : "Nuove registrazioni")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if !didRunInitialDefaults {
                didRunInitialDefaults = true
                if isEditMode, let key = editingLegacyKey, let db = sessionDb {
                    applyEditPrefill(legacyKey: key, db: db)
                } else {
                    applyDefaultCategoryAccountAndDate()
                }
            }
            syncChequeFromAcc1()
            applyGiroDefaultNoteIfNeeded()
            if !isEditMode, let db = sessionDb {
                applyDischargeMode(residual: ContiDatabase.virtualeOpenResidual(from: db))
            }
        }
        .onChange(of: pickedDate) { _, d in
            dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(d))
            applyGiroDefaultNoteIfNeeded()
        }
        .onChange(of: catCode) { _, newVal in
            if let c = lists?.categorie.first(where: { $0.code == newVal }) {
                let isG = ContiDatabase.isGirataContoContoDisplayName(c.displayName)
                if !isG {
                    clearGiroNotePreset()
                    if isVirtualeConto(acc1Row), !virtualeDischargeActive {
                        acc1Code = cassaAccountCode() ?? ""
                    }
                    acc2Code = ""
                } else {
                    clearAcc2IfCreditCardInGirata()
                    applyGiroDefaultNoteIfNeeded()
                }
            } else {
                acc2Code = ""
            }
            syncChequeFromAcc1()
        }
        .onChange(of: acc1Code) { _, _ in
            syncChequeFromAcc1()
            clearAcc2IfCreditCardInGirata()
            guard !girataAccountRuleLock else { return }
            lastGirataAccountTouched = "acc1"
            enforceGirataVirtualeRules()
            applyGiroDefaultNoteIfNeeded()
        }
        .onChange(of: acc2Code) { _, _ in
            guard girataSelected else { return }
            guard !girataAccountRuleLock else { return }
            lastGirataAccountTouched = "acc2"
            enforceGirataVirtualeRules()
            applyGiroDefaultNoteIfNeeded()
        }
        .alert(
            isEditMode ? "Confermare le modifiche?" : "Confermare l’inserimento?",
            isPresented: $showSaveConfirmDialog
        ) {
            Button("Annulla", role: .cancel) {}
            Button(isEditMode ? "Salva" : "Inserisci") {
                performSave()
            }
        } message: {
            Text(commitPreviewLine)
        }
        .alert("Impossibile salvare", isPresented: $showErrorAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorAlertMessage)
        }
        .alert("Salvataggio completato", isPresented: $showSuccessAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(successAlertMessage)
        }
        .confirmationDialog(
            "Annullare questa registrazione? Verrà impostata come annullata (come sul desktop): non comparirà più in elenco né nei saldi, ma resterà nel database finché non la gestisci dal programma per PC.\n\nAVVISO: durante il salvataggio non chiudere l’app e non bloccare lo schermo finché non compare la conferma.",
            isPresented: $showDeleteRecordConfirm,
            titleVisibility: .visible
        ) {
            Button("Non adesso", role: .cancel) {}
            Button("Annulla registrazione", role: .destructive) {
                performDeleteRecord()
            }
        }
    }

    private func applyEditPrefill(legacyKey: String, db: [String: Any]) {
        do {
            let p = try ContiDatabase.immissioneEditPrefill(db: db, legacyKey: legacyKey)
            pickedDate = p.date
            dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(p.date))
            catCode = p.catCode
            acc1Code = p.acc1
            acc2Code = p.acc2
            amountText = p.amountText
            chequeText = p.cheque
            noteText = p.note
            let clid = p.contiLightId.trimmingCharacters(in: .whitespacesAndNewlines)
            pendingLightRecordId = clid.isEmpty ? UUID().uuidString : clid
            clearAcc2IfCreditCardInGirata()
        } catch {
            if let ce = error as? ContiLightImmissioneError, case .message(let s) = ce {
                errorAlertMessage = s
            } else {
                errorAlertMessage = error.localizedDescription
            }
            showErrorAlert = true
        }
    }

    private var canAttemptSave: Bool {
        if savesOverLan { return sessionDb != nil }
        return dataFolderURL != nil && keyURL != nil && lightEncURL != nil
    }

    private func prepareCommitDialog() {
        guard let db = sessionDb else {
            errorAlertMessage = "Sessione dati assente."
            showErrorAlert = true
            return
        }
        if !savesOverLan {
            guard keyURL != nil, lightEncURL != nil, dataFolderURL != nil else {
                errorAlertMessage = "Percorsi file non disponibili. Esci dall’area Movimenti e accedi di nuovo."
                showErrorAlert = true
                return
            }
        }
        dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(pickedDate))
        if isEditMode {
            guard let lk = editingLegacyKey, !lk.isEmpty, !pendingLightRecordId.isEmpty else {
                errorAlertMessage = "Dati per la modifica non disponibili. Torna all’elenco e riapri la registrazione."
                showErrorAlert = true
                return
            }
        } else {
            pendingLightRecordId = UUID().uuidString
        }
        do {
            let rid = pendingLightRecordId
            let tpl = try buildRecordTemplate(db: db, lightRecordId: rid)
            commitPreviewLine = commitPreview(from: tpl)
            showSaveConfirmDialog = true
        } catch {
            errorAlertMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            showErrorAlert = true
        }
    }

    private func commitPreview(from rec: [String: Any]) -> String {
        let isoHead = String((rec["date_iso"] as? String ?? "").prefix(10))
        let d = ContiDatabase.italianDateDisplayFromIso(isoHead.isEmpty ? ContiDatabase.todayIsoLocal() : isoHead)
        let cat = catLabel
        let a1 = acc1Label
        let a2 = girataSelected ? acc2Label : ""
        let amt = (rec["amount_eur"] as? String) ?? amountText
        var lines = ["Data \(d), \(cat), \(a1)"]
        if girataSelected, !a2.isEmpty, a2 != "—" { lines[0] += ", \(a2)" }
        lines.append("Importo (JSON): \(amt) EUR")
        if savesOverLan {
            lines.append(
                "Se il Desktop non è collegato, la registrazione resta sul cellulare e viene inviata quando il collegamento è attivo."
            )
        } else {
            lines.append(
                "La registrazione resta in questa sessione. Il file light su Dropbox si aggiorna una sola volta quando esci dall’app. Il completo si aggiorna sul desktop."
            )
        }
        return lines.joined(separator: "\n")
    }

    private func performSave() {
        guard let db = sessionDb else {
            errorAlertMessage = "Percorsi di salvataggio non disponibili."
            showErrorAlert = true
            return
        }
        if savesOverLan {
            performLanSave(db: db)
            return
        }
        guard let folder = dataFolderURL, keyURL != nil, lightEncURL != nil else {
            errorAlertMessage = "Percorsi di salvataggio non disponibili."
            showErrorAlert = true
            return
        }
        dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(pickedDate))
        let rid = pendingLightRecordId.isEmpty ? UUID().uuidString : pendingLightRecordId
        pendingLightRecordId = rid
        let optEdit = editingLegacyKey
        let isNewForm = (optEdit == nil)
        beginSaving()
        DispatchQueue.global(qos: .userInitiated).async {
            let access = folder.startAccessingSecurityScopedResource()
            defer {
                if access {
                    folder.stopAccessingSecurityScopedResource()
                }
            }
            let result: Result<(sessionLight: [String: Any], note: String), Error> = {
                guard access else {
                    return .failure(ContiLightImmissioneError.message("Impossibile accedere in scrittura alla cartella dati (permessi)."))
                }
                do {
                    let tpl = try buildRecordTemplate(db: db, lightRecordId: rid)
                    var working = try ContiDatabase.deepCopyDb(db)
                    if let lk = optEdit {
                        try ContiDatabase.applyLightImmissioneUpdateInSession(
                            db: &working,
                            legacyKey: lk,
                            recordFromTemplate: tpl
                        )
                    } else {
                        _ = try ContiDatabase.appendLightSessionRecord(db: &working, recordTemplate: tpl)
                    }
                    ContiDatabase.recomputeLightSaldiFromFullDb(&working)
                    let note = """
                    Registrazione memorizzata. Il file light su Dropbox viene aggiornato una sola volta quando esci dall’app. \
                    Il database completo si aggiorna all’avvio dell’app desktop.
                    """
                    return .success((working, note))
                } catch {
                    return .failure(error)
                }
            }()
            DispatchQueue.main.async {
                switch result {
                case .success(let pair):
                    Task { @MainActor in
                        let shown = await finishSavedSession(pair.sessionLight, note: pair.note, isNewForm: isNewForm)
                        await endSavingThenShowSuccess(shown)
                    }
                case .failure(let err):
                    let text: String
                    if let ce = err as? ContiLightImmissioneError, case .message(let s) = ce {
                        text = s
                    } else if let le = err as? LocalizedError, let d = le.errorDescription {
                        text = d
                    } else {
                        text = err.localizedDescription
                    }
                    Task { @MainActor in
                        await endSavingThenShowError(text)
                    }
                }
            }
        }
    }

    private func performLanSave(db: [String: Any]) {
        dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(pickedDate))
        let rid = pendingLightRecordId.isEmpty ? UUID().uuidString : pendingLightRecordId
        pendingLightRecordId = rid
        let optEdit = editingLegacyKey
        let isNewForm = (optEdit == nil)
        beginSaving()
        let built: Result<(sessionLight: [String: Any], note: String), Error> = {
            do {
                let tpl = try buildRecordTemplate(db: db, lightRecordId: rid)
                var working = try ContiDatabase.deepCopyDb(db)
                if let lk = optEdit {
                    try ContiDatabase.applyLightImmissioneUpdateInSession(
                        db: &working,
                        legacyKey: lk,
                        recordFromTemplate: tpl
                    )
                } else {
                    _ = try ContiDatabase.appendLightSessionRecord(db: &working, recordTemplate: tpl)
                }
                ContiDatabase.recomputeLightSaldiFromFullDb(&working)
                let note = "Registrazione da inviare al Desktop."
                return .success((working, note))
            } catch {
                return .failure(error)
            }
        }()
        switch built {
        case .success(let pair):
            Task { @MainActor in
                let shown = await finishSavedSession(pair.sessionLight, note: pair.note, isNewForm: isNewForm)
                await endSavingThenShowSuccess(shown)
            }
        case .failure(let err):
            let text = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
            Task { @MainActor in
                await endSavingThenShowError(text)
            }
        }
    }

    private func performDeleteRecord() {
        guard let db = sessionDb, let lk = editingLegacyKey else {
            errorAlertMessage = "Operazione non disponibile."
            showErrorAlert = true
            return
        }
        if savesOverLan {
            beginSaving()
            let result: Result<(sessionLight: [String: Any], note: String), Error> = {
                do {
                    var working = try ContiDatabase.deepCopyDb(db)
                    try ContiDatabase.setSessionRecordCancelled(db: &working, legacyKey: lk, isCancelled: true)
                    ContiDatabase.recomputeLightSaldiFromFullDb(&working)
                    let note = "Annullamento da inviare al Desktop."
                    return .success((working, note))
                } catch {
                    return .failure(error)
                }
            }()
            switch result {
            case .success(let pair):
                Task { @MainActor in
                    let rows = ContiDatabase.displayRecords(from: pair.sessionLight)
                    let shown = await onPersisted(pair.sessionLight, rows, pair.note)
                    await endSavingThenShowSuccess(shown)
                }
            case .failure(let err):
                let text = (err as? LocalizedError)?.errorDescription ?? err.localizedDescription
                Task { @MainActor in
                    await endSavingThenShowError(text)
                }
            }
            return
        }
        guard let folder = dataFolderURL, keyURL != nil, lightEncURL != nil else {
            errorAlertMessage = "Operazione non disponibile."
            showErrorAlert = true
            return
        }
        beginSaving()
        DispatchQueue.global(qos: .userInitiated).async {
            let access = folder.startAccessingSecurityScopedResource()
            defer {
                if access {
                    folder.stopAccessingSecurityScopedResource()
                }
            }
            let result: Result<(sessionLight: [String: Any], note: String), Error> = {
                guard access else {
                    return .failure(ContiLightImmissioneError.message("Impossibile accedere in scrittura alla cartella dati (permessi)."))
                }
                do {
                    var working = try ContiDatabase.deepCopyDb(db)
                    try ContiDatabase.setSessionRecordCancelled(db: &working, legacyKey: lk, isCancelled: true)
                    ContiDatabase.recomputeLightSaldiFromFullDb(&working)
                    let note = """
                    Registrazione annullata in questa sessione. Il file light su Dropbox viene aggiornato una sola volta quando esci dall’app.
                    """
                    return .success((working, note))
                } catch {
                    return .failure(error)
                }
            }()
                DispatchQueue.main.async {
                    switch result {
                    case .success(let pair):
                        Task { @MainActor in
                            showSavingNotice = false
                            isSaving = false
                            let rows = ContiDatabase.displayRecords(from: pair.sessionLight)
                            _ = await onPersisted(pair.sessionLight, rows, pair.note)
                            dismiss()
                        }
                    case .failure(let err):
                        let text: String
                        if let ce = err as? ContiLightImmissioneError, case .message(let s) = ce {
                            text = s
                        } else if let le = err as? LocalizedError, let d = le.errorDescription {
                            text = d
                        } else {
                            text = err.localizedDescription
                        }
                        Task { @MainActor in
                            await endSavingThenShowError(text)
                        }
                    }
                }
            }
    }

    private func buildRecordTemplate(db: [String: Any], lightRecordId: String) throws -> [String: Any] {
        try ContiDatabase.buildNewLightRecordTemplate(
            db: db,
            catCode: catCode,
            acc1Code: acc1Code,
            acc2Code: acc2Code,
            dateText: dateText,
            amountText: amountText,
            chequeText: chequeText,
            noteText: noteText,
            lightRecordId: lightRecordId,
            isVirtualeDischarge: virtualeDischargeActive && !isEditMode && !girataSelected
        )
    }

    private var savingNoticeMessage: String {
        savesOverLan
            ? "Invio al Desktop in corso. Attendi la conferma, senza chiudere Conti Light e senza bloccare lo schermo."
            : "Salvataggio in corso. Attendi la conferma, senza chiudere Conti Light e senza bloccare lo schermo."
    }

    private func beginSaving() {
        isSaving = true
        showSavingNotice = true
    }

    /// Chiude l’avviso di attesa prima di un altro avviso: due avvisi insieme non si vedono.
    @MainActor
    private func endSavingThenShowSuccess(_ message: String) async {
        let pause = showSavingNotice
        showSavingNotice = false
        isSaving = false
        if pause {
            try? await Task.sleep(for: .milliseconds(450))
        }
        successAlertMessage = message
        showSuccessAlert = true
    }

    @MainActor
    private func endSavingThenShowError(_ message: String) async {
        let pause = showSavingNotice
        showSavingNotice = false
        isSaving = false
        if pause {
            try? await Task.sleep(for: .milliseconds(450))
        }
        errorAlertMessage = message
        showErrorAlert = true
    }

    private func finishSavedSession(_ session: [String: Any], note: String, isNewForm: Bool) async -> String {
        let rows = ContiDatabase.displayRecords(from: session)
        let shown = await onPersisted(session, rows, note)
        guard isNewForm else { return shown }
        let residual = ContiDatabase.virtualeOpenResidual(from: session)
        virtualeResidual = residual
        virtualeDischargeActive = residual != 0
        clearForm()
        if residual != 0 {
            applyDischargeMode(residual: residual)
        }
        return shown
    }

    private func applyDischargeMode(residual: Decimal) {
        virtualeResidual = residual
        let active = residual != 0
        virtualeDischargeActive = active
        guard active, !isEditMode else { return }
        if girataSelected || catCode.isEmpty {
            if let consumi = lists?.categorie.first(where: {
                ContiDatabase.normalizedCategorySortKey($0.displayName).contains("consumi ordinari")
            }) ?? lists?.categorie.first(where: { !ContiDatabase.isGirataContoContoDisplayName($0.displayName) }) {
                catCode = consumi.code
            }
        }
        if let virtuale = lists?.conti.first(where: { isVirtualeConto($0) }) {
            acc1Code = virtuale.code
        }
        acc2Code = ""
        noteText = ""
    }

    private func virtualeClosingAmountText() -> String {
        let need = -virtualeResidual
        let body = ContiDatabase.formatEuroTwoDecimals(need < 0 ? -need : need)
        return (need < 0 ? "-" : "+") + body
    }

    private func setImmissioneSign(negative: Bool) {
        let t = ContiDatabase.normalizedEuroImmissioneAmountFieldText(amountText)
        var body = t
        if t.first == "+" || t.first == "-" {
            body = String(t.dropFirst())
        }
        amountText = (negative ? "-" : "+") + body
    }

    private func clearForm() {
        acc2Code = ""
        amountText = ContiDatabase.lightImmissioneDefaultAmountText
        chequeText = ""
        noteText = ""
        applyDefaultCategoryAccountAndDate()
        syncChequeFromAcc1()
        applyGiroDefaultNoteIfNeeded()
        focusedField = nil
    }

    private func applyDefaultCategoryAccountAndDate() {
        let r = immissioneDateClosedRange
        let todayIso = ContiDatabase.todayIsoLocal()
        if let d = ContiDatabase.dateFromIsoCalendarLocal(todayIso) {
            pickedDate = min(max(d, r.lowerBound), r.upperBound)
        } else {
            pickedDate = min(max(Date(), r.lowerBound), r.upperBound)
        }
        dateText = ContiDatabase.italianDateDisplayFromIso(ContiDatabase.isoDateStringFromDateLocal(pickedDate))
        guard let L = lists else { return }
        if let c = L.categorie.first(where: { ContiDatabase.normalizedCategorySortKey($0.displayName).contains("consumi ordinari") }) {
            catCode = c.code
        }
        if let a = L.conti.first(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("cassa") == .orderedSame }) {
            acc1Code = a.code
        }
        amountText = ContiDatabase.lightImmissioneDefaultAmountText
    }

    private func dismissNumericKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func cassaAccountCode() -> String? {
        lists?.conti.first {
            $0.name.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("cassa") == .orderedSame
        }?.code
    }

    /// I due conti della girata non possono essere entrambi VIRTUALE: l’altro torna a Cassa.
    private func enforceGirataVirtualeRules() {
        guard girataSelected, !girataAccountRuleLock else { return }
        guard isVirtualeConto(acc1Row), isVirtualeConto(acc2Row) else { return }
        girataAccountRuleLock = true
        if lastGirataAccountTouched == "acc1" {
            acc2Code = cassaAccountCode() ?? ""
        } else {
            acc1Code = cassaAccountCode() ?? ""
        }
        girataAccountRuleLock = false
    }

    private func clearAcc2IfCreditCardInGirata() {
        guard girataSelected else { return }
        if let a2 = lists?.conti.first(where: { $0.code == acc2Code }), a2.isCreditCard {
            acc2Code = ""
        }
    }

    /// Allineato al desktop: carta → «ccarta» senza campo; Cassa/Virtuale → vuoto.
    private func syncChequeFromAcc1() {
        if acc1IsCreditCard {
            chequeText = "ccarta"
        } else if acc1IsCassa || acc1IsVirtuale {
            chequeText = ""
        } else if chequeText.trimmingCharacters(in: .whitespacesAndNewlines).localizedCaseInsensitiveCompare("ccarta") == .orderedSame {
            chequeText = ""
        }
    }

    private var acc2IsCassa: Bool {
        acc2Row?.name.trimmingCharacters(in: .whitespacesAndNewlines)
            .localizedCaseInsensitiveCompare("cassa") == .orderedSame
    }

    /// Conto ordinario: né Cassa, né carta, né VIRTUALE.
    private var acc1IsBank: Bool {
        acc1Row != nil && !acc1IsCassa && !acc1IsCreditCard && !acc1IsVirtuale
    }

    private func isAutNoteTemplate(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.count == 9, t.hasPrefix("Aut ") else { return false }
        let body = t.dropFirst(4)
        let parts = body.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 2 else { return false }
        return parts.allSatisfy { $0.allSatisfy(\.isNumber) }
    }

    private func autNoteText(for date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let day = cal.component(.day, from: date)
        let month = cal.component(.month, from: date)
        return String(format: "Aut %02d/%02d ", day, month)
    }

    private func noteIsGiroPreset(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty || t == "-" || t == "Giroconto" || isAutNoteTemplate(t)
    }

    private func clearGiroNotePreset() {
        let n = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        if n == "Giroconto" || isAutNoteTemplate(n) {
            noteText = ""
        }
    }

    /// «Aut gg/mm » solo per Girata da conto bancario verso Cassa. Altrimenti «Giroconto», salvo VIRTUALE.
    private func applyGiroDefaultNoteIfNeeded() {
        guard girataSelected, !isEditMode else { return }
        if hasVirtualeInGirataPair {
            if noteText.trimmingCharacters(in: .whitespacesAndNewlines) == "Giroconto" {
                noteText = ""
            }
            return
        }
        guard noteIsGiroPreset(noteText) else { return }
        if acc1IsBank && acc2IsCassa {
            noteText = autNoteText(for: pickedDate)
            return
        }
        noteText = "Giroconto"
    }

    private func placeCursorAfterAutNote() {
        let core = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isAutNoteTemplate(core) else { return }
        let want = core + " "
        noteText = core
        DispatchQueue.main.async {
            guard focusedField == .note else { return }
            noteText = want
        }
    }
}
