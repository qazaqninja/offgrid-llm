import SwiftUI
import UIKit
import UniformTypeIdentifiers
import LocalLLMClient        // umbrella: re-exports LocalLLMClientCore (LLMInput, etc.)
import LocalLLMClientLlama   // GGUF / llama.cpp backend (provides LlamaClient)

// MARK: - Theme (Claude app look: warm palette, coral accent, flat, no shadows)

extension Color {
    init(_ hex: UInt) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: 1)
    }
}
extension UIColor {
    convenience init(rgb: UInt) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255,
                  green: CGFloat((rgb >> 8) & 0xFF) / 255,
                  blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

enum Theme {
    static let accent        = dyn(0xC96442, 0xD97757)   // Claude coral (deeper in light, brand in dark)
    static let bg            = dyn(0xFAF9F5, 0x262624)   // warm ivory / warm near-black (never pure black)
    static let surface       = dyn(0xE9E6DC, 0x393937)   // user bubble, code blocks, row selection
    static let composerFill  = dyn(0xFAF9F5, 0x1F1E1B)   // composer (near-bg, slightly raised in dark)
    static let textPrimary   = dyn(0x141413, 0xC3C0B6)
    static let textSecondary = dyn(0x83827D, 0xB7B5A9)
    static let border        = dyn(0xDAD9D4, 0x3E3E38)

    private static func dyn(_ light: UInt, _ dark: UInt) -> Color {
        Color(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: dark) : UIColor(rgb: light) })
    }
}

// MARK: - Persisted models (LLMInput.Message is NOT Codable, so we store our own)

enum Role: String, Codable { case user, assistant }

struct ChatMessage: Identifiable, Codable, Equatable {
    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
}

struct Conversation: Identifiable, Codable, Equatable {
    var id = UUID()
    var title = "New Chat"
    var messages: [ChatMessage] = []
    var updatedAt = Date()
}

private let systemPrompt =
    "You are a helpful, concise assistant running fully offline on a phone. Use Markdown when helpful."

// ponytail: naive last-N context window; proper token-budget truncation can come later.
private let maxHistoryMessages = 20

// MARK: - On-device locations

enum Paths {
    static var support: URL {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var conversations: URL { support.appendingPathComponent("conversations.json") }
    static var models: URL {
        let d = support.appendingPathComponent("Models", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
}

// MARK: - Models on device

struct ModelRef: Identifiable, Equatable {
    var id: String { url.path }
    let name: String
    let url: URL
    let isBundled: Bool
    let sizeMB: Int
}

@MainActor
final class ModelManager: ObservableObject {
    enum State: Equatable { case none, loading(String), ready(String), failed(String) }

    @Published var available: [ModelRef] = []
    @Published var state: State = .none
    @Published var importStatus: String?

    private(set) var client: LlamaClient?

    var loadedName: String? { if case .ready(let n) = state { return n }; return nil }

    init() { refresh() }

    func refresh() {
        var refs: [ModelRef] = []
        if let b = Bundle.main.url(forResource: "qwen2.5-1.5b-instruct-q4_k_m", withExtension: "gguf") {
            refs.append(ModelRef(name: "Qwen2.5 1.5B (bundled)", url: b, isBundled: true, sizeMB: sizeMB(b)))
        }
        let imported = (try? FileManager.default.contentsOfDirectory(
            at: Paths.models, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        for u in imported where u.pathExtension.lowercased() == "gguf" {
            refs.append(ModelRef(name: u.deletingPathExtension().lastPathComponent,
                                 url: u, isBundled: false, sizeMB: sizeMB(u)))
        }
        available = refs
    }

    private func sizeMB(_ u: URL) -> Int {
        let bytes = (try? u.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return bytes / 1_048_576
    }

    func load(_ ref: ModelRef) async {
        state = .loading(ref.name)
        client = nil   // release the previous model first
        do {
            client = try await LocalLLMClient.llama(
                url: ref.url,
                parameter: .init(context: 4096, temperature: 0.7)
            )
            state = .ready(ref.name)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    func delete(_ ref: ModelRef) {
        guard !ref.isBundled else { return }
        try? FileManager.default.removeItem(at: ref.url)
        if loadedName == ref.name { client = nil; state = .none }
        refresh()
    }

    func importModel(from picked: URL) {
        guard picked.pathExtension.lowercased() == "gguf" else {
            state = .failed("Pick a .gguf file."); return
        }
        let name = picked.lastPathComponent
        let dest = Paths.models.appendingPathComponent(name)
        importStatus = "Copying \(name)…"
        Task.detached(priority: .userInitiated) {
            let scoped = picked.startAccessingSecurityScopedResource()
            defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
            do {
                if FileManager.default.fileExists(atPath: dest.path) {
                    try FileManager.default.removeItem(at: dest)
                }
                try FileManager.default.copyItem(at: picked, to: dest)
                await MainActor.run { self.importStatus = nil; self.refresh() }
            } catch {
                await MainActor.run {
                    self.importStatus = nil
                    self.state = .failed("Import failed: \(error.localizedDescription)")
                }
            }
        }
    }
}

// MARK: - Chat store (conversations + persistence + streaming)

@MainActor
final class ChatStore: ObservableObject {
    @Published var conversations: [Conversation] = []
    @Published var currentID: UUID?
    @Published var isGenerating = false
    @Published var tokensPerSecond = 0.0

    init() {
        loadFromDisk()
        if conversations.isEmpty { newConversation() } else { currentID = conversations.first?.id }
    }

    var current: Conversation? { conversations.first { $0.id == currentID } }

    func newConversation() {
        let c = Conversation()
        conversations.insert(c, at: 0)
        currentID = c.id
        save()
    }

    func select(_ id: UUID) { currentID = id }

    func delete(_ id: UUID) {
        conversations.removeAll { $0.id == id }
        if currentID == id { currentID = conversations.first?.id }
        if conversations.isEmpty { newConversation() }
        save()
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: Paths.conversations),
              let decoded = try? JSONDecoder().decode([Conversation].self, from: data) else { return }
        conversations = decoded.sorted { $0.updatedAt > $1.updatedAt }
    }

    func save() {
        if let data = try? JSONEncoder().encode(conversations) {
            try? data.write(to: Paths.conversations, options: .atomic)
        }
    }

    func send(_ text: String, model: ModelManager) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let client = model.client, !isGenerating, !trimmed.isEmpty else { return }
        let convID = currentID
        guard let ci0 = idx(convID) else { return }

        isGenerating = true
        tokensPerSecond = 0

        conversations[ci0].messages.append(ChatMessage(role: .user, text: trimmed))
        if conversations[ci0].title == "New Chat" {
            conversations[ci0].title = String(trimmed.prefix(40))
        }
        let assistantID = UUID()
        conversations[ci0].messages.append(ChatMessage(id: assistantID, role: .assistant, text: ""))
        conversations[ci0].updatedAt = Date()
        save()

        let history = conversations[ci0].messages.dropLast()
        var msgs: [LLMInput.Message] = [.system(systemPrompt)]
        for m in history.suffix(maxHistoryMessages) {
            switch m.role {
            case .user:      msgs.append(.user(m.text))
            case .assistant: if !m.text.isEmpty { msgs.append(.assistant(m.text)) }
            }
        }
        let input = LLMInput.chat(msgs)

        let started = Date()
        var chunks = 0
        do {
            for try await chunk in try await client.textStream(from: input) {
                chunks += 1
                appendToAssistant(chunk, conv: convID, message: assistantID)
                let elapsed = Date().timeIntervalSince(started)
                if elapsed > 0 { tokensPerSecond = Double(chunks) / elapsed }
            }
        } catch {
            appendToAssistant("\n\n[error: \(error.localizedDescription)]", conv: convID, message: assistantID)
        }
        if let ci = idx(convID) { conversations[ci].updatedAt = Date() }
        isGenerating = false
        save()
    }

    private func idx(_ id: UUID?) -> Int? {
        guard let id else { return nil }
        return conversations.firstIndex { $0.id == id }
    }

    private func appendToAssistant(_ chunk: String, conv: UUID?, message: UUID) {
        guard let ci = idx(conv),
              let mi = conversations[ci].messages.firstIndex(where: { $0.id == message }) else { return }
        conversations[ci].messages[mi].text += chunk
    }
}

// MARK: - Root (sidebar + detail, Claude warm palette)

struct ContentView: View {
    @StateObject private var models = ModelManager()
    @StateObject private var chat = ChatStore()
    @State private var showModels = false
    @State private var drawerOpen = false

    private func openDrawer()  { withAnimation(.easeOut(duration: 0.25)) { drawerOpen = true } }
    private func closeDrawer() { withAnimation(.easeOut(duration: 0.25)) { drawerOpen = false } }

    var body: some View {
        ZStack(alignment: .leading) {
            NavigationStack {
                ChatView(chat: chat, models: models, showModels: $showModels, openList: { openDrawer() })
            }

            if drawerOpen {
                // Dimmed chat behind; tap to dismiss.
                Color.black.opacity(0.3)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture { closeDrawer() }

                // Drawer slides in from the left; swipe right-to-left to dismiss.
                ChatListPanel(chat: chat, close: closeDrawer)
                    .frame(maxWidth: 320, maxHeight: .infinity, alignment: .leading)
                    .background(Theme.bg.ignoresSafeArea())
                    .transition(.move(edge: .leading))
                    .gesture(
                        DragGesture(minimumDistance: 20).onEnded { v in
                            if v.translation.width < -50, abs(v.translation.width) > abs(v.translation.height) {
                                closeDrawer()
                            }
                        }
                    )
            }
        }
        .tint(Theme.accent)
        .sheet(isPresented: $showModels) { ModelPickerView(models: models) }
        .task {
            if models.loadedName == nil, let bundled = models.available.first(where: { $0.isBundled }) {
                await models.load(bundled)
            }
        }
    }
}

// The Chats drawer: slides in from the left over the chat. Tap a row / new chat,
// tap the dimmed chat, or swipe right-to-left to close and return to the conversation.
struct ChatListPanel: View {
    @ObservedObject var chat: ChatStore
    var close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Chats").font(.title3.weight(.semibold)).foregroundStyle(Theme.textPrimary)
                Spacer()
                Button { chat.newConversation(); close() } label: {
                    Image(systemName: "square.and.pencil").foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 8)

            List {
                ForEach(chat.conversations) { c in
                    Button { chat.select(c.id); close() } label: {
                        ConversationRow(conversation: c, isSelected: c.id == chat.currentID)
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(.init(top: 2, leading: 10, bottom: 2, trailing: 10))
                }
                .onDelete { offsets in
                    let ids = offsets.map { chat.conversations[$0].id }
                    ids.forEach { chat.delete($0) }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
        }
    }
}

struct ConversationRow: View {
    let conversation: Conversation
    var isSelected = false
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(conversation.title)
                .font(.system(size: 16)).foregroundStyle(Theme.textPrimary).lineLimit(1)
            Text(conversation.messages.last?.text ?? "Empty")
                .font(.system(size: 13)).foregroundStyle(Theme.textSecondary).lineLimit(1)
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? Theme.surface : Color.clear,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Chat detail

struct ChatView: View {
    @ObservedObject var chat: ChatStore
    @ObservedObject var models: ModelManager
    @Binding var showModels: Bool
    var openList: () -> Void
    @State private var input = ""
    @FocusState private var focused: Bool

    private var ready: Bool { models.loadedName != nil }
    private var canSend: Bool {
        ready && !chat.isGenerating && !input.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        messages
            .background(Theme.bg)
            .safeAreaInset(edge: .bottom) { footer }
            .navigationTitle(chat.current?.title ?? "Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { openList() } label: { Image(systemName: "line.3.horizontal") }
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { chat.newConversation() } label: { Image(systemName: "square.and.pencil") }
                    Button { showModels = true } label: { Image(systemName: "cpu") }
                }
            }
    }

    private var messages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {   // generous spacing = calm Claude rhythm
                    let msgs = chat.current?.messages ?? []
                    if msgs.isEmpty {
                        Text(ready ? "Ask anything. Runs fully offline."
                                   : "Load a model to start chatting.")
                            .foregroundStyle(Theme.textSecondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 100)
                    }
                    ForEach(msgs) { MessageView(message: $0).id($0.id) }
                }
                .padding(.horizontal, 18).padding(.vertical, 16)
            }
            .onChange(of: chat.current?.messages.last?.text) { _, _ in
                if let last = chat.current?.messages.last?.id {
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(last, anchor: .bottom) }
                }
            }
        }
    }

    private var footer: some View {
        VStack(spacing: 6) {
            if chat.isGenerating {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small).tint(Theme.textSecondary)
                    Text(String(format: "Generating… %.0f tok/s", chat.tokensPerSecond))
                        .font(.caption).foregroundStyle(Theme.textSecondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
            }
            if !ready {
                Button { showModels = true } label: {
                    Text("Choose a model to start").font(.callout.weight(.medium))
                }
                .padding(.vertical, 10)
            } else {
                inputBar
            }
        }
        .padding(.bottom, 8)
        .background(Theme.bg)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Message", text: $input, axis: .vertical)
                .textFieldStyle(.plain)
                .foregroundStyle(Theme.textPrimary)
                .tint(Theme.accent)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.leading, 6).padding(.vertical, 2)
            Button {
                let text = input; input = ""; focused = false
                Task { await chat.send(text, model: models) }
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 30, height: 30)
                    .background(Circle().fill(canSend ? Theme.accent : Theme.textSecondary.opacity(0.4)))
            }
            .disabled(!canSend)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(Theme.composerFill))
        .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(Theme.border, lineWidth: 1))
        .padding(.horizontal, 12)
    }
}

// Claude's signature asymmetry: assistant = plain Markdown on the background (no bubble);
// only the user turn gets a subtle tonal bubble.
struct MessageView: View {
    let message: ChatMessage
    private var isUser: Bool { message.role == .user }

    var body: some View {
        if isUser {
            HStack {
                Spacer(minLength: 48)
                Text(message.text)
                    .foregroundStyle(Theme.textPrimary)
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .textSelection(.enabled)
            }
        } else if message.text.isEmpty {
            Text("…").foregroundStyle(Theme.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            MarkdownText(text: message.text)
                .foregroundStyle(Theme.textPrimary)
                .lineSpacing(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        }
    }
}

// MARK: - Lightweight Markdown (no dependency: code blocks, headings, bullets, inline)

struct MarkdownText: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(parse(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let s):
                    inline(s)
                case .heading(let level, let s):
                    inline(s).font(headingFont(level)).bold()
                case .bullet(let items):
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                            HStack(alignment: .top, spacing: 8) {
                                Text("•").foregroundStyle(Theme.textSecondary)
                                inline(item)
                            }
                        }
                    }
                case .code(let s):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(s).font(.system(.callout, design: .monospaced)).padding(12)
                    }
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
        }
    }

    private func inline(_ s: String) -> Text {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return Text((try? AttributedString(markdown: s, options: opts)) ?? AttributedString(s))
    }

    private func headingFont(_ level: Int) -> Font {
        switch level { case 1: return .title2; case 2: return .title3; default: return .headline }
    }

    private enum Block { case paragraph(String), heading(Int, String), bullet([String]), code(String) }

    private func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        let lines = text.components(separatedBy: "\n")
        var paragraph: [String] = []
        var bullets: [String] = []
        func flushParagraph() {
            if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))); paragraph = [] }
        }
        func flushBullets() { if !bullets.isEmpty { blocks.append(.bullet(bullets)); bullets = [] } }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") {
                flushParagraph(); flushBullets()
                var code: [String] = []
                i += 1
                while i < lines.count, !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    code.append(lines[i]); i += 1
                }
                i += 1
                blocks.append(.code(code.joined(separator: "\n")))
                continue
            }
            if let h = heading(trimmed) {
                flushParagraph(); flushBullets(); blocks.append(.heading(h.0, h.1))
            } else if let b = bullet(trimmed) {
                flushParagraph(); bullets.append(b)
            } else if trimmed.isEmpty {
                flushParagraph(); flushBullets()
            } else {
                flushBullets(); paragraph.append(line)
            }
            i += 1
        }
        flushParagraph(); flushBullets()
        return blocks
    }

    private func heading(_ s: String) -> (Int, String)? {
        var level = 0
        var idx = s.startIndex
        while idx < s.endIndex, s[idx] == "#", level < 6 { level += 1; idx = s.index(after: idx) }
        guard level > 0, idx < s.endIndex, s[idx] == " " else { return nil }
        return (level, String(s[s.index(after: idx)...]))
    }

    private func bullet(_ s: String) -> String? {
        for p in ["- ", "* ", "+ "] where s.hasPrefix(p) { return String(s.dropFirst(p.count)) }
        return nil
    }
}

// MARK: - Models picker (warm, flat)

struct ModelPickerView: View {
    @ObservedObject var models: ModelManager
    @Environment(\.dismiss) private var dismiss
    @State private var importing = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let status = models.importStatus {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(status).font(.callout).foregroundStyle(Theme.textSecondary)
                        }
                        .padding(.horizontal, 4)
                    }
                    if case .failed(let msg) = models.state {
                        Text(msg).font(.caption).foregroundStyle(Theme.accent)
                    }

                    Text("MODELS").font(.caption.weight(.semibold)).foregroundStyle(Theme.textSecondary)
                        .padding(.top, 4)
                    ForEach(models.available) { ref in
                        Button { Task { await models.load(ref) } } label: { row(ref) }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if !ref.isBundled {
                                    Button(role: .destructive) { models.delete(ref) } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                    }

                    Button { importing = true } label: {
                        HStack {
                            Image(systemName: "square.and.arrow.down")
                            Text("Import a .gguf model")
                        }
                        .font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 14).padding(.vertical, 13)
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Theme.border, lineWidth: 1))
                    }
                    .padding(.top, 6)

                    Text("Import any GGUF model from Files, iCloud, or AirDrop. It's copied into the app and works offline.")
                        .font(.caption).foregroundStyle(Theme.textSecondary).padding(.top, 2)
                }
                .padding(18)
            }
            .background(Theme.bg)
            .navigationTitle("Models")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data],
                          allowsMultipleSelection: false) { result in
                if case .success(let urls) = result, let u = urls.first { models.importModel(from: u) }
            }
        }
        .tint(Theme.accent)
    }

    @ViewBuilder private func row(_ ref: ModelRef) -> some View {
        let isLoaded = models.loadedName == ref.name
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(ref.name).foregroundStyle(Theme.textPrimary)
                Text("\(ref.sizeMB) MB\(ref.isBundled ? " · bundled" : "")")
                    .font(.caption).foregroundStyle(Theme.textSecondary)
            }
            Spacer()
            if models.state == .loading(ref.name) {
                ProgressView().controlSize(.small)
            } else if isLoaded {
                Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isLoaded ? Theme.surface : Color.clear,
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}
