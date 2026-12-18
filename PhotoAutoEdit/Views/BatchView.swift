import Photos
import PhotosUI
import SwiftUI

/// Edits several photos at once with the user's MyTune, then saves or shares them all.
struct BatchView: View {
    let items: [PhotosPickerItem]
    let recipe: EditRecipe

    private struct Edited: Identifiable {
        let id = UUID()
        var thumbnail: UIImage?
        var file: URL?
    }

    @State private var results: [Edited] = []
    @State private var done = 0
    @State private var isSaving = false
    @State private var message: String?
    @State private var shareFiles: [URL]?

    private var finished: Bool { done == items.count }
    private var files: [URL] { results.compactMap(\.file) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if finished {
                    Label("\(files.count) photo\(files.count == 1 ? "" : "s") edited with your MyTune", systemImage: "checkmark.circle.fill")
                        .font(.headline)
                        .foregroundStyle(Theme.blush)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Editing photo \(min(done + 1, items.count)) of \(items.count)…").font(.headline)
                        ProgressView(value: Double(done), total: Double(max(items.count, 1)))
                            .tint(Theme.blush)
                    }
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 6)], spacing: 6) {
                    ForEach(results) { result in
                        // A square tile; the photo fills it without spilling over its neighbours.
                        Color.secondary.opacity(0.15)
                            .frame(height: 120)
                            .overlay {
                                if let thumbnail = result.thumbnail {
                                    Image(uiImage: thumbnail).resizable().scaledToFill()
                                } else {
                                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    ForEach(0..<max(0, items.count - results.count), id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.15)).frame(height: 120)
                            .overlay(ProgressView())
                    }
                }
                if finished && results.contains(where: { $0.file == nil }) {
                    Text("Some photos couldn't be opened and were skipped.").font(.footnote).foregroundStyle(.secondary)
                }
                if finished && !files.isEmpty {
                    Button {
                        saveAll()
                    } label: {
                        Label(isSaving ? "Saving…" : "Save all to Photos", systemImage: "square.and.arrow.down")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.blush)
                    .controlSize(.large)
                    .disabled(isSaving)
                    Button {
                        shareFiles = files
                    } label: {
                        Label("Share all", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding()
        }
        .background(Theme.paper)
        .navigationTitle("Several photos")
        .navigationBarTitleDisplayMode(.inline)
        .task { await editAll() }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { shareFiles != nil }, set: { if !$0 { shareFiles = nil } })) {
            ShareSheet(items: shareFiles ?? [])
        }
    }

    /// One photo after another, so memory stays low even for many photos.
    private func editAll() async {
        guard results.isEmpty else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("MyTune-batch-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, item) in items.enumerated() {
            var edited = Edited()
            if let data = try? await item.loadTransferable(type: Data.self), let image = UIImage(data: data) {
                let upright = image.resized(maxSide: 4096)
                let url = folder.appendingPathComponent(String(format: "MyTune-%02d.jpg", index + 1))
                let recipe = recipe
                let ok = await Task.detached(priority: .userInitiated) { () -> Bool in
                    guard let cg = upright.cgImage else { return false }
                    let result = AutoEditor.edit(cg, recipe: recipe)
                    return AutoEditor.writeJPEG(result.image, to: url)
                }.value
                if ok {
                    edited.file = url
                    edited.thumbnail = UIImage(contentsOfFile: url.path)?.resized(maxSide: 300)
                }
            }
            results.append(edited)
            done = index + 1
        }
    }

    private func saveAll() {
        isSaving = true
        let files = files
        Task {
            let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            guard status == .authorized || status == .limited else {
                message = "MyTune needs permission to add photos. You can allow it in Settings."
                isSaving = false
                return
            }
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for file in files {
                        PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil)
                    }
                }
                message = "Saved \(files.count) photo\(files.count == 1 ? "" : "s") to your Photos."
            } catch {
                message = "Sorry, the photos couldn't be saved."
            }
            isSaving = false
        }
    }
}

/// The iPhone share sheet (Instagram, WhatsApp, AirDrop, …).
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
