import SwiftUI
import UIKit
import ImageIO

// MARK: - QQ chat image cleaner
//
// A dedicated tab for QQ (com.tencent.mqq): discovers the chat-image
// stores inside QQ's data container by per-directory size shape
// (names proved unreliable; every candidate is logged so a run can
// be cross-checked against QQ's own image count), then shows
// the images in a thumbnail grid with long-press brush selection and
// a confirm-then-delete flow. Deletion goes through the inventory
// service's fd-relative machinery, one relative path per file.

struct QQImageItem: Identifiable, Equatable {
    let relativePath: String
    let size: Int64
    var id: String { relativePath }
}

enum QQImageScanner {
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff"
    ]

    /// Directory names (lowercased) treated as chat-image stores.
    static func isChatImageDirectory(_ name: String) -> Bool {
        let n = name.lowercased()
        if n.contains("qq_images") || n.contains("image_cache") { return true }
        if n.contains("chat_image") || n.contains("chatimage") { return true }
        if n.hasPrefix("image_") { return true }
        if n.contains("emoji") || n.contains("emoticon") || n.contains("sticker") { return true }
        if n == "image" || n == "images" || n == "picture" || n == "pictures" { return true }
        return false
    }

    static func isImageFile(at path: String, name: String) -> Bool {
        let ext = (name as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return true }
        guard ext.isEmpty else { return false }
        // Extensionless files inside a chat-image directory are common
        // (hash-named payloads); sniff the magic header before counting
        // them as images.
        guard let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        guard let head = try? handle.read(upToCount: 12), head.count >= 3 else { return false }
        let b = [UInt8](head)
        if b[0] == 0xFF && b[1] == 0xD8 { return true }                       // JPEG
        if b[0] == 0x89 && b[1] == 0x50 && b[2] == 0x4E { return true }       // PNG
        if b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46 { return true }       // GIF
        if head.count >= 12,
           b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 { return true } // HEIC ftyp
        if head.count >= 12,
           b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46,
           b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 { return true }      // WEBP
        return false
    }

    struct ScanResult {
        let items: [QQImageItem]
        let matchedDirs: [String]
        let dirStats: [(String, Int, Int64)]
    }

    /// One pass over the whole container, collecting every image file
    /// and rolling sizes up per ancestor directory. Directory names
    /// alone proved unreliable (a generic "image" folder held QQ's
    /// built-in sticker art), so chat-image stores are picked by
    /// shape: large total bytes and a large average file size, which
    /// sticker/avatar stores (many tiny files) cannot fake. Emoticon
    /// and avatar subtrees are excluded by name regardless of shape.
    static func scan(containerPath: String) -> ScanResult {
        let rootLength = (containerPath as NSString).length
        var files: [(rel: String, size: Int64)] = []
        if let enumerator = FileManager.default.enumerator(
            at: URL(fileURLWithPath: containerPath),
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values?.isRegularFile == true else { continue }
                let name = url.lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                var image = imageExtensions.contains(ext)
                if !image && ext.isEmpty && Int64(values?.fileSize ?? 0) >= 10_240 {
                    image = isImageFile(at: url.path, name: name)
                }
                guard image else { continue }
                let rel = String(url.path.dropFirst(rootLength + 1))
                files.append((rel, Int64(values?.fileSize ?? 0)))
            }
        }

        // Roll every file's size up into each ancestor directory.
        var rollup: [String: (count: Int, bytes: Int64)] = [:]
        for file in files {
            var dir = (file.rel as NSString).deletingLastPathComponent
            while !dir.isEmpty && dir != "." {
                var entry = rollup[dir] ?? (0, 0)
                entry.count += 1
                entry.bytes += file.size
                rollup[dir] = entry
                dir = (dir as NSString).deletingLastPathComponent
            }
        }

        let structural: Set<String> = ["Documents", "Library", "tmp"]
        func excluded(_ dir: String) -> Bool {
            if structural.contains(dir) { return true }
            let lower = dir.lowercased()
            // Emoticon stores are the main target (user call), so
            // emoji/sticker dirs stay in; only avatar/short-video/
            // built-in face art are excluded.
            return lower.contains("avatar") || lower.contains("shortvideo")
                || lower.contains("faceconfig")
        }

        var candidates: [(dir: String, count: Int, bytes: Int64)] = []
        for (dir, stat) in rollup where !excluded(dir) {
            guard dir.split(separator: "/").count >= 2 else { continue }
            let avg = stat.bytes / Int64(max(stat.count, 1))
            let nameHit = isChatImageDirectory((dir as NSString).lastPathComponent)
            // Named image stores bypass the average-size gate:
            // thumbnails average ~39KB and originals ~59KB, both
            // under the old 60KB line, while sticker art was kept
            // out by the name exclusions above.
            guard nameHit || avg >= 60_000 else { continue }
            if stat.bytes >= 30_000_000 || (nameHit && stat.bytes >= 5_000_000) {
                candidates.append((dir, stat.count, stat.bytes))
            }
        }
        // Deepest first; keep picks non-overlapping.
        candidates.sort {
            $0.dir.split(separator: "/").count > $1.dir.split(separator: "/").count
        }
        var picked: [String] = []
        for cand in candidates {
            let overlaps = picked.contains { pick in
                cand.dir.hasPrefix(pick + "/") || pick.hasPrefix(cand.dir + "/")
            }
            if !overlaps { picked.append(cand.dir) }
        }
        if picked.isEmpty,
           let best = rollup
            .filter({ !excluded($0.key) && $0.key.split(separator: "/").count >= 2 })
            .max(by: { $0.value.bytes < $1.value.bytes }) {
            picked = [best.key]
            log("qqimg: fallback picked largest image dir \(best.key) bytes=\(best.value.bytes)")
        }

        var items: [QQImageItem] = []
        for file in files where picked.contains(where: { file.rel.hasPrefix($0 + "/") }) {
            items.append(QQImageItem(relativePath: file.rel, size: file.size))
        }
        items.sort { $0.size > $1.size }
        let stats = rollup
            .map { ($0.key, $0.value.count, $0.value.bytes) }
            .sorted { $0.2 > $1.2 }
        return ScanResult(items: items, matchedDirs: picked.sorted(), dirStats: stats)
    }
}

enum QQThumbnailLoader {
    private static let cache = NSCache<NSString, UIImage>()

    static func load(path: String, maxPixel: Int, completion: @escaping (UIImage?) -> Void) {
        let key = "\(path)#\(maxPixel)" as NSString
        if let hit = cache.object(forKey: key) {
            completion(hit)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let image = makeThumbnail(path: path, maxPixel: maxPixel)
            if let image { cache.setObject(image, forKey: key) }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private static func makeThumbnail(path: String, maxPixel: Int) -> UIImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let source = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return UIImage(cgImage: cg)
    }
}

@MainActor
final class QQImageModel: ObservableObject {
    @Published var items: [QQImageItem] = []
    @Published var rootDirs: [String] = []
    @Published var selected: Set<String> = []
    @Published var isScanning = false
    @Published var isDeleting = false
    @Published var statusText: String?
    @Published var resultText: String?
    private(set) var containerPath: String?
    private var didLoad = false

    nonisolated static let qqBundleID = "com.tencent.mqq"

    var selectedItems: [QQImageItem] { items.filter { selected.contains($0.relativePath) } }
    var selectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.size } }
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.size } }

    func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        Task { await load() }
    }

    func reload() {
        Task { await load() }
    }

    private nonisolated func resolveContainer() -> String? {
        if let path = ContainerStore.resolveAppContainerPath(bundleID: Self.qqBundleID) {
            return path
        }
        // Targeted fallback: walk the app-data root and identify QQ's
        // container by its preferences file, like the main scan does.
        let root = "/var/mobile/Containers/Data/Application"
        for dir in ContainerStore.enumerateDirectories(path: root) {
            let canonical = ContainerDiscoveryMerger.canonicalPath(dir)
            let handle = ContainerStore.grantContainerAccess(canonical, logFailure: false)
            guard handle >= 0 else { continue }
            let prefs = (canonical as NSString).appendingPathComponent("Library/Preferences")
            let names = (try? FileManager.default.contentsOfDirectory(atPath: prefs)) ?? []
            if names.contains(Self.qqBundleID + ".plist") {
                _ = ContainerStore.retainContainerAccess(canonical)
                log("qqimg: container resolved by prefs scan -> \(canonical)")
                return canonical
            }
            worse_query_release(handle)
        }
        return nil
    }

    func load() async {
        isScanning = true
        statusText = nil
        resultText = nil
        let resolved = await Task.detached(priority: .userInitiated) { [self] in
            resolveContainer()
        }.value
        guard let container = resolved else {
            isScanning = false
            statusText = "没有找到 QQ 的数据容器。"
            log("qqimg: container not found")
            return
        }
        containerPath = container
        _ = ContainerStore.retainContainerAccess(container)
        let scan = await Task.detached(priority: .userInitiated) {
            QQImageScanner.scan(containerPath: container)
        }.value
        items = scan.items
        rootDirs = scan.matchedDirs
        selected.removeAll()
        isScanning = false
        for dir in scan.matchedDirs {
            log("qqimg: matched dir \(dir)")
        }
        for (dir, count, bytes) in scan.dirStats.prefix(30) {
            log("qqimg: dir-stat \(dir) files=\(count) bytes=\(bytes)")
        }
        log("qqimg: total images=\(scan.items.count) bytes=\(scan.items.reduce(0) { $0 + $1.size })")
        if scan.items.isEmpty {
            statusText = "没有发现聊天图片目录。把日志发我，我对着目录名单调匹配规则。"
        }
    }

    func toggle(_ item: QQImageItem) {
        if selected.contains(item.relativePath) {
            selected.remove(item.relativePath)
        } else {
            selected.insert(item.relativePath)
        }
    }

    func deleteSelected() async {
        guard let container = containerPath, !selected.isEmpty else { return }
        isDeleting = true
        let paths = items.filter { selected.contains($0.relativePath) }.map(\.relativePath)
        let result = await Task.detached(priority: .userInitiated) {
            ContainerInventoryService.delete(containerPath: container, relativePaths: paths)
        }.value
        let removedPaths = Set(paths)
        items.removeAll { removedPaths.contains($0.relativePath) && result.failedItemCount == 0 }
        if result.failedItemCount > 0 {
            // Keep the list honest: rescan rather than guess which failed.
            isDeleting = false
            resultText = "删除完成：成功 \(result.removedItemCount) 张，失败 \(result.failedItemCount) 张，已释放 \(Self.format(result.freedBytes))。正在重新扫描…"
            CleanerRefreshCenter.shared.markDirty(bundleID: Self.qqBundleID)
            await load()
            return
        }
        selected.removeAll()
        isDeleting = false
        resultText = "已删除 \(result.removedItemCount) 张，释放 \(Self.format(result.freedBytes))。"
        CleanerRefreshCenter.shared.markDirty(bundleID: Self.qqBundleID)
        log("qqimg: deleted=\(result.removedItemCount) failed=\(result.failedItemCount) freed=\(result.freedBytes)")
    }

    static func format(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}


// MARK: - Views

/// Reference box so an async thumbnail completion can tell
/// whether the cell still represents the file it loaded for.
/// (A captured struct copy would always compare equal.)
private final class QQThumbToken {
    var path = ""
}

private struct QQThumbCell: View {
    let absolutePath: String
    let sizeText: String
    let selected: Bool

    @State private var image: UIImage?
    @State private var token = QQThumbToken()

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            // The clear square owns the cell size; the image is
            // framed to exactly that square. An unconstrained
            // scaledToFill image overflows the cell, and its hit
            // area spills into neighbouring rows — tapping row 1
            // selected row 3.
            Color.secondary.opacity(0.15)
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    GeometryReader { geo in
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        }
                    }
                }
                .clipped()

            Text(sizeText)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.8), radius: 2)
                .padding(3)
        }
        .overlay {
            if selected {
                Rectangle().stroke(Color.accentColor, lineWidth: 3)
                Color.accentColor.opacity(0.18)
            }
        }
        .clipped()
        .contentShape(Rectangle())
        .task(id: absolutePath) {
            image = nil
            // Capture the path this load belongs to: LazyVGrid
            // recycles cells, and a late completion for the old
            // item must not paint its thumbnail into a cell that
            // now represents a different file (tap target and
            // displayed image diverged: tap image 1, select 2).
            let requested = absolutePath
            token.path = requested
            QQThumbnailLoader.load(path: requested, maxPixel: 320) { loaded in
                if token.path == requested {
                    image = loaded
                }
            }
        }
    }
}

private struct QQImagePreviewView: View {
    let absolutePath: String
    let sizeText: String
    let isSelected: Bool
    let onToggleSelect: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                ProgressView().tint(.white)
            }
            VStack {
                HStack {
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white)
                    }
                    .padding()
                }
                Spacer()
                HStack(spacing: 16) {
                    Text(sizeText).foregroundStyle(.white)
                    Button(isSelected ? "取消选中" : "选中这张") { onToggleSelect() }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
            }
        }
        .task {
            QQThumbnailLoader.load(path: absolutePath, maxPixel: 1600) { loaded in
                image = loaded
            }
        }
    }
}

struct QQImageCleanView: View {
    @StateObject private var model = QQImageModel()
    @State private var confirmDelete = false
    @State private var brushMode = false
    @State private var brushPaint: Bool?   // true=select, false=deselect
    @State private var gridWidth: CGFloat = 0

    private let columns = [GridItem](repeating: GridItem(.flexible(), spacing: 3), count: 4)

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                header
                grid
            }
            .navigationTitle("QQ 聊天图片")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { model.reload() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.isScanning || model.isDeleting)
                }
            }
        }
        .onAppear { model.loadIfNeeded() }
        .confirmationDialog(
            "删除 \(model.selectedItems.count) 张图片？",
            isPresented: $confirmDelete,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                Task { await model.deleteSelected() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("共 \(QQImageModel.format(model.selectedBytes))，删除后不可恢复。建议先关闭 QQ 再删。")
        }
        .alert("清理结果", isPresented: resultPresented) {
            Button("好") { model.resultText = nil }
        } message: {
            Text(model.resultText ?? "")
        }
    }

    private var resultPresented: Binding<Bool> {
        Binding(
            get: { model.resultText != nil },
            set: { if !$0 { model.resultText = nil } }
        )
    }

    private var header: some View {
        VStack(spacing: 6) {
            HStack {
                if model.isScanning {
                    ProgressView()
                    Text("正在扫描 QQ 聊天图片…")
                } else {
                    Text("共 \(model.items.count) 张 · \(QQImageModel.format(model.totalBytes))")
                }
                Spacer()
                if !model.selected.isEmpty {
                    Text("已选 \(model.selectedItems.count) 张 · \(QQImageModel.format(model.selectedBytes))")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .font(.subheadline)
            HStack(spacing: 10) {
                Button("全选") {
                    model.selected = Set(model.items.map(\.relativePath))
                }
                .disabled(model.items.isEmpty)
                Button("清空选择") { model.selected.removeAll() }
                    .disabled(model.selected.isEmpty)
                Button(brushMode ? "滑动选择·开" : "滑动选择") {
                    brushMode.toggle()
                }
                .foregroundStyle(brushMode ? Color.accentColor : Color.primary)
                Spacer()
                Button(role: .destructive) {
                    confirmDelete = true
                } label: {
                    if model.isDeleting {
                        ProgressView()
                    } else {
                        Text("删除").bold()
                    }
                }
                .disabled(model.selected.isEmpty || model.isDeleting)
            }
            .font(.subheadline)
            if let status = model.statusText {
                Text(status)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var grid: some View {
        // Tap an image to select/deselect. Brush (slide) selection
        // is an explicit mode: while on, scrolling is locked and
        // dragging paints selection across cells; the first cell
        // touched decides select vs deselect for the stroke.
        ScrollView {
            if model.items.isEmpty && !model.isScanning {
                ContentUnavailableView(
                    "没有图片",
                    systemImage: "photo.slash",
                    description: Text(model.statusText ?? "未发现聊天图片。")
                )
                .padding(.top, 60)
            } else {
                LazyVGrid(columns: columns, spacing: 3) {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                        cell(index: index, item: item)
                    }
                }
                .padding(3)
                .coordinateSpace(name: "qqgrid")
                .gesture(brushGesture)
            }
        }
        .scrollDisabled(brushMode)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { gridWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in gridWidth = width }
            }
        }
    }

    private var brushGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("qqgrid"))
            .onChanged { value in
                guard brushMode, let index = index(at: value.location) else { return }
                let item = model.items[index]
                if brushPaint == nil {
                    brushPaint = !model.selected.contains(item.relativePath)
                }
                if brushPaint == true {
                    model.selected.insert(item.relativePath)
                } else {
                    model.selected.remove(item.relativePath)
                }
            }
            .onEnded { _ in brushPaint = nil }
    }

    /// Grid geometry: 4 columns, 3pt spacing, 3pt outer padding,
    /// square cells. Location is in grid content coordinates, so
    /// scroll offset is already accounted for.
    private func index(at location: CGPoint) -> Int? {
        guard gridWidth > 0 else { return nil }
        let cell = (gridWidth - 6 - 9) / 4
        guard cell > 0 else { return nil }
        let col = Int((location.x - 3) / (cell + 3))
        let row = Int((location.y - 3) / (cell + 3))
        guard col >= 0, col < 4, row >= 0 else { return nil }
        let index = row * 4 + col
        return index < model.items.count ? index : nil
    }

    private func cell(index: Int, item: QQImageItem) -> some View {
        let selected = model.selected.contains(item.relativePath)
        return ZStack(alignment: .topTrailing) {
            QQThumbCell(
                absolutePath: absolutePath(for: item),
                sizeText: QQImageModel.format(item.size),
                selected: selected
            )
            .onTapGesture { if !brushMode { model.toggle(item) } }

            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundStyle(selected ? Color.accentColor : .white)
                .shadow(color: .black.opacity(0.5), radius: 2)
                .frame(width: 34, height: 34)
                .allowsHitTesting(false)
        }
        .id(item.id)
    }

    private func absolutePath(for item: QQImageItem) -> String {
        guard let container = model.containerPath else { return item.relativePath }
        return (container as NSString).appendingPathComponent(item.relativePath)
    }
}
