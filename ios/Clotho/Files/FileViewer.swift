import ClothoKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// One file on a machine: syntax-tinted read-only code/text view by default with explicit `Edit` toggle,
/// true pinch-to-zoom & double-tap `UIScrollView` image viewer, or its details and download.
struct FileViewer: View {
    let connection: MachineConnection
    @State private var entry: FileEntry
    @State private var content: Content = .loading
    @State private var text = ""
    @State private var savedText = ""
    @State private var isEditing = false
    @State private var saving = false
    @State private var conflict = false
    @State private var error: String?
    @ObservedObject private var transfers = TransferCenter.shared

    /// Larger files open as details only: reading them whole over SSH (and cellular) isn't a preview.
    static let textLimit: UInt64 = 2 << 20
    static let imageLimit: UInt64 = 32 << 20

    enum Content {
        case loading, text, image(UIImage), details(String?)
    }

    init(connection: MachineConnection, entry: FileEntry) {
        self.connection = connection
        _entry = State(initialValue: entry)
    }

    private var edited: Bool { text != savedText }
    private var isTextContent: Bool { if case .text = content { return true } else { return false } }

    var body: some View {
        Group {
            switch content {
            case .loading:
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .text:
                if isEditing {
                    TextEditor(text: $text)
                        .font(.system(size: 13, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .scrollContentBackground(.hidden)
                        .background(Color(Theme.background))
                        .accessibilityIdentifier("fileText")
                } else {
                    ReadOnlyCodeView(text: text, path: entry.path)
                        .background(Color(Theme.background))
                        .accessibilityIdentifier("fileReadOnlyText")
                }
            case .image(let image):
                ZoomableImageView(image: image)
                    .background(Color(.systemBackground))
                    .accessibilityIdentifier("zoomableImageView")
            case .details(let note):
                details(note)
            }
        }
        .navigationTitle(entry.name + (edited ? " •" : ""))
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(edited)
        .toolbar {
            if edited {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Revert") {
                        text = savedText
                        isEditing = false
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(saving ? "Saving…" : "Save") { save(force: false) }.disabled(saving)
                }
            } else if isEditing {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { isEditing = false }
                        .accessibilityIdentifier("doneEditingFileButton")
                }
            } else {
                ToolbarItemGroup(placement: .primaryAction) {
                    if isTextContent {
                        Button("Edit") { isEditing = true }
                            .accessibilityIdentifier("editFileButton")
                    }
                    Menu {
                        Button { transfers.download([entry], from: connection) } label: { Label("Download", systemImage: "square.and.arrow.down") }
                        Button { UIPasteboard.general.string = entry.path } label: { Label("Copy path", systemImage: "doc.on.doc") }
                        Button { Task { await load() } } label: { Label("Reload", systemImage: "arrow.clockwise") }
                    } label: {
                        Label("File actions", systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) { TransferBar(machine: connection.machine.id) }
        .task { await load() }
        .confirmationDialog("“\(entry.name)” changed on \(connection.machine.displayName) since you opened it.",
                            isPresented: $conflict, titleVisibility: .visible) {
            Button("Overwrite with mine", role: .destructive) { save(force: true) }
            Button("Discard mine and reload") { Task { await load() } }
        }
        .alert("Clotho", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func details(_ note: String?) -> some View {
        List {
            Section {
                LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(entry.size), countStyle: .file))
                LabeledContent("Modified", value: entry.modified.formatted(date: .abbreviated, time: .standard))
                LabeledContent("Permissions", value: String(entry.mode & 0o7777, radix: 8))
                if let target = entry.target { LabeledContent("Link to", value: target) }
                Text(entry.path).font(.caption.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
            } footer: {
                if let note { Text(note) }
            }
            Section {
                Button { transfers.download([entry], from: connection) } label: { Label("Download", systemImage: "square.and.arrow.down") }
            }
        }
    }

    private func load() async {
        do {
            let files = try await FolderModel.backend(connection) { _ in }
            let stat = try await files.stat(entry.path)
            entry = stat
            let type = UTType(filenameExtension: (stat.name as NSString).pathExtension)
            if type?.conforms(to: .image) == true, stat.size <= Self.imageLimit {
                let data = try await Self.readAll(stat, files)
                content = UIImage(data: data).map(Content.image) ?? .details("Not an image this iPhone can show.")
            } else if stat.text == true, stat.size <= Self.textLimit {
                let data = try await Self.readAll(stat, files)
                guard let string = String(data: data, encoding: .utf8) else {
                    content = .details("Not UTF-8 text.")
                    return
                }
                text = string
                savedText = string
                isEditing = false
                content = .text
            } else if stat.text == true || type?.conforms(to: .image) == true {
                content = .details("Too large to preview here. Download it to open it.")
            } else {
                content = .details(nil)
            }
        } catch {
            content = .details(error.localizedDescription)
        }
    }

    private static func readAll(_ entry: FileEntry, _ files: FileBackend) async throws -> Data {
        let stream = try await files.read(entry.path, options: FileReadOptions(expectSize: entry.size, expectMtimeNs: entry.mtimeNs))
        var data = Data(capacity: Int(entry.size))
        for try await chunk in stream.data { data.append(chunk) }
        return data
    }

    /// Writes the text back atomically. Unless forced, only if nobody changed the file since it was loaded.
    private func save(force: Bool) {
        saving = true
        let data = Data(text.utf8), saved = text, entry = entry
        Task {
            defer { saving = false }
            do {
                let files = try connection.fileBackend()
                var options = FileWriteOptions(size: UInt64(data.count), overwrite: true)
                options.expectMtimeNs = force ? nil : entry.mtimeNs
                self.entry = try await files.write(entry.path, options: options, source: DataSource(data: data)) { _ in }
                savedText = saved
                isEditing = false
            } catch where error.fileErrorCode == .conflict {
                conflict = true
            } catch {
                self.error = "Saving failed: \(error.localizedDescription)"
            }
        }
    }
}

/// Read-only syntax-tinted code/text viewer backed by `ClothoKit.DiffSyntaxTokenizer` (post-`DiffText.display`),
/// keeping the keyboard away during browsing and allowing text selection.
struct ReadOnlyCodeView: View {
    let text: String
    let path: String

    private var lines: [String] {
        text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    }

    private var gutterWidth: CGFloat {
        let digits = max(2, String(lines.count).count)
        return CGFloat(digits) * 8 + 10
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { index, line in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(index + 1)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .frame(width: gutterWidth, alignment: .trailing)
                                .accessibilityHidden(true)
                            Text(DiffLineFormatter.attributed(line: line, path: path))
                                .font(.system(size: 13, design: .monospaced))
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 10)
                    }
                }
                .padding(.vertical, 10)
                .frame(minWidth: proxy.size.width, alignment: .leading)
            }
        }
    }
}

/// Real `UIScrollView`-backed pinch-to-zoom (1x…6x) and double-tap zoom image viewer.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = ZoomScrollView()
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 6.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.delegate = context.coordinator

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scrollView.imageView = imageView
        scrollView.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        scrollView.addGestureRecognizer(doubleTap)

        return scrollView
    }

    func updateUIView(_ scrollView: UIScrollView, context: Context) {
        guard let imageView = context.coordinator.imageView else { return }
        if imageView.image !== image {
            imageView.image = image
            scrollView.setZoomScale(1.0, animated: false)
            scrollView.setNeedsLayout()
        }
    }

    final class ZoomScrollView: UIScrollView {
        weak var imageView: UIImageView?
        private var lastBoundsSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let imageView, bounds.width > 0, bounds.height > 0 else { return }
            if bounds.size != lastBoundsSize {
                lastBoundsSize = bounds.size
                setZoomScale(1.0, animated: false)
                imageView.frame = bounds
                contentSize = bounds.size
            }
            centerImageView()
        }

        func centerImageView() {
            guard let imageView else { return }
            let offsetX = max((bounds.width - contentSize.width) * 0.5, 0)
            let offsetY = max((bounds.height - contentSize.height) * 0.5, 0)
            imageView.center = CGPoint(x: contentSize.width * 0.5 + offsetX, y: contentSize.height * 0.5 + offsetY)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: ZoomScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView as? ZoomScrollView)?.centerImageView()
        }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scrollView, let imageView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = gesture.location(in: imageView)
                let targetScale: CGFloat = 2.5
                let width = scrollView.bounds.width / targetScale
                let height = scrollView.bounds.height / targetScale
                let rect = CGRect(x: point.x - width * 0.5, y: point.y - height * 0.5, width: width, height: height)
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}

/// Bytes in memory as a write's data.
struct DataSource: FileDataSource {
    let data: Data
    var size: UInt64 { UInt64(data.count) }
    var fingerprint: String { "\(data.count):\(data.hashValue)" }

    func open(at offset: UInt64) async throws -> AsyncThrowingStream<Data, Error> {
        let rest = data.dropFirst(Int(offset))
        return AsyncThrowingStream { continuation in
            var start = rest.startIndex
            while start < rest.endIndex {
                let end = min(start + (64 << 10), rest.endIndex)
                continuation.yield(Data(rest[start..<end]))
                start = end
            }
            continuation.finish()
        }
    }
}
