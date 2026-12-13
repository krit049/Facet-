// SPDX-License-Identifier: GPL-3.0-only
//
//  IconThemeTool.swift
//  Custom app icons via WebClips + automatic in-place swap in IconState.plist.
//

import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

struct IconThemeTool: View {
    @EnvironmentObject private var model: IconThemeModel
    @EnvironmentObject private var app: AppModel
    @State private var showEditor = false
    @State private var showThemeSheet = false
    @State private var showRepos = false
    @State private var confirmRestoreAll = false

    var body: some View {
        List {
            Section {
                Button {
                    showEditor = true
                } label: {
                    Label(L("Add Custom Icon"), systemImage: "plus.app")
                }
                .disabled(model.busy)
                Button {
                    showThemeSheet = true
                } label: {
                    Label(L("Apply Icon Theme"), systemImage: "square.grid.3x3.square")
                }
                .disabled(model.busy)
                Button {
                    showRepos = true
                } label: {
                    Label(L("Theme Repos"), systemImage: "shippingbox")
                }
                .disabled(model.busy)
            } footer: {
                Text(L("Apply Icon Theme replaces many app icons at once, then needs only one SpringBoard refresh."))
            }

            if !model.records.isEmpty {
                Section(L("Themed Icons")) {
                    ForEach(model.records) { rec in
                        HStack(spacing: 12) {
                            IconThumb(data: IconThemeStore.shared.thumbnailData(for: rec))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rec.title)
                                    .font(.body.weight(.medium))
                                    .lineLimit(1)
                                Text(rec.bundleID)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Button(L("Restore"), role: .destructive) {
                                Task { await model.restore(rec) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(model.busy)
                        }
                        .padding(.vertical, 3)
                    }
                }
            }

            if model.hasLayoutBackup || !model.records.isEmpty {
                Section {
                    Button(role: .destructive) {
                        confirmRestoreAll = true
                    } label: {
                        Label(L("Restore All & Original Layout"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(model.busy)
                }
            }
        }
        .navigationTitle(L("Custom App Icons"))
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.refreshApps() }
        .sheet(isPresented: $showEditor) {
            IconThemeEditorSheet(homeApps: model.homeApps) { bundleID, title, png, hideOriginal in
                Task { await model.apply(bundleID: bundleID, title: title, iconPNG: png, hideOriginal: hideOriginal) }
            }
        }
        .sheet(isPresented: $showThemeSheet) {
            IconThemeBatchSheet(homeApps: model.homeApps) { items, hideOriginal in
                Task { await model.applyTheme(items, hideOriginal: hideOriginal) }
            }
        }
        .modifier(IconThemeStatus(active: !showRepos))
        .navigationDestination(isPresented: $showRepos) { ThemeRepoView() }
        .background(
            Color.clear.alert(L("Restore all custom icons?"), isPresented: $confirmRestoreAll) {
                Button(L("Restore"), role: .destructive) {
                    Task { await model.restoreAll() }
                }
                Button(L("Cancel"), role: .cancel) {}
            } message: {
                Text(L("This removes all Facet WebClips and restores your original Home Screen layout."))
            }
        )
    }
}

private struct IconThumb: View {
    let data: Data?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color(uiColor: .secondarySystemFill))
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "app").foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

// MARK: - Editor & Interactive Square Crop

private struct IconThemeEditorSheet: View {
    let homeApps: [HomeScreenApp]
    let onApply: (String, String, Data, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var bundleID = ""
    @State private var title = ""
    @State private var hideOriginal = true
    @State private var showAppPicker = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var showPhotoPicker = false
    @State private var normalized: UIImage?
    @State private var zoom: CGFloat = 1.0
    @State private var lastZoom: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero
    @State private var viewportSize: CGSize = .zero
    @State private var isInteracting = false
    @State private var rendering = false

    private let minZoom: CGFloat = 1.0
    private let maxZoom: CGFloat = 5.0

    private var canApply: Bool {
        !bundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        normalized != nil && !rendering
    }

    var body: some View {
        NavigationStack {
            List {
                Section(L("Target App")) {
                    if !homeApps.isEmpty {
                        Button {
                            showAppPicker = true
                        } label: {
                            Label(L("Choose from Home Screen"), systemImage: "square.grid.2x2")
                        }
                    }
                    TextField(L("Bundle ID (e.g. com.tencent.xin)"), text: $bundleID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.subheadline.monospaced())
                    TextField(L("Display Name"), text: $title)
                }

                Section {
                    if let img = normalized {
                        HStack {
                            Spacer()
                            GeometryReader { geo in
                                let vp = geo.size
                                ZStack {
                                    Color(uiColor: .secondarySystemBackground)
                                    let base = max(vp.width / img.size.width, vp.height / img.size.height)
                                    let w = img.size.width * base * zoom
                                    let h = img.size.height * base * zoom
                                    Image(uiImage: img)
                                        .resizable()
                                        .frame(width: w, height: h)
                                        .offset(offset)
                                }
                                .frame(width: vp.width, height: vp.height)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: vp.width * 0.225, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: vp.width * 0.225, style: .continuous)
                                        .strokeBorder(Color.primary.opacity(isInteracting ? 0.35 : 0.12), lineWidth: 1)
                                )
                                .contentShape(Rectangle())
                                .gesture(
                                    DragGesture(minimumDistance: 0)
                                        .onChanged { value in
                                            isInteracting = true
                                            let candidate = CGSize(
                                                width: lastOffset.width + value.translation.width,
                                                height: lastOffset.height + value.translation.height
                                            )
                                            offset = clampedOffset(candidate, zoom: zoom, viewport: vp)
                                        }
                                        .onEnded { _ in
                                            lastOffset = offset
                                            isInteracting = false
                                        }
                                )
                                .simultaneousGesture(
                                    MagnificationGesture()
                                        .onChanged { value in
                                            isInteracting = true
                                            let nextZoom = min(maxZoom, max(minZoom, lastZoom * value))
                                            zoom = nextZoom
                                            offset = clampedOffset(offset, zoom: nextZoom, viewport: vp)
                                        }
                                        .onEnded { _ in
                                            lastZoom = zoom
                                            lastOffset = offset
                                            isInteracting = false
                                        }
                                )
                                .onAppear { viewportSize = vp }
                                .onChange(of: vp) { newSize in
                                    viewportSize = newSize
                                    offset = clampedOffset(offset, zoom: zoom, viewport: newSize)
                                    lastOffset = offset
                                }
                            }
                            .frame(width: 180, height: 180)
                            Spacer()
                        }
                        .padding(.vertical, 8)

                        HStack {
                            Text(L("Zoom"))
                            Slider(value: Binding(
                                get: { zoom },
                                set: { next in
                                    zoom = next
                                    lastZoom = next
                                    offset = clampedOffset(offset, zoom: next, viewport: viewportSize)
                                    lastOffset = offset
                                }
                            ), in: minZoom...maxZoom)
                            Text(String(format: "%.1f×", zoom))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .frame(width: 36, alignment: .trailing)
                        }

                        if zoom > 1.001 || offset != .zero {
                            Button(L("Reset Crop")) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    zoom = 1.0; lastZoom = 1.0
                                    offset = .zero; lastOffset = .zero
                                }
                            }
                        }
                    }

                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label(normalized == nil ? L("Choose Icon Image") : L("Change Icon Image"),
                              systemImage: "photo.on.rectangle")
                    }
                } header: {
                    Text(L("Icon Image"))
                } footer: {
                    if normalized != nil {
                        Text(L("Drag to reposition and pinch to zoom."))
                    }
                }

                Section {
                    Toggle(L("Auto-hide original app & replace in place"), isOn: $hideOriginal)
                } footer: {
                    Text(L("Moves the original app icon into the App Library and places the custom icon in its exact Home Screen spot after a SpringBoard refresh."))
                }
            }
            .navigationTitle(L("New Custom Icon"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("Apply")) {
                        guard let img = normalized, !rendering else { return }
                        rendering = true
                        let z = zoom, off = offset, vp = viewportSize
                        let bid = bundleID, name = title, hide = hideOriginal
                        Task {
                            let png = await Task.detached(priority: .userInitiated) {
                                Skins.cropAndRender(img, zoom: z, offset: off,
                                                    viewportSize: vp,
                                                    outputSize: CGSize(width: 256, height: 256))
                            }.value
                            rendering = false
                            if let png {
                                onApply(bid, name, png, hide)
                                dismiss()
                            }
                        }
                    }
                    .fontWeight(.semibold)
                    .disabled(!canApply)
                }
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $pickerItem, matching: .images)
            .onChange(of: pickerItem) { item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        let prep = await Task.detached(priority: .userInitiated) {
                            Skins.normalize(image, maxDimension: 1024)
                        }.value
                        normalized = prep
                        zoom = 1.0; lastZoom = 1.0
                        offset = .zero; lastOffset = .zero
                    }
                    pickerItem = nil
                }
            }
            .sheet(isPresented: $showAppPicker) {
                HomeScreenAppPickerSheet(apps: homeApps) { selected in
                    bundleID = selected.bundleID
                    if title.isEmpty {
                        // Use the concise part after "·" if present, otherwise displayName
                        let parts = selected.displayName.components(separatedBy: " · ")
                        title = parts.last ?? selected.displayName
                    }
                }
            }
        }
    }

    private func clampedOffset(_ proposed: CGSize, zoom: CGFloat, viewport: CGSize) -> CGSize {
        guard let img = normalized,
              img.size.width > 0, img.size.height > 0,
              viewport.width > 0, viewport.height > 0 else { return .zero }
        let base = max(viewport.width / img.size.width, viewport.height / img.size.height)
        let displayedW = img.size.width * base * zoom
        let displayedH = img.size.height * base * zoom
        let maxX = max(0, (displayedW - viewport.width) / 2)
        let maxY = max(0, (displayedH - viewport.height) / 2)
        return CGSize(
            width: min(maxX, max(-maxX, proposed.width)),
            height: min(maxY, max(-maxY, proposed.height))
        )
    }
}

private struct HomeScreenAppPickerSheet: View {
    let apps: [HomeScreenApp]
    let onSelect: (HomeScreenApp) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [HomeScreenApp] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return apps }
        return apps.filter {
            $0.displayName.localizedCaseInsensitiveContains(q) ||
            $0.bundleID.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List(filtered) { app in
                Button {
                    onSelect(app)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(app.displayName).foregroundStyle(.primary)
                        Text(app.bundleID).font(.caption.monospaced()).foregroundStyle(.secondary)
                    }
                }
            }
            .searchable(text: $query, prompt: L("Search apps or Bundle ID"))
            .navigationTitle(L("Home Screen Apps"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Cancel")) { dismiss() }
                }
            }
        }
    }
}

// MARK: - Apply Icon Theme (many icons at once)

private struct BatchIconDraft: Identifiable {
    let id = UUID()
    let image: UIImage
    var bundleID: String
    var title: String
    let sourceName: String
}

private struct DraftRef: Identifiable {
    let id: UUID
}

/// Loads a whole icon pack (a folder or many image files named by Bundle ID,
/// e.g. `com.tencent.xin.png`) or many photos, then applies them in one pass.
struct PreloadedDeb: Identifiable {
    let id = UUID()
    let name: String
    let data: Data
}

private struct IconThemeBatchSheet: View {
    let homeApps: [HomeScreenApp]
    var preloadedDeb: PreloadedDeb? = nil
    let onApply: ([IconThemeStore.BatchItem], Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var drafts: [BatchIconDraft] = []
    @State private var hideOriginal = true
    @State private var showImporter = false
    @State private var showPhotoPicker = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var picking: DraftRef?
    @State private var loading = false
    @State private var rendering = false
    @State private var note: String?
    @State private var packageThemes: [String: [ThemePackage.Icon]] = [:]
    @State private var showThemeChoice = false

    private static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "webp", "gif", "bmp", "tif", "tiff"]
    private static let iconSize = CGSize(width: 256, height: 256)
    private static let debType = UTType(filenameExtension: "deb") ?? .data

    private var readyCount: Int { drafts.filter { !$0.bundleID.isEmpty }.count }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        showImporter = true
                    } label: {
                        Label(L("Import Icon Pack from Files"), systemImage: "folder")
                    }
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Label(L("Choose Several Photos"), systemImage: "photo.stack")
                    }
                } footer: {
                    Text(L("Pick a jailbreak theme (.deb), a folder, or images named by Bundle ID (for example com.tencent.xin.png); icons are matched to your Home Screen apps automatically. Photos need an app assigned to each one."))
                }

                if let note {
                    Section { Text(note).font(.footnote).foregroundStyle(.secondary) }
                }

                if !drafts.isEmpty {
                    Section {
                        ForEach($drafts) { $draft in
                            HStack(spacing: 12) {
                                Image(uiImage: draft.image)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 44, height: 44)
                                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                                VStack(alignment: .leading, spacing: 4) {
                                    TextField(L("Display Name"), text: $draft.title)
                                        .font(.body.weight(.medium))
                                    Button {
                                        picking = DraftRef(id: draft.id)
                                    } label: {
                                        Text(draft.bundleID.isEmpty ? L("Choose App") : draft.bundleID)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(draft.bundleID.isEmpty ? Color.orange : Color.secondary)
                                            .lineLimit(1)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .padding(.vertical, 3)
                        }
                        .onDelete { drafts.remove(atOffsets: $0) }
                    } header: {
                        Text(String(format: L("Icons (%d ready of %d)"), readyCount, drafts.count))
                    } footer: {
                        Text(L("Icons without an app are skipped. Swipe left to remove one."))
                    }
                }

                Section {
                    Toggle(L("Auto-hide original app & replace in place"), isOn: $hideOriginal)
                }
            }
            .overlay { if loading || rendering { ProgressView() } }
            .navigationTitle(L("Apply Icon Theme"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(format: L("Apply All (%d)"), readyCount)) { applyAll() }
                        .fontWeight(.semibold)
                        .disabled(readyCount == 0 || rendering || loading)
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: [.folder, .image, Self.debType, .data],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { importFiles(urls) }
            }
            .confirmationDialog(L("Which theme in this package?"), isPresented: $showThemeChoice,
                                titleVisibility: .visible) {
                ForEach(packageThemes.keys.sorted(), id: \.self) { name in
                    Button(String(format: L("%@ (%d icons)"), name, packageThemes[name]?.count ?? 0)) {
                        let icons = packageThemes[name] ?? []
                        packageThemes = [:]
                        addPackageIcons(icons)
                    }
                }
                Button(L("Cancel"), role: .cancel) { packageThemes = [:] }
            }
            .task {
                guard let deb = preloadedDeb, drafts.isEmpty else { return }
                loading = true
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try ThemePackage.icons(fromDeb: deb.data) }
                }.value
                loading = false
                handlePackageResult(result, name: deb.name)
            }
            .photosPicker(isPresented: $showPhotoPicker, selection: $photoItems,
                          maxSelectionCount: nil, matching: .images)
            .onChange(of: photoItems) { items in
                guard !items.isEmpty else { return }
                importPhotos(items)
                photoItems = []
            }
            .sheet(item: $picking) { ref in
                HomeScreenAppPickerSheet(apps: homeApps) { app in
                    assign(app, to: ref.id)
                }
            }
        }
    }

    // MARK: Loading

    private struct LoadedImage {
        let name: String
        let image: UIImage
        /// Packs and folders only keep icons for apps on the Home Screen.
        let strict: Bool
    }

    private func importFiles(_ urls: [URL]) {
        loading = true
        Task {
            let (images, packageIcons, errors) = await Task.detached(priority: .userInitiated) {
                () -> ([LoadedImage], [ThemePackage.Icon], [String]) in
                var images: [LoadedImage] = []
                var packageIcons: [ThemePackage.Icon] = []
                var errors: [String] = []
                for url in urls {
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if url.pathExtension.lowercased() == "deb" {
                        do {
                            let data = try Data(contentsOf: url)
                            packageIcons += try ThemePackage.icons(fromDeb: data)
                        } catch {
                            errors.append("\(url.lastPathComponent): \(error.localizedDescription)")
                        }
                        continue
                    }
                    var isDir: ObjCBool = false
                    _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                    for file in Self.imageFiles(at: url) {
                        guard let data = try? Data(contentsOf: file),
                              let image = UIImage(data: data) else { continue }
                        images.append(LoadedImage(name: file.deletingPathExtension().lastPathComponent,
                                                  image: Skins.normalize(image, maxDimension: 512),
                                                  strict: isDir.boolValue))
                    }
                }
                return (images, packageIcons, errors)
            }.value

            let added = merge(images)
            loading = false
            var lines: [String] = []
            if !images.isEmpty {
                lines.append(String(format: L("Loaded %d images, %d matched to an app automatically."),
                                    images.count, added))
            }
            lines += errors
            if packageIcons.isEmpty && images.isEmpty && errors.isEmpty {
                lines.append(L("No images were found in what you picked."))
            }
            note = lines.joined(separator: "\n")

            if !packageIcons.isEmpty {
                let byTheme = Dictionary(grouping: packageIcons, by: \.theme)
                if byTheme.count == 1 {
                    addPackageIcons(packageIcons)
                } else {
                    packageThemes = byTheme
                    showThemeChoice = true
                }
            }
        }
    }

    private func handlePackageResult(_ result: Result<[ThemePackage.Icon], Error>, name: String) {
        switch result {
        case .failure(let error):
            note = "\(name): \(error.localizedDescription)"
        case .success(let icons) where icons.isEmpty:
            note = String(format: L("%@ has no app icons (IconBundles)."), name)
        case .success(let icons):
            let byTheme = Dictionary(grouping: icons, by: \.theme)
            if byTheme.count == 1 {
                addPackageIcons(icons)
            } else {
                packageThemes = byTheme
                showThemeChoice = true
            }
        }
    }

    /// Decodes only the icons whose Bundle ID is on the Home Screen.
    private func addPackageIcons(_ icons: [ThemePackage.Icon]) {
        let apps = homeApps
        let wanted = icons.filter { Self.match(fileStem: $0.stem, apps: apps, strict: true) != nil }
        loading = true
        Task {
            let images: [LoadedImage] = await Task.detached(priority: .userInitiated) {
                wanted.compactMap { (icon: ThemePackage.Icon) -> LoadedImage? in
                    guard let image = UIImage(data: icon.data) else { return nil }
                    return LoadedImage(name: icon.stem,
                                       image: Skins.normalize(image, maxDimension: 512),
                                       strict: true)
                }
            }.value
            let added = merge(images)
            loading = false
            let theme = icons.first?.theme ?? ""
            let line = String(format: L("Theme “%@”: %d of %d icons match apps on your Home Screen."),
                              theme, added, icons.count)
            note = [note, line].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
        }
    }

    /// Adds images as drafts; returns how many were matched to an app.
    @discardableResult
    private func merge(_ images: [LoadedImage]) -> Int {
        let apps = homeApps
        var matched = 0
        var seenThisImport = Set<String>()
        for item in images {
            guard let match = Self.match(fileStem: item.name, apps: apps, strict: item.strict) else {
                if !item.strict {
                    drafts.append(BatchIconDraft(image: item.image, bundleID: "",
                                                 title: item.name, sourceName: item.name))
                }
                continue
            }
            let draft = BatchIconDraft(image: item.image, bundleID: match.bundleID,
                                       title: match.title, sourceName: item.name)
            if let i = drafts.firstIndex(where: { $0.bundleID == match.bundleID }) {
                // Same app twice in one import (e.g. @2x and @3x): keep the larger image.
                // An icon from an earlier import is replaced by the new one.
                if !seenThisImport.contains(match.bundleID) || item.image.size.width > drafts[i].image.size.width {
                    drafts[i] = draft
                }
            } else {
                drafts.append(draft)
            }
            if seenThisImport.insert(match.bundleID).inserted { matched += 1 }
        }
        return matched
    }

    private func importPhotos(_ items: [PhotosPickerItem]) {
        loading = true
        Task {
            var added = 0
            for item in items {
                guard let data = try? await item.loadTransferable(type: Data.self),
                      let image = UIImage(data: data) else { continue }
                let prepared = await Task.detached(priority: .userInitiated) {
                    Skins.normalize(image, maxDimension: 512)
                }.value
                drafts.append(BatchIconDraft(image: prepared, bundleID: "", title: "", sourceName: ""))
                added += 1
            }
            loading = false
            note = String(format: L("Added %d photos. Tap “Choose App” under each one."), added)
        }
    }

    private func assign(_ app: HomeScreenApp, to id: UUID) {
        // One icon per app: clear the app from any other row first.
        for i in drafts.indices where drafts[i].bundleID == app.bundleID && drafts[i].id != id {
            drafts[i].bundleID = ""
        }
        guard let i = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[i].bundleID = app.bundleID
        if drafts[i].title.isEmpty || drafts[i].title == drafts[i].sourceName {
            drafts[i].title = Self.shortName(app.displayName)
        }
    }

    private func applyAll() {
        rendering = true
        let ready = drafts.filter { !$0.bundleID.isEmpty }
        let hide = hideOriginal
        Task {
            let items: [IconThemeStore.BatchItem] = await Task.detached(priority: .userInitiated) {
                ready.compactMap { (d: BatchIconDraft) -> IconThemeStore.BatchItem? in
                    guard let png = Skins.png(from: d.image, size: Self.iconSize) else { return nil }
                    let title = d.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    return IconThemeStore.BatchItem(
                        bundleID: d.bundleID,
                        title: title.isEmpty ? Self.shortName(IconThemeStore.friendlyName(for: d.bundleID)) : title,
                        iconPNG: png)
                }
            }.value
            rendering = false
            onApply(items, hide)
            dismiss()
        }
    }

    // MARK: Matching helpers

    private static func imageFiles(at url: URL) -> [URL] {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        if !isDir.boolValue {
            return imageExtensions.contains(url.pathExtension.lowercased()) ? [url] : []
        }
        var files: [URL] = []
        if let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                                                  options: [.skipsHiddenFiles]) {
            for case let f as URL in e where imageExtensions.contains(f.pathExtension.lowercased()) {
                files.append(f)
            }
        }
        return files.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func match(fileStem: String, apps: [HomeScreenApp],
                              strict: Bool = false) -> (bundleID: String, title: String)? {
        var stem = fileStem.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in ["@3x", "@2x", "-large", "_large", "-Large", "_Large"] where stem.hasSuffix(suffix) {
            stem.removeLast(suffix.count)
        }
        if let app = apps.first(where: { $0.bundleID.caseInsensitiveCompare(stem) == .orderedSame }) {
            return (app.bundleID, shortName(app.displayName))
        }
        if strict { return nil }
        // Apps already in the App Library are not on the Home Screen list; accept any reverse-DNS name.
        let parts = stem.split(separator: ".")
        if parts.count >= 2, !stem.contains(" "), !stem.contains("/") {
            return (stem, shortName(IconThemeStore.friendlyName(for: stem)))
        }
        return nil
    }

    private static func shortName(_ displayName: String) -> String {
        displayName.components(separatedBy: " · ").last ?? displayName
    }
}

/// Busy overlay plus the result alert (with "Refresh SpringBoard") for icon work.
private struct IconThemeStatus: ViewModifier {
    /// Only the visible screen presents, so a pushed screen and the one under it never both show the alert.
    var active = true
    @EnvironmentObject private var model: IconThemeModel
    @EnvironmentObject private var app: AppModel

    func body(content: Content) -> some View {
        content
            .overlay { if active && model.busy { BusyOverlay(title: model.busyTitle, log: model.log) } }
            .animation(.easeInOut(duration: 0.18), value: model.busy)
            .alert(Brand.name, isPresented: Binding(
            get: { active && model.alertMessage != nil },
            set: { if !$0 { model.alertMessage = nil; model.offerRespring = false } }
        )) {
            if model.offerRespring {
                Button(L("Refresh SpringBoard")) {
                    model.alertMessage = nil
                    model.offerRespring = false
                    app.respring()
                }
                Button(L("Later"), role: .cancel) {
                    model.alertMessage = nil
                    model.offerRespring = false
                }
            } else {
                Button(L("OK")) { model.alertMessage = nil }
            }
        } message: {
            Text(model.alertMessage ?? "")
        }
    }
}

// MARK: - Theme Repos

struct ThemeRepoView: View {
    @EnvironmentObject private var iconModel: IconThemeModel
    @StateObject private var repoModel = ThemeRepoModel()
    @State private var showAdd = false
    @State private var newRepo = ""
    @State private var query = ""
    @State private var downloading: String?
    @State private var preloaded: PreloadedDeb?
    @State private var message: String?

    private var filtered: [ThemeRepoPackage] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return repoModel.packages }
        return repoModel.packages.filter {
            $0.name.localizedCaseInsensitiveContains(q) ||
            $0.author.localizedCaseInsensitiveContains(q) ||
            $0.package.localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        List {
            Section {
                ForEach(repoModel.repos, id: \.self) { url in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(url).font(.subheadline.monospaced()).lineLimit(1)
                        if let err = repoModel.errors[url] {
                            Text(err).font(.caption).foregroundStyle(.red)
                        } else {
                            let count = repoModel.packages.filter { $0.repoURL == url }.count
                            Text(String(format: L("%d themes"), count))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { idx in idx.map { repoModel.repos[$0] }.forEach(repoModel.remove) }
                Button {
                    newRepo = ""
                    showAdd = true
                } label: {
                    Label(L("Add Repo"), systemImage: "plus")
                }
            } header: {
                Text(L("Repos"))
            } footer: {
                Text(L("Add any Cydia / Sileo repo. Only packages in a Themes section are listed, and only their app icons are used. Paid packages cannot be downloaded here."))
            }

            if !filtered.isEmpty {
                Section(L("Themes")) {
                    ForEach(filtered) { pkg in
                        Button {
                            download(pkg)
                        } label: {
                            HStack(spacing: 12) {
                                RepoIcon(url: pkg.iconURL)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(pkg.name).font(.body.weight(.medium)).foregroundStyle(.primary).lineLimit(1)
                                    Text([pkg.author, pkg.version, pkg.repoName].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if !pkg.summary.isEmpty {
                                        Text(pkg.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 6)
                                if downloading == pkg.id {
                                    ProgressView()
                                } else if pkg.paid {
                                    Text(L("Paid")).font(.caption.weight(.semibold)).foregroundStyle(.orange)
                                } else {
                                    Image(systemName: "arrow.down.circle").foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .disabled(pkg.paid || downloading != nil || iconModel.busy)
                    }
                }
            } else if repoModel.refreshing {
                Section { HStack { Spacer(); ProgressView(); Spacer() } }
            }
        }
        .searchable(text: $query, prompt: L("Search themes"))
        .refreshable { await repoModel.refresh() }
        .navigationTitle(L("Theme Repos"))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if repoModel.packages.isEmpty && !repoModel.repos.isEmpty { await repoModel.refresh() }
            if iconModel.homeApps.isEmpty { await iconModel.refreshApps() }
        }
        .alert(L("Add Repo"), isPresented: $showAdd) {
            TextField("https://repo.example.com", text: $newRepo)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button(L("Add")) {
                if !repoModel.add(newRepo) { message = L("That does not look like a repo link.") }
            }
            Button(L("Cancel"), role: .cancel) {}
        }
        .alert(Brand.name, isPresented: Binding(
            get: { message != nil },
            set: { if !$0 { message = nil } }
        )) {
            Button(L("OK")) { message = nil }
        } message: {
            Text(message ?? "")
        }
        .sheet(item: $preloaded) { deb in
            IconThemeBatchSheet(homeApps: iconModel.homeApps, preloadedDeb: deb) { items, hideOriginal in
                Task { await iconModel.applyTheme(items, hideOriginal: hideOriginal) }
            }
        }
        .modifier(IconThemeStatus())
    }

    private func download(_ pkg: ThemeRepoPackage) {
        downloading = pkg.id
        Task {
            do {
                let data = try await ThemeRepoStore.download(pkg)
                downloading = nil
                preloaded = PreloadedDeb(name: pkg.name, data: data)
            } catch {
                downloading = nil
                message = "\(pkg.name): \(error.localizedDescription)"
            }
        }
    }
}

private struct RepoIcon: View {
    let url: URL?

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "paintpalette").foregroundStyle(.secondary)
            }
        }
        .frame(width: 44, height: 44)
        .background(Color(uiColor: .secondarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}
