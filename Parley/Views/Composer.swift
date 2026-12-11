import ParleyCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Where you type: the system keyboard, with its suggestions and dictation. Paste or pick
/// images to send them to Claude with the message.
struct Composer: View {
    @Bindable var session: ChatSession
    @State private var pickedPhotos: [PhotosPickerItem] = []
    @State private var showingPhotos = false
    @State private var showingFiles = false
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 8) {
            if !matchingCommands.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    ParleyGlassGroup(spacing: 8) {
                        HStack(spacing: 8) {
                            ForEach(matchingCommands) { command in
                                Button("/" + command.name) {
                                    session.draft = "/" + command.name + " "
                                }
                                .buttonStyle(.parleyGlass)
                                .accessibilityHint(command.description)
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
            }
            if !session.files.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(session.files) { file in
                            FileChip(file: file) { session.removeFile(file) }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            if let progress = session.uploadProgress {
                ProgressView(value: progress) { Text("Sending files…").font(.caption) }
                    .padding(.horizontal, 16)
            }
            if !session.attachments.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(session.attachments) { attachment in
                            AttachmentThumbnail(attachment: attachment, size: 64)
                                .overlay(alignment: .topTrailing) {
                                    Button("Remove", systemImage: "xmark.circle.fill") {
                                        session.attachments.removeAll { $0.id == attachment.id }
                                    }
                                    .labelStyle(.iconOnly)
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                                    .padding(3)
                                }
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
            ParleyGlassGroup(spacing: 10) {
                HStack(alignment: .bottom, spacing: 10) {
                    Menu {
                        Button("Photos", systemImage: "photo.on.rectangle") { showingPhotos = true }
                        Button("Files", systemImage: "folder") { showingFiles = true }
                    } label: {
                        Label("Add Photos or Files", systemImage: "plus")
                            .labelStyle(.iconOnly)
                            .font(.body.weight(.semibold))
                            .frame(width: 26, height: 26)
                    }
                    .buttonStyle(.parleyGlass)
                    .buttonBorderShape(.circle)

                    ComposerField(text: $session.draft, placeholder: "Message Claude") { images in
                        session.addImages(images)
                    }
                    .parleyGlass(interactive: true, in: .rect(cornerRadius: 22))

                    if session.isWorking && session.draft.isEmpty && session.attachments.isEmpty {
                        Button("Stop", systemImage: "stop.fill") {
                            Task { await session.interrupt() }
                        }
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .buttonStyle(.parleyGlassProminent)
                        .buttonBorderShape(.circle)
                        .tint(.red)
                    } else {
                        Button("Send", systemImage: "arrow.up") {
                            Task { await session.sendDraft() }
                        }
                        .labelStyle(.iconOnly)
                        .font(.body.weight(.semibold))
                        .frame(width: 26, height: 26)
                        .buttonStyle(.parleyGlassProminent)
                        .buttonBorderShape(.circle)
                        .disabled(!session.canSend)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }
        }
        .photosPicker(isPresented: $showingPhotos, selection: $pickedPhotos, maxSelectionCount: 10, matching: .images)
        .fileImporter(isPresented: $showingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): session.addFiles(urls)
            case .failure(let error): session.notice("Couldn't open that file: \(error.localizedDescription)")
            }
        }
        // Drop images or files here, as from Files or Safari beside Parley.
        .onDrop(of: [.item], isTargeted: $dropTargeted) { providers in
            for provider in providers { receive(provider) }
            return !providers.isEmpty
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 22).strokeBorder(.tint, lineWidth: 2).padding(4)
            }
        }
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task {
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) {
                        session.addImageData(data)
                    }
                }
            }
        }
    }

    /// Takes a dropped item: a picture goes in as an image, anything else as a file.
    private func receive(_ provider: NSItemProvider) {
        let name = provider.suggestedName
        let isImage = provider.hasItemConformingToTypeIdentifier(UTType.image.identifier)
            && !provider.hasItemConformingToTypeIdentifier(UTType.pdf.identifier)
        if isImage {
            _ = provider.loadDataRepresentation(for: .image) { data, _ in
                guard let data else { return }
                Task { @MainActor in session.addImageData(data) }
            }
            return
        }
        let type = provider.registeredContentTypes.first ?? .data
        _ = provider.loadFileRepresentation(for: type, openInPlace: false) { url, _, _ in
            // The file is only there until this returns: copy it now.
            guard let url else { return }
            let holding = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var filename = name ?? url.lastPathComponent
            if name != nil, let ext = type.preferredFilenameExtension, !filename.hasSuffix("." + ext) {
                filename += "." + ext
            }
            let copy = holding.appendingPathComponent(FileAttachment.safeName(filename))
            guard (try? FileManager.default.createDirectory(at: holding, withIntermediateDirectories: true)) != nil,
                (try? FileManager.default.copyItem(at: url, to: copy)) != nil
            else { return }
            Task { @MainActor in
                session.addFiles([copy])
                try? FileManager.default.removeItem(at: holding)
            }
        }
    }

    private var matchingCommands: [SlashCommand] {
        let draft = session.draft
        guard draft.hasPrefix("/"), !draft.contains(" ") else { return [] }
        let typed = draft.dropFirst().lowercased()
        return session.transcript.slashCommands
            .filter { typed.isEmpty || $0.name.lowercased().hasPrefix(typed) }
            .prefix(12)
            .map { $0 }
    }
}

/// A file waiting to be sent: its name and size, and a button to take it out.
private struct FileChip: View {
    let file: FileAttachment
    let remove: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "doc.zipper".withFallback(for: file.name))
                .font(.title3)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name).font(.subheadline).lineLimit(1).truncationMode(.middle)
                Text(file.size.formatted(.byteCount(style: .file))).font(.caption).foregroundStyle(.secondary)
            }
            Button("Remove", systemImage: "xmark.circle.fill", action: remove)
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
        }
        .frame(maxWidth: 240)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.fill.tertiary, in: .rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
    }
}

private extension String {
    /// A zipper icon for archives, else a plain document.
    func withFallback(for name: String) -> String {
        let archive = ["zip", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar"]
        return archive.contains((name as NSString).pathExtension.lowercased()) ? self : "doc"
    }
}

/// A square preview of an image; tap to see it whole.
struct AttachmentThumbnail: View {
    let attachment: ImageAttachment
    var size: CGFloat = 120
    @State private var showsFull = false

    var body: some View {
        if let image = UIImage(data: attachment.data) {
            Button {
                showsFull = true
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(.rect(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Image")
            .fullScreenCover(isPresented: $showsFull) {
                ImageViewer(image: image)
            }
        }
    }
}

/// An image filling the screen, to zoom into and share.
private struct ImageViewer: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1

    var body: some View {
        NavigationStack {
            GeometryReader { geometry in
                ScrollView([.horizontal, .vertical]) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geometry.size.width * zoom)
                        .frame(minHeight: geometry.size.height)
                }
                .defaultScrollAnchor(.center)
            }
            .gesture(MagnifyGesture().onChanged { value in zoom = min(max(value.magnification, 1), 6) })
            .background(.black)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Done", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: Image(uiImage: image), preview: SharePreview("Image", image: Image(uiImage: image)))
                }
            }
        }
    }
}
