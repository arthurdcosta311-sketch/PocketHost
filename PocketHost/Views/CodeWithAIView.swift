//
//  CodeWithAIView.swift
//  PocketHost
//
//  Code with AI: a local coding model that writes websites from a chat, and an
//  image mode that draws with the Stable Diffusion model the user picks.
//

import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CodeWithAIView: View {
    @EnvironmentObject private var store: HostingStore
    @EnvironmentObject private var router: AppRouter

    @StateObject private var chat = LlamaEngine()
    @StateObject private var images = ImageEngine()
    @StateObject private var projects = AIProjectStore()

    @State private var mode: Mode = .code
    @State private var lines: [ChatLine] = []
    @State private var draft = ""
    @State private var attachments: [Attachment] = []
    @State private var showingImporter = false
    @State private var showingModelImporter = false
    @State private var selectedProjectID: UUID?
    @State private var imagePrompt = ""
    @State private var generatedImage: URL?
    @State private var banner: String?

    enum Mode: String, CaseIterable, Identifiable {
        case code = "Code"
        case images = "Images"

        var id: String { rawValue }
    }

    private var selectedProject: AIProject? {
        projects.projects.first { $0.id == selectedProjectID }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Mode", selection: $mode) {
                    ForEach(Mode.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)

                if mode == .code {
                    codeContent
                } else {
                    imageContent
                }
            }
            .navigationTitle("Code with AI")
            .navigationBarTitleDisplayMode(.inline)
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleImport(result)
            }
            .fileImporter(
                isPresented: $showingModelImporter,
                allowedContentTypes: [UTType(filenameExtension: "gguf") ?? .data],
                allowsMultipleSelection: false
            ) { result in
                handleModelImport(result)
            }
            .overlay(alignment: .bottom) { bannerView }
            .task(id: banner) {
                guard banner != nil else { return }
                try? await Task.sleep(for: .seconds(2.8))
                withAnimation { banner = nil }
            }
        }
    }

    // MARK: - Code

    private var codeContent: some View {
        VStack(spacing: 0) {
            modelCard
                .padding(.horizontal, 18)
                .padding(.top, 4)

            if !projects.projects.isEmpty { projectTabs }

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if lines.isEmpty { emptyState }
                        ForEach(lines) { line in
                            bubble(for: line)
                        }
                        if !chat.partialReply.isEmpty {
                            Text(chat.partialReply)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .id("partial")
                        }
                    }
                    .padding(18)
                }
                .onChange(of: lines.count) { _, _ in
                    if let last = lines.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            inputBar
        }
    }

    /// The coding model is the user's own file: they pick a .gguf from Files and
    /// it runs here. Nothing is downloaded, and nothing refuses a large one.
    private var modelCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Coding model")
                .font(.subheadline.weight(.semibold))

            HStack {
                Text(chat.statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    showingModelImporter = true
                } label: {
                    Label(chat.isLoaded ? "Loaded" : "Choose GGUF", systemImage: chat.isLoaded ? "checkmark.circle" : "brain")
                }
                .buttonStyle(.bordered)
                .disabled(chat.isBusy)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Code with AI", systemImage: "brain")
                .font(.subheadline.weight(.semibold))
            Text("Choose your own .gguf coding model above, then describe a website and the model writes its HTML, CSS and JavaScript.")
            Text("Attach files with the paperclip to change them. A reply that writes site files gets a Run in PocketHost button, which saves it as a project tab.")
                .font(.footnote)
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var projectTabs: some View {
        VStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(projects.projects) { project in
                        let selected = project.id == selectedProjectID
                        Button {
                            selectedProjectID = project.id
                        } label: {
                            Text(project.name)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Capsule().fill(selected ? Color.accentColor : Color(.tertiarySystemFill)))
                                .foregroundStyle(selected ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 18)
            }

            if let project = selectedProject {
                HStack {
                    Text(project.folder)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Open") { open(project) }
                    Button("Delete", role: .destructive) { delete(project) }
                }
                .padding(.horizontal, 18)
            }
        }
        .padding(.vertical, 8)
    }

    private func bubble(for line: ChatLine) -> some View {
        VStack(alignment: line.isUser ? .trailing : .leading, spacing: 8) {
            Text(line.text)
                .textSelection(.enabled)
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(line.isUser ? Color.accentColor.opacity(0.18) : Color(.secondarySystemGroupedBackground))
                )

            if !line.files.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(line.files, id: \.path) { file in
                        Label(file.path, systemImage: "doc.text")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        runInPocketHost(line.files)
                    } label: {
                        Label("Run in PocketHost", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: line.isUser ? .trailing : .leading)
    }

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(chat.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)

            if !attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(attachments) { file in
                            Button {
                                attachments.removeAll { $0.id == file.id }
                            } label: {
                                Label(file.name, systemImage: "xmark.circle")
                                    .font(.caption)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Capsule().fill(Color(.tertiarySystemFill)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    showingImporter = true
                } label: {
                    Image(systemName: "paperclip")
                        .font(.title3)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("Attach files")

                TextField("Describe a website or ask for a change", text: $draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)

                Button {
                    send()
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .disabled(!canSend)
                .accessibilityLabel("Send")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var canSend: Bool {
        let typed = !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return !chat.isBusy && (typed || !attachments.isEmpty)
    }

    // MARK: - Images

    private var imageContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Picker("Model", selection: $images.preset) {
                    ForEach(ImageEngine.choices, id: \.self) { preset in
                        Text(ImageEngine.title(for: preset)).tag(preset)
                    }
                }
                .disabled(images.isWorking)

                Text(images.isWorking
                     ? images.status
                     : (images.isDownloaded(images.preset) ? "Model on this phone" : "Model downloads when you draw"))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                TextField("Describe the picture", text: $imagePrompt, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.roundedBorder)

                Button {
                    generate()
                } label: {
                    Label("Generate image", systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(images.isWorking || imagePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let url = generatedImage, let picture = UIImage(contentsOfFile: url.path) {
                    Image(uiImage: picture)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                Text("The chosen model downloads on its own the first time you draw with it. Pictures are saved to the images folder in Files and served by PocketHost.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(18)
        }
    }

    // MARK: - Actions

    private func send() {
        let typed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = attachments.map { "File \($0.name):\n```\n\($0.text)\n```" }
        let shown = typed.isEmpty
            ? "Attached \(attachments.map(\.name).joined(separator: ", "))"
            : typed

        lines.append(ChatLine(isUser: true, text: shown, files: []))
        draft = ""
        attachments = []

        Task {
            do {
                guard chat.isLoaded else {
                    banner = "Choose a .gguf coding model first."
                    return
                }
                let reply = try await chat.reply(to: typed, attached: context)
                let parsed = CodeFileParser.parse(reply)
                lines.append(ChatLine(isUser: false, text: parsed.prose, files: parsed.files))
            } catch {
                banner = error.localizedDescription
            }
        }
    }

    private func handleModelImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            banner = error.localizedDescription
        case .success(let urls):
            guard let url = urls.first else { return }
            Task { await chat.adopt(url: url) }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            banner = error.localizedDescription
        case .success(let urls):
            for url in urls {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }

                guard let text = try? String(contentsOf: url, encoding: .utf8) else {
                    banner = "\(url.lastPathComponent) is not a text file."
                    continue
                }
                attachments.append(Attachment(name: url.lastPathComponent, text: String(text.prefix(40_000))))
            }
        }
    }

    private func runInPocketHost(_ files: [CodeFile]) {
        let request = lines.last(where: { $0.isUser })?.text ?? "Website"
        do {
            let project = try projects.run(
                files,
                name: String(request.prefix(40)),
                existing: selectedProject,
                store: store.files
            )
            selectedProjectID = project.id
            if store.isRunning {
                open(project)
            } else {
                banner = "Saved to \(project.folder). Start the server to open it."
            }
        } catch {
            banner = error.localizedDescription
        }
    }

    private func open(_ project: AIProject) {
        guard store.isRunning,
              let url = URL(string: "http://localhost:\(store.port)/\(project.folder)/") else {
            banner = "Start the server to open \(project.name)."
            return
        }
        router.openInBrowser(url)
    }

    private func delete(_ project: AIProject) {
        do {
            try projects.delete(project, store: store.files)
            selectedProjectID = nil
        } catch {
            banner = error.localizedDescription
        }
    }

    private func generate() {
        let prompt = imagePrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = store.files.root.appendingPathComponent("images", isDirectory: true)
        Task {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                generatedImage = try await images.generate(prompt: prompt, into: folder)
            } catch {
                banner = error.localizedDescription
            }
        }
    }

    @ViewBuilder
    private var bannerView: some View {
        if let banner {
            Text(banner)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(Capsule().fill(.thinMaterial))
                .padding(.bottom, 12)
                .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

struct ChatLine: Identifiable {
    let id = UUID()
    let isUser: Bool
    let text: String
    let files: [CodeFile]
}

struct Attachment: Identifiable {
    let id = UUID()
    let name: String
    let text: String
}
