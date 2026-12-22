import SwiftUI

extension TextTransform {
    var title: LocalizedStringKey {
        switch self {
        case .uppercase: return "MAJUSCULES"
        case .lowercase: return "minuscules"
        case .capitalized: return "Majuscule à chaque mot"
        case .noAccents: return "Sans accents"
        case .trimLines: return "Retirer les lignes vides"
        case .sortLines: return "Trier les lignes"
        case .uniqueLines: return "Retirer les doublons"
        case .base64Encode: return "Vers Base64"
        case .base64Decode: return "Depuis Base64"
        case .urlEncode: return "Coder pour un lien"
        case .urlDecode: return "Décoder un lien"
        case .prettyJSON: return "Mettre en forme le JSON"
        case .sha256: return "Empreinte SHA‑256"
        }
    }
}

struct TextToolView: View {
    @State private var text = ""
    @State private var previous: [String] = []
    @State private var refused = false
    @State private var length = 20.0
    @State private var digits = true
    @State private var symbols = true
    @State private var password = ""
    @FocusState private var writing: Bool

    private var count: TextCount { TextCount(text) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Écris ou colle ton texte", text: $text, axis: .vertical)
                        .lineLimit(5...14).focused($writing)
                    HStack(spacing: 20) {
                        PasteButton(payloadType: String.self) { items in
                            Task { @MainActor in if let first = items.first { change(to: first) } }
                        }
                        .labelStyle(.iconOnly)
                        CopyButton(text: text).disabled(text.isEmpty)
                        Spacer()
                        Button { if let last = previous.popLast() { text = last } } label: { Image(systemName: "arrow.uturn.backward") }
                            .disabled(previous.isEmpty).accessibilityLabel("Annuler le changement")
                    }
                    .buttonStyle(.borderless)
                } footer: {
                    Text("\(count.characters) caractères · \(count.words) mots · \(count.lines) lignes")
                }
                Section("Transformer") {
                    menu("Écriture", "textformat", TextTransform.writing)
                    menu("Lignes", "list.bullet", TextTransform.lines)
                    menu("Coder et décoder", "chevron.left.forwardslash.chevron.right", TextTransform.encoding)
                }
                .disabled(text.isEmpty)
                Section {
                    if !password.isEmpty {
                        Text(password).font(.body.monospaced()).textSelection(.enabled)
                        CopyButton(text: password, secret: true)
                    }
                    LabeledContent("Longueur : \(Int(length))") { Slider(value: $length, in: 8...40, step: 1).accessibilityLabel("Longueur") }
                    Toggle("Chiffres", isOn: $digits)
                    Toggle("Symboles", isOn: $symbols)
                    Button { password = PasswordMaker.make(length: Int(length), digits: digits, symbols: symbols) } label: {
                        Label("Créer un mot de passe", systemImage: "dice")
                    }
                } header: { Text("Mot de passe") } footer: { Text("Créé au hasard sur l'iPhone, il n'est gardé nulle part.") }
            }
            .navigationTitle("Texte")
            .homeButton()
            .scrollDismissesKeyboard(.interactively)
            .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("OK") { writing = false } } }
            .alert("Ce texte ne peut pas être transformé comme ça.", isPresented: $refused) { Button("OK", role: .cancel) {} }
        }
    }

    private func menu(_ title: LocalizedStringKey, _ symbol: String, _ list: [TextTransform]) -> some View {
        Menu {
            ForEach(list) { item in
                Button(item.title) { if let result = item.apply(text) { change(to: result) } else { refused = true } }
            }
        } label: { Label(title, systemImage: symbol).frame(maxWidth: .infinity, alignment: .leading) }
    }

    private func change(to new: String) {
        guard new != text else { return }
        previous.append(text)
        if previous.count > 20 { previous.removeFirst() }
        text = new
    }
}
