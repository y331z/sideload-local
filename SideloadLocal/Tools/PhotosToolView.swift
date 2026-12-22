import SwiftUI
import Photos
import PhotosUI
import ImageIO
import UniformTypeIdentifiers

/// Photo prête à partager : sans lieu ni détails de prise de vue, au format et à la taille voulus.
enum PhotoCleaner {
    enum Format: String, CaseIterable, Identifiable {
        case jpeg, heic, png
        var id: String { rawValue }
        var type: UTType { self == .jpeg ? .jpeg : self == .heic ? .heic : .png }
        var title: String { rawValue.uppercased() }
    }

    struct Info {
        var width = 0
        var height = 0
        var hasLocation = false
        var camera: String?
        var date: String?
    }

    static func info(_ url: URL) -> Info {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return Info() }
        let exif = all[kCGImagePropertyExifDictionary] as? [CFString: Any], tiff = all[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        return Info(width: all[kCGImagePropertyPixelWidth] as? Int ?? 0, height: all[kCGImagePropertyPixelHeight] as? Int ?? 0,
                    hasLocation: all[kCGImagePropertyGPSDictionary] != nil,
                    camera: tiff?[kCGImagePropertyTIFFModel] as? String, date: exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
    }

    /// Image redressée, réduite si besoin (`side` : grand côté en pixels, 0 = taille d'origine).
    static func pixels(_ url: URL, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let info = info(url), longest = max(info.width, info.height)
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side == 0 ? longest : min(side, longest)] as CFDictionary)
    }

    /// Réécrit l'image seule : les informations d'origine ne sont pas recopiées.
    static func clean(_ url: URL, format: Format, side: Int, into folder: URL, number: Int) throws -> URL {
        let result = folder.appendingPathComponent("Photo \(number).\(format.type.preferredFilenameExtension ?? "jpg")")
        guard let image = pixels(url, side: side),
              let output = CGImageDestinationCreateWithURL(result as CFURL, format.type.identifier as CFString, 1, nil) else { throw failure }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw failure }
        return result
    }

    /// Une photo par page, au format de la photo.
    static func pdf(_ urls: [URL], side: Int, into folder: URL) throws -> URL {
        let result = folder.appendingPathComponent("Photos.pdf")
        guard let context = CGContext(result as CFURL, mediaBox: nil, nil) else { throw failure }
        for url in urls {
            try autoreleasepool {
                guard let image = pixels(url, side: side == 0 ? 3000 : side) else { throw failure }
                // Grand côté d'une page A4 (842 points).
                let scale = 842 / Double(max(image.width, image.height))
                var page = CGRect(x: 0, y: 0, width: Double(image.width) * scale, height: Double(image.height) * scale)
                context.beginPage(mediaBox: &page)
                context.draw(image, in: page)
                context.endPage()
            }
        }
        context.closePDF()
        return result
    }

    private static var failure: EngineError { EngineError(message: String(localized: "Une photo n'a pas pu être convertie.")) }
}

/// Photo choisie, copiée dans un dossier temporaire.
private struct PickedPhoto: Identifiable {
    let id = UUID()
    let url: URL
    let preview: UIImage?
    let info: PhotoCleaner.Info
}

/// Fichier reçu du sélecteur sans le charger en mémoire.
private struct PhotoFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).\(received.file.pathExtension)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PhotoFile(url: copy)
        }
    }
}

struct PhotosToolView: View {
    @State private var selection: [PhotosPickerItem] = []
    @State private var photos: [PickedPhoto] = []
    @State private var loading = false
    @State private var working = false
    @State private var results: [URL] = []
    @State private var message: String?
    @AppStorage("photoFormat") private var format = PhotoCleaner.Format.jpeg
    @AppStorage("photoSide") private var side = 0

    private var located: Int { photos.filter(\.info.hasLocation).count }

    var body: some View {
        NavigationStack {
            Group {
                if photos.isEmpty && !loading {
                    ContentUnavailableView {
                        Label("Partage sans te dévoiler", systemImage: "photo.fill")
                    } description: {
                        Text("Retire le lieu et les détails de prise de vue, change le format ou la taille, ou réunis des photos dans un PDF. Tout se passe sur l'iPhone, et tes originaux ne changent pas.")
                    } actions: {
                        picker.buttonStyle(.borderedProminent)
                    }
                } else {
                    form
                }
            }
            .navigationTitle("Photos")
            .homeButton()
            .toolbar { if !photos.isEmpty { ToolbarItem(placement: .topBarTrailing) { picker } } }
        }
        .task(id: selection) { await load() }
        .onChange(of: format) { results = [] }
        .onChange(of: side) { results = [] }
        .onDisappear { Self.remove(photos.map(\.url) + results) }
        .alert("Photos", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }

    private var picker: some View {
        PhotosPicker("Choisir des photos", selection: $selection, maxSelectionCount: 30, matching: .images)
    }

    private var form: some View {
        Form {
            Section {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 10) {
                        ForEach(photos) { photo in
                            Image(uiImage: photo.preview ?? UIImage()).resizable().scaledToFill()
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                .overlay(alignment: .bottomTrailing) {
                                    if photo.info.hasLocation {
                                        Image(systemName: "location.fill").font(.caption).foregroundStyle(.white)
                                            .padding(6).background(.black.opacity(0.65), in: Circle()).padding(5)
                                    }
                                }
                                .accessibilityLabel(photo.info.hasLocation ? "Photo avec le lieu" : "Photo sans le lieu")
                        }
                        if loading { ProgressView().frame(width: 96, height: 96) }
                    }
                    .padding(.horizontal, 16)
                }
                .frame(height: 112)
                .listRowInsets(EdgeInsets())
                if photos.count == 1, let info = photos.first?.info {
                    LabeledContent("Taille", value: "\(info.width) × \(info.height)")
                    if let camera = info.camera { LabeledContent("Appareil", value: camera) }
                    if let date = info.date { LabeledContent("Date", value: date) }
                }
            } footer: {
                Text(located == 0 ? "Aucune de ces photos ne contient le lieu de prise de vue." : "\(located) photo(s) contiennent le lieu de prise de vue. Il sera retiré.")
            }
            Section {
                Picker("Format", selection: $format) { ForEach(PhotoCleaner.Format.allCases) { Text($0.title).tag($0) } }
                Picker("Taille", selection: $side) {
                    Text("Taille d'origine").tag(0)
                    Text("Grande (2048 px)").tag(2048)
                    Text("Moyenne (1280 px)").tag(1280)
                }
            } footer: {
                Text("Pour une photo animée, seule la première image est gardée.")
            }
            Section {
                if results.isEmpty {
                    Button { convert(pdf: false) } label: { Label("Nettoyer", systemImage: "sparkles") }.disabled(working || loading)
                    Button { convert(pdf: true) } label: { Label("Réunir dans un PDF", systemImage: "doc.richtext") }.disabled(working || loading)
                    if working { HStack(spacing: 10) { ProgressView(); Text("Conversion…").foregroundStyle(.secondary) } }
                } else {
                    Label("Prêt", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    ShareLink(items: results) { Label("Partager", systemImage: "square.and.arrow.up") }
                    if results.first?.pathExtension != "pdf" {
                        Button { Task { await saveToLibrary() } } label: { Label("Enregistrer dans Photos", systemImage: "square.and.arrow.down") }
                    }
                    Button("Recommencer") { Self.remove(results); results = [] }
                }
            }
        }
    }

    private func load() async {
        guard !selection.isEmpty else { return }
        loading = true
        defer { loading = false }
        Self.remove(photos.map(\.url) + results)
        photos = []
        results = []
        for item in selection {
            guard let file = try? await item.loadTransferable(type: PhotoFile.self) else { continue }
            let photo = await Task.detached(priority: .userInitiated) {
                PickedPhoto(url: file.url, preview: PhotoCleaner.pixels(file.url, side: 300).map { UIImage(cgImage: $0) }, info: PhotoCleaner.info(file.url))
            }.value
            guard !Task.isCancelled else { Self.remove([file.url]); return }
            photos.append(photo)
        }
        if photos.count < selection.count { message = String(localized: "Certaines photos n'ont pas pu être lues.") }
    }

    private func convert(pdf: Bool) {
        working = true
        let urls = photos.map(\.url), format = format, side = side
        Task {
            defer { working = false }
            do {
                results = try await Task.detached(priority: .userInitiated) {
                    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("photos-\(UUID().uuidString)", isDirectory: true)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    if pdf { return [try PhotoCleaner.pdf(urls, side: side, into: folder)] }
                    // Une à la fois : une photo de 48 Mpx prend près de 200 Mo une fois ouverte.
                    return try urls.enumerated().map { index, url in
                        try autoreleasepool { try PhotoCleaner.clean(url, format: format, side: side, into: folder, number: index + 1) }
                    }
                }.value
                Haptics.success()
            } catch { message = error.localizedDescription }
        }
    }

    private func saveToLibrary() async {
        let files = results
        guard await PHPhotoLibrary.requestAuthorization(for: .addOnly) == .authorized else {
            message = String(localized: "Autorise Solo à ajouter des photos dans les réglages d'iOS.")
            return
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for file in files { PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: file, options: nil) }
            }
            message = String(localized: "\(files.count) photo(s) enregistrée(s).")
        } catch { message = error.localizedDescription }
    }

    private static func remove(_ urls: [URL]) { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
}
