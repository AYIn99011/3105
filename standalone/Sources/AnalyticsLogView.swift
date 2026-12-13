// SPDX-License-Identifier: GPL-3.0-only
//
//  AnalyticsLogView.swift
//  「分析日志」tab (清扫·HD test build): browses every file under
//  /private/var/mobile/Library/Logs/CrashReporter (subdirectories
//  included) via the hotd0g grant, with swipe-to-delete for single
//  files and a multi-select mode for batch deletion. Manual deletion
//  has no age/panic protection; scope is enforced in Hotd0gEngine.
//

import SwiftUI

struct AnalyticsLogView: View {
    @State private var files: [Hotd0gEngine.CrashLogFile] = []
    @State private var loading = false
    @State private var loadFailed = false
    @State private var loadedOnce = false
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var showDeleteConfirm = false
    @State private var status = ""
    @State private var probing = false

    private var totalBytes: Int64 { files.reduce(Int64(0)) { $0 + $1.bytes } }
    private var selectedFiles: [Hotd0gEngine.CrashLogFile] {
        files.filter { selection.contains($0.path) }
    }
    private var selectedBytes: Int64 { selectedFiles.reduce(Int64(0)) { $0 + $1.bytes } }

    private func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func dateText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    var body: some View {
        NavigationStack {
            Group {
                if loadFailed && files.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title)
                            .foregroundStyle(.secondary)
                        Text("读取失败")
                            .font(.title3.bold())
                        Text("grant CrashReporter 失败，详情见「日志」页。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Button("重试") { Task { await reload() } }
                            .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(32)
                } else {
                    List {
                        Section {
                            HStack {
                                Text("共 \(files.count) 个文件")
                                Spacer()
                                Text(sizeText(totalBytes))
                                    .foregroundStyle(.secondary)
                            }
                            .font(.subheadline)
                            if !status.isEmpty {
                                Text(status)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            NavigationLink {
                                SystemDataView()
                            } label: {
                                Label("系统数据体检（只读扫描）", systemImage: "stethoscope")
                            }
                            .font(.subheadline)
                            Button(probing ? "探针运行中…" : "探针 DiagnosticReports（只读）") {
                                Task { await runProbe() }
                            }
                            .disabled(probing)
                            .font(.subheadline)
                        }
                        Section {
                            ForEach(files) { file in
                                row(file)
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        guard selecting else { return }
                                        toggle(file)
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        if !selecting {
                                            Button(role: .destructive) {
                                                Task { await delete([file]) }
                                            } label: {
                                                Label("删除", systemImage: "trash")
                                            }
                                        }
                                    }
                            }
                        }
                    }
                    .refreshable { await reload() }
                    .overlay {
                        if loading && files.isEmpty {
                            ProgressView("读取中…")
                        } else if loadedOnce && files.isEmpty {
                            Text("没有日志文件")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("分析日志")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(loading)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "完成" : "选择") {
                        selecting.toggle()
                        if !selecting { selection.removeAll() }
                    }
                    .disabled(files.isEmpty)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if selecting {
                    HStack(spacing: 16) {
                        Button(selection.count == files.count && !files.isEmpty ? "取消全选" : "全选") {
                            if selection.count == files.count {
                                selection.removeAll()
                            } else {
                                selection = Set(files.map(\.path))
                            }
                        }
                        Spacer()
                        Button(role: .destructive) {
                            showDeleteConfirm = true
                        } label: {
                            Text("删除所选 (\(selection.count))")
                        }
                        .disabled(selection.isEmpty)
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .background(.bar)
                }
            }
            .confirmationDialog(
                "删除所选 \(selection.count) 个日志？",
                isPresented: $showDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("删除 \(selection.count) 个（\(sizeText(selectedBytes))）", role: .destructive) {
                    let targets = selectedFiles
                    Task { await delete(targets) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("含子目录文件，删除后不可恢复。")
            }
            .task {
                if !loadedOnce { await reload() }
            }
        }
    }

    @ViewBuilder
    private func row(_ file: Hotd0gEngine.CrashLogFile) -> some View {
        HStack(spacing: 10) {
            if selecting {
                Image(systemName: selection.contains(file.path)
                      ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selection.contains(file.path) ? Color.accentColor : .secondary)
                    .font(.title3)
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(file.name)
                        .font(.subheadline)
                        .lineLimit(2)
                    if file.isPanicJetsam {
                        Text("panic/jetsam")
                            .font(.caption2.bold())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.2))
                            .foregroundStyle(.orange)
                            .clipShape(Capsule())
                    }
                }
                Text(detailText(file))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Text(sizeText(file.bytes))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private func detailText(_ file: Hotd0gEngine.CrashLogFile) -> String {
        if file.subdir.isEmpty {
            return dateText(file.date)
        }
        return "\(file.subdir) · \(dateText(file.date))"
    }

    private func toggle(_ file: Hotd0gEngine.CrashLogFile) {
        if selection.contains(file.path) {
            selection.remove(file.path)
        } else {
            selection.insert(file.path)
        }
    }

    private func reload() async {
        guard !loading else { return }
        loading = true
        let result = await Task.detached(priority: .userInitiated) {
            Hotd0gEngine.listCrashLogs()
        }.value
        loading = false
        loadedOnce = true
        if let result {
            files = result
            loadFailed = false
            selection = selection.intersection(Set(result.map(\.path)))
            status = ""
        } else {
            loadFailed = true
            status = "读取失败，见日志页"
        }
    }

    private func runProbe() async {
        guard !probing else { return }
        probing = true
        status = "探针运行中…"
        await Task.detached(priority: .userInitiated) {
            Hotd0gEngine.runDiagnosticReportsProbe()
        }.value
        probing = false
        status = "探针完成，结果见「日志」页"
    }

    private func delete(_ targets: [Hotd0gEngine.CrashLogFile]) async {
        guard !targets.isEmpty else { return }
        let (deletedPaths, skipped, freed) = await Task.detached(priority: .userInitiated) {
            Hotd0gEngine.deleteCrashLogFiles(targets)
        }.value
        files.removeAll { deletedPaths.contains($0.path) }
        selection.subtract(deletedPaths)
        if selecting && selection.isEmpty && skipped == 0 {
            selecting = false
        }
        status = "已删除 \(deletedPaths.count) 个，释放 \(sizeText(freed))"
            + (skipped > 0 ? "，跳过 \(skipped) 个（见日志页）" : "")
    }
}
