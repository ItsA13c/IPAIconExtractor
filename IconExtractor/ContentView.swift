import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct ContentView: View {
    @State private var showingImporter = false
    @State private var isExtracting = false
    @State private var result: IconExtractionResult?
    @State private var errorMessage: String?

    private var allowedContentTypes: [UTType] {
        var types: [UTType] = [.data, .zip]
        if let ipa = UTType(filenameExtension: "ipa") {
            types.insert(ipa, at: 0)
        }
        return types
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Extract Full-Quality IPA Icons", systemImage: "square.stack.3d.up.fill")
                            .font(.headline)
                            .foregroundStyle(.tint)
                        Text("Pick an .ipa file (or open one with “Open in IconExtractor” from Files). All full-resolution icons are exported as lossless PNGs.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text("Saved to: Files → On My iPhone → IconExtractor as icon-1.png, icon-2.png, …")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

                    Button {
                        showingImporter = true
                    } label: {
                        HStack {
                            if isExtracting {
                                ProgressView()
                                    .tint(.white)
                            } else {
                                Image(systemName: "folder.badge.plus")
                            }
                            Text(isExtracting ? "Extracting icons…" : "Select IPA File")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(isExtracting)

                    if let errorMessage = errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline)
                            .foregroundStyle(.red)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    }

                    if let result = result {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\(result.icons.count) icons extracted from \(result.sourceName)")
                                        .font(.headline)
                                    Text("Saved in Files → On My iPhone → IconExtractor")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                            }

                            HStack(spacing: 12) {
                                Button {
                                    openInFilesApp()
                                } label: {
                                    Label("Open in Files", systemImage: "folder")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .buttonStyle(.bordered)

                                ShareLink(items: result.icons.map { $0.fileURL }) {
                                    Label("Share All", systemImage: "square.and.arrow.up")
                                        .font(.subheadline.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))

                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 12)], spacing: 12) {
                            ForEach(result.icons) { icon in
                                ShareLink(item: icon.fileURL) {
                                    IconCard(icon: icon)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("IconExtractor")
            .fileImporter(
                isPresented: $showingImporter,
                allowedContentTypes: allowedContentTypes,
                allowsMultipleSelection: false
            ) { response in
                switch response {
                case .success(let urls):
                    if let url = urls.first {
                        runExtraction(from: url)
                    }
                case .failure(let error):
                    errorMessage = error.localizedDescription
                }
            }
            .onOpenURL { url in
                runExtraction(from: url)
            }
        }
    }

    private func runExtraction(from url: URL) {
        guard !isExtracting else { return }
        isExtracting = true
        errorMessage = nil

        Task {
            do {
                let extracted = try await Task.detached(priority: .userInitiated) {
                    try IconExtractorEngine.extract(from: url)
                }.value
                await MainActor.run {
                    self.result = extracted
                    self.isExtracting = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = error.localizedDescription
                    self.isExtracting = false
                }
            }
        }
    }

    private func openInFilesApp() {
        if let docs = result?.documentsURL,
           let directURL = URL(string: "shareddocuments://" + docs.path) {
            UIApplication.shared.open(directURL, options: [:]) { success in
                if !success, let fallback = URL(string: "shareddocuments://") {
                    UIApplication.shared.open(fallback)
                }
            }
        } else if let fallback = URL(string: "shareddocuments://") {
            UIApplication.shared.open(fallback)
        }
    }
}

private struct IconCard: View {
    let icon: ExtractedIcon
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 12)
                    .fill(Color(.tertiarySystemBackground))
                if let image = image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(6)
                } else {
                    ProgressView()
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))

            Text(icon.fileName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
            Text("\(icon.pixelWidth)×\(icon.pixelHeight)")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
        .task {
            let url = icon.fileURL
            let loaded = await Task.detached(priority: .utility) {
                UIImage(contentsOfFile: url.path)
            }.value
            self.image = loaded
        }
    }
}

#Preview {
    ContentView()
}
