// SPDX-License-Identifier: GPL-3.0-only
//
//  SystemDataView.swift
//  「系统数据体检」: read-only size breakdown of the mobile-owned
//  trees that make up most of Settings' opaque "System Data" figure
//  (Library and its Caches/Logs, Media, InternalDaemon containers,
//  SystemGroup containers). Deletion is whitelist-only: pure-cache
//  directories the user reviewed item by item, contents removed
//  after a per-item confirmation, the directory itself kept.
//

import SwiftUI
import Darwin

struct SystemDataEntry: Identifiable {
    let group: String
    let path: String
    let name: String
    let bytes: Int64        // allocated (st_blocks), not logical size
    let files: Int
    let inaccessible: Int   // subdirectories that could not be listed
    var id: String { group + "|" + path }
}

enum SystemDataScan {
    /// Pure-cache directories approved for deletion, matched by
    /// path suffix. Anything not listed here (CPL/PhotoData,
    /// Mobile Documents, SiriTTS, CloudKit, OnDemandResources,
    /// UserFonts, DCIM, daemon containers) never gets a delete
    /// button. Value is the consequence note shown at confirm time.
    static let deletableSuffixes: [(suffix: String, note: String)] = [
        ("/Library/Caches/Backup", "iCloud 备份本地快照，删后下次备份重新生成"),
        ("/Library/Intents", "快捷指令/Siri 意图图片缓存，删后自动重建"),
        ("/Library/Caches/NanoTimeKit", "手表表盘图库复制缓存"),
        ("/Library/Caches/GeoServices", "地图资源包，用到时重新下载"),
        ("/Media/iTunes_Control/iTunes/Artwork", "音乐封面缓存，删后自动重建"),
        ("/Media/MotionAssets", "动态专辑封面缓存，删后自动重建"),
        ("/Library/Caches/Ambient", "壁纸快照缓存"),
        ("/Library/Caches/handwritingd", "手写识别缓存"),
        ("/Library/Caches/com.apple.geod", "定位缓存"),
        ("/Library/Caches/ContactsUI.Posters", "联系人海报缓存"),
        ("/Library/Caches/AppleMediaServices", "媒体服务缓存"),
        ("/Library/Caches/shazamd", "听歌识曲缓存"),
        ("/Media/airlift-src", "airlift 漏洞残留文件"),
        ("/Library/com.apple.UserManagedAssets", "航拍屏保视频资产，删后用到时重新下载"),
        ("/Library/OnDemandResources", "App 按需资源（淘宝 AI 模型等），删后用到时重新下载"),
        ("/PhotoCloudSharingData/Caches", "共享相簿缓存（未使用共享相簿）"),
    ]

    static func deletableNote(for path: String) -> String? {
        deletableSuffixes.first { path.hasSuffix($0.suffix) }?.note
    }

    /// Remove everything inside a whitelisted directory (the
    /// directory itself stays). fd-relative recursion with
    /// O_NOFOLLOW, mirroring ContainerInventoryService, so a
    /// symlink inside can never redirect deletion outside.
    static func deleteContents(of path: String) -> (removed: Int, failed: Int, freed: Int64) {
        guard deletableNote(for: path) != nil else {
            log("sysdata delete refused (not whitelisted): \(path)")
            return (0, 1, 0)
        }
        _ = Hotd0gEngine.grant(path)
        let before = measure(path).bytes
        let root = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard root >= 0 else {
            log("sysdata delete open failed \(path) errno=\(errno)")
            return (0, 1, 0)
        }
        var removed = 0
        var failed = 0
        removeContents(root, removed: &removed, failed: &failed)
        close(root)
        let after = measure(path).bytes
        let freed = max(0, before - after)
        log("sysdata delete \(path) removed=\(removed) failed=\(failed) freed=\(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))")
        return (removed, failed, freed)
    }

    private static func removeContents(_ dir: Int32, removed: inout Int, failed: inout Int) {
        // dup: fdopendir consumes the descriptor it is given, and
        // unlinkat below needs the original still open.
        let iter = dup(dir)
        guard iter >= 0, let stream = fdopendir(iter) else {
            if iter >= 0 { close(iter) }
            failed += 1
            return
        }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        closedir(stream)
        for name in names {
            var st = stat()
            let status = name.withCString { fstatat(dir, $0, &st, AT_SYMLINK_NOFOLLOW) }
            guard status == 0 else { continue }   // already gone
            if (st.st_mode & S_IFMT) == S_IFDIR {
                let child = name.withCString {
                    openat(dir, $0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                }
                if child >= 0 {
                    removeContents(child, removed: &removed, failed: &failed)
                    close(child)
                } else if errno != ENOENT {
                    failed += 1
                    continue
                }
                let result = name.withCString { unlinkat(dir, $0, AT_REMOVEDIR) }
                if result == 0 { removed += 1 }
                else if errno != ENOENT { failed += 1 }
            } else {
                let result = name.withCString { unlinkat(dir, $0, 0) }
                if result == 0 { removed += 1 }
                else if errno != ENOENT { failed += 1 }
            }
        }
    }

    private struct Root {
        let group: String
        let path: String
        let drill: Bool   // report each top-level child separately
    }

    private static let roots: [Root] = [
        Root(group: "Library", path: "/private/var/mobile/Library", drill: true),
        Root(group: "Library/Caches", path: "/private/var/mobile/Library/Caches", drill: true),
        Root(group: "Library/Logs", path: "/private/var/mobile/Library/Logs", drill: true),
        Root(group: "Media", path: "/private/var/mobile/Media", drill: true),
        Root(group: "InternalDaemon", path: "/private/var/mobile/Containers/Data/InternalDaemon", drill: true),
        Root(group: "SystemGroup", path: "/private/var/containers/Shared/SystemGroup", drill: true),
    ]

    /// Recursive allocated size. Manual stack walk so unreadable
    /// subdirectories are counted instead of silently skipped.
    static func measure(_ path: String) -> (bytes: Int64, files: Int, inaccessible: Int) {
        var bytes: Int64 = 0
        var files = 0
        var inaccessible = 0
        var stack = [path]
        let fm = FileManager.default
        while let dir = stack.popLast() {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else {
                inaccessible += 1
                continue
            }
            for name in names {
                let full = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(full, &st) == 0 else {
                    inaccessible += 1
                    continue
                }
                switch st.st_mode & S_IFMT {
                case S_IFDIR:
                    stack.append(full)
                case S_IFREG:
                    files += 1
                    bytes += Int64(st.st_blocks) * 512
                default:
                    break   // symlinks/sockets: not followed, not counted
                }
            }
        }
        return (bytes, files, inaccessible)
    }

    /// Best-effort owner name for a daemon/system container from its
    /// MCM metadata plist (often EPERM; UUID alone is fine).
    private static func containerOwner(_ path: String) -> String? {
        let meta = (path as NSString)
            .appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
        guard let dict = NSDictionary(contentsOfFile: meta) as? [String: Any] else { return nil }
        return dict["MCMMetadataIdentifier"] as? String
    }

    /// One level of a folder, each child measured recursively,
    /// sorted by size. Powers tap-to-drill in the UI so big
    /// directories are subdivided before any deletion decision.
    static func children(of path: String) -> [SystemDataEntry] {
        _ = Hotd0gEngine.grant(path)
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: path) else {
            log("sysdata drill: cannot list \(path) errno=\(errno)")
            return []
        }
        let lock = NSLock()
        var result: [SystemDataEntry] = []
        DispatchQueue.concurrentPerform(iterations: names.count) { i in
            let name = names[i]
            let full = (path as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0 else { return }
            let measured: (bytes: Int64, files: Int, inaccessible: Int)
            if (st.st_mode & S_IFMT) == S_IFDIR {
                measured = measure(full)
            } else if (st.st_mode & S_IFMT) == S_IFREG {
                measured = (Int64(st.st_blocks) * 512, 1, 0)
            } else { return }
            lock.lock()
            result.append(SystemDataEntry(
                group: "drill", path: full, name: name,
                bytes: measured.bytes, files: measured.files,
                inaccessible: measured.inaccessible))
            lock.unlock()
        }
        result.sort { $0.bytes > $1.bytes }
        for entry in result.prefix(20) where entry.bytes > 0 {
            log("sysdata drill: \(entry.path) \(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)) files=\(entry.files) inaccessible=\(entry.inaccessible)")
        }
        return result
    }

    static func scan() -> [SystemDataEntry] {
        var entries: [SystemDataEntry] = []
        for root in roots {
            let granted = Hotd0gEngine.grant(root.path)
            let fm = FileManager.default
            guard let names = try? fm.contentsOfDirectory(atPath: root.path) else {
                log("sysdata: \(root.group) cannot list (grant=\(granted)) errno=\(errno)")
                entries.append(SystemDataEntry(
                    group: root.group, path: root.path, name: "（无法读取）",
                    bytes: 0, files: 0, inaccessible: 1))
                continue
            }
            // Measure top-level children in parallel: a serial walk
            // of Library+Media took minutes on device.
            let lock = NSLock()
            var groupEntries: [SystemDataEntry] = []
            DispatchQueue.concurrentPerform(iterations: names.count) { i in
                let name = names[i]
                let full = (root.path as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(full, &st) == 0 else { return }
                let measured: (bytes: Int64, files: Int, inaccessible: Int)
                if (st.st_mode & S_IFMT) == S_IFDIR {
                    measured = measure(full)
                } else if (st.st_mode & S_IFMT) == S_IFREG {
                    measured = (Int64(st.st_blocks) * 512, 1, 0)
                } else {
                    return
                }
                var label = name
                if root.group == "InternalDaemon" || root.group == "SystemGroup",
                   let owner = containerOwner(full) {
                    label = owner
                }
                lock.lock()
                groupEntries.append(SystemDataEntry(
                    group: root.group, path: full, name: label,
                    bytes: measured.bytes, files: measured.files,
                    inaccessible: measured.inaccessible))
                lock.unlock()
            }
            entries.append(contentsOf: groupEntries)
            let groupTotal = groupEntries.reduce(Int64(0)) { $0 + $1.bytes }
            log("sysdata: \(root.group) total=\(ByteCountFormatter.string(fromByteCount: groupTotal, countStyle: .file)) entries=\(names.count) grant=\(granted)")
        }
        entries.sort { $0.bytes > $1.bytes }
        for entry in entries.prefix(30) where entry.bytes > 0 {
            log("sysdata top: [\(entry.group)] \(entry.name) \(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)) files=\(entry.files) inaccessible=\(entry.inaccessible) path=\(entry.path)")
        }
        // Auto-drill every big unique path two levels deep into the
        // log, so one scan run tells the whole story without the
        // user tapping through folders by hand.
        var drilled: [String] = []
        func autoDrill(_ path: String, depth: Int) {
            guard depth < 2, !drilled.contains(path) else { return }
            drilled.append(path)
            for child in children(of: path) where child.bytes > 100_000_000 && child.files > 1 {
                autoDrill(child.path, depth: depth + 1)
            }
        }
        var seenPaths = Set<String>()
        for entry in entries where entry.bytes > 150_000_000 && entry.files > 1 {
            guard seenPaths.insert(entry.path).inserted else { continue }
            // Skip paths already covered as a child of a drilled root
            // (Library/Caches vs Caches/Backup overlap).
            if drilled.contains(where: { entry.path.hasPrefix($0 + "/") }) { continue }
            autoDrill(entry.path, depth: 0)
        }
        log("sysdata auto-drill done paths=\(drilled.count)")
        return entries
    }
}

struct SystemDataView: View {
    @State private var entries: [SystemDataEntry] = []
    @State private var scanning = false
    @State private var scannedOnce = false
    @State private var pendingDelete: SystemDataEntry?
    @State private var deleting = false

    private func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var groups: [(String, [SystemDataEntry])] {
        let order = ["Library", "Library/Caches", "Library/Logs",
                     "Media", "InternalDaemon", "SystemGroup"]
        return order.compactMap { group in
            let items = entries.filter { $0.group == group && $0.bytes > 0 }
                .sorted { $0.bytes > $1.bytes }
            return items.isEmpty ? nil : (group, Array(items.prefix(25)))
        }
    }

    var body: some View {
        List {
            Section {
                Text("扫描 mobile 属主的目录树（Library、Caches、Logs、Media、守护进程容器），按实际占用排序。带垃圾桶的是已确认的纯缓存，可逐项删除；其余只看不删。系统数据里 root 属主的部分扫不到。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(scanning ? "扫描中…（可能要一两分钟）" : "开始体检") {
                    Task { await runScan() }
                }
                .disabled(scanning)
            }
            ForEach(groups, id: \.0) { group, items in
                Section {
                    ForEach(items) { entry in
                        NavigationLink {
                            SystemDataFolderView(path: entry.path, title: entry.name)
                        } label: {
                            SystemDataRow(entry: entry) { pendingDelete = $0 }
                        }
                    }
                } header: {
                    Text("\(group) · 合计 \(sizeText(items.reduce(Int64(0)) { $0 + $1.bytes }))")
                }
            }
        }
        .navigationTitle("系统数据体检")
        .confirmationDialog(
            pendingDelete.map { "删除 \($0.name) 的全部内容？" } ?? "",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let entry = pendingDelete { delete(entry) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let entry = pendingDelete {
                Text("\(entry.path)\n\(sizeText(entry.bytes)) · \(entry.files) 个文件\n\(SystemDataScan.deletableNote(for: entry.path) ?? "")。只删目录内容，目录本身保留。")
            }
        }
        .overlay {
            if scanning && entries.isEmpty {
                ProgressView("扫描中…")
            } else if scannedOnce && entries.isEmpty {
                Text("没有扫到数据，见日志页")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detail(_ entry: SystemDataEntry) -> String {
        var text = "\(entry.files) 个文件"
        if entry.inaccessible > 0 {
            text += " · \(entry.inaccessible) 处无法读取"
        }
        return text + " · " + entry.path
    }

    private func runScan() async {
        guard !scanning else { return }
        scanning = true
        entries = await Task.detached(priority: .userInitiated) {
            SystemDataScan.scan()
        }.value
        scanning = false
        scannedOnce = true
    }

    private func delete(_ entry: SystemDataEntry) {
        guard !deleting else { return }
        deleting = true
        Task {
            _ = await Task.detached(priority: .userInitiated) {
                SystemDataScan.deleteContents(of: entry.path)
            }.value
            deleting = false
            await runScan()
        }
    }
}


struct SystemDataRow: View {
    let entry: SystemDataEntry
    var onDelete: ((SystemDataEntry) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(entry.name)
                    .font(.subheadline)
                    .lineLimit(1)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file))
                    .font(.subheadline.bold())
                if let onDelete, SystemDataScan.deletableNote(for: entry.path) != nil {
                    Button(role: .destructive) {
                        onDelete(entry)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)
    }

    private var detail: String {
        var text = "\(entry.files) 个文件"
        if entry.inaccessible > 0 {
            text += " · \(entry.inaccessible) 处无法读取"
        }
        return text + " · " + entry.path
    }
}

/// One folder level of the drill-down: children measured and
/// sorted, each row drills one level deeper. Whitelisted cache
/// directories can be deleted here too (e.g. Artwork inside
/// iTunes_Control, UserManagedAssets inside its daemon container).
struct SystemDataFolderView: View {
    let path: String
    let title: String
    @State private var children: [SystemDataEntry] = []
    @State private var loading = true
    @State private var pendingDelete: SystemDataEntry?
    @State private var deleting = false

    var body: some View {
        List {
            Section {
                Text(path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("合计 \(ByteCountFormatter.string(fromByteCount: children.reduce(Int64(0)) { $0 + $1.bytes }, countStyle: .file)) · 点任意一项继续往里看")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(children.filter { $0.bytes > 0 }.prefix(100)) { entry in
                if entry.files > 1 {
                    NavigationLink {
                        SystemDataFolderView(path: entry.path, title: entry.name)
                    } label: {
                        SystemDataRow(entry: entry) { pendingDelete = $0 }
                    }
                } else {
                    SystemDataRow(entry: entry) { pendingDelete = $0 }
                }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            pendingDelete.map { "删除 \($0.name) 的全部内容？" } ?? "",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                if let entry = pendingDelete { delete(entry) }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            if let entry = pendingDelete {
                Text("\(entry.path)\n\(ByteCountFormatter.string(fromByteCount: entry.bytes, countStyle: .file)) · \(entry.files) 个文件\n\(SystemDataScan.deletableNote(for: entry.path) ?? "")。只删目录内容，目录本身保留。")
            }
        }
        .overlay {
            if loading {
                ProgressView("扫描中…")
            } else if children.isEmpty {
                Text("读不到这个目录，见日志页")
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            await reload()
        }
    }

    private func reload() async {
        loading = true
        let target = path
        children = await Task.detached(priority: .userInitiated) {
            SystemDataScan.children(of: target)
        }.value
        loading = false
    }

    private func delete(_ entry: SystemDataEntry) {
        guard !deleting else { return }
        deleting = true
        Task {
            _ = await Task.detached(priority: .userInitiated) {
                SystemDataScan.deleteContents(of: entry.path)
            }.value
            deleting = false
            await reload()
        }
    }
}
