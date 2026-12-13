import SwiftUI

struct LogView: View {
    @ObservedObject var appLog = AppLog.shared
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.appLanguage) private var language
    @State private var copied = false
    @State private var hotd0gBusy = false
    @State private var hotd0gCandidates: [Hotd0gEngine.CleanCandidate] = []
    @State private var showHotd0gConfirm = false
    @State private var hotd0gStatus = ""

    private var shareText: String {
        var lines: [String] = []
        lines.append("Qingsao Log")
        lines.append("iOS \(AppInfo.osVersion) (\(AppInfo.osBuild)) — \(AppInfo.machineName)")
        lines.append("Generated: \(Date())")
        lines.append("")
        lines.append(contentsOf: appLog.entries)
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                hotd0gTestSection
                Divider()
            Group {
                if appLog.entries.isEmpty {
                    VStack(spacing: 14) {
                        Image(systemName: "apple.terminal")
                            .font(.system(size: AppTheme.emptyIconSize, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(language.text("logs.empty_title"))
                            .font(.title3.bold())
                        Text(language.text("logs.empty_message"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(32)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(appLog.entries.enumerated()), id: \.offset) { index, entry in
                                    VStack(spacing: 0) {
                                        Text(entry)
                                            .font(.system(.caption, design: .monospaced))
                                            .foregroundStyle(.primary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .padding(.vertical, 11)

                                        if index < appLog.entries.count - 1 {
                                            Divider()
                                        }
                                    }
                                    .id(index)
                                    .accessibilityLabel(language.text("accessibility.log_entry", Int64(index + 1), entry))
                                }
                            }
                            .padding(AppTheme.pageInset)
                            .background(AppTheme.consoleBackground)
                        }
                        .onChange(of: appLog.entries.count) { count in
                            guard count > 0 else { return }
                            if reduceMotion {
                                proxy.scrollTo(count - 1, anchor: .bottom)
                            } else {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    proxy.scrollTo(count - 1, anchor: .bottom)
                                }
                            }
                        }
                    }
                }
            }
            }
            .background(AppTheme.consoleBackground.ignoresSafeArea())
            .navigationTitle(language.text("logs.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(language.text("logs.clear"), role: .destructive) { appLog.entries.removeAll() }
                        .disabled(appLog.entries.isEmpty)
                }
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    Button {
                        UIPasteboard.general.string = shareText
                        copied = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .disabled(appLog.entries.isEmpty)
                    .accessibilityLabel(language.text("logs.copy"))

                    ShareLink(item: shareText) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .disabled(appLog.entries.isEmpty)
                    .accessibilityLabel(language.text("logs.share"))

                    Button(language.text("common.done")) { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    // MARK: - hotd0g test (test build only)

    private var hotd0gTestSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("hotd0g 测试（清扫·HD）")
                .font(.headline)
            Text("先点连接测试，把日志贴回去确认；清理按钮等确认后再点。清理只删 CrashReporter 里 7 天前的文件，panic/jetsam 保留。")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("连接测试") { runHotd0gTest() }
                    .buttonStyle(.borderedProminent)
                    .disabled(hotd0gBusy)
                Button("清理崩溃日志", role: .destructive) { scanHotd0gCandidates() }
                    .buttonStyle(.bordered)
                    .disabled(hotd0gBusy)
                if hotd0gBusy { ProgressView().controlSize(.small) }
            }
            if !hotd0gStatus.isEmpty {
                Text(hotd0gStatus)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AppTheme.pageInset)
        .confirmationDialog(
            "删除 \(hotd0gCandidates.count) 个 7 天前的崩溃日志？",
            isPresented: $showHotd0gConfirm,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) { deleteHotd0gCandidates() }
            Button("取消", role: .cancel) { hotd0gCandidates = [] }
        } message: {
            Text("只删 Library/Logs/CrashReporter 顶层文件，panic/jetsam 与近 7 天的保留。此操作不可恢复。")
        }
    }

    private func runHotd0gTest() {
        hotd0gBusy = true
        hotd0gStatus = "连接测试中…"
        DispatchQueue.global(qos: .userInitiated).async {
            Hotd0gEngine.runConnectionTest()
            DispatchQueue.main.async {
                hotd0gBusy = false
                hotd0gStatus = "连接测试完成，看下方日志"
            }
        }
    }

    private func scanHotd0gCandidates() {
        hotd0gBusy = true
        hotd0gStatus = "扫描崩溃日志中…"
        DispatchQueue.global(qos: .userInitiated).async {
            let candidates = Hotd0gEngine.crashLogCandidates()
            DispatchQueue.main.async {
                hotd0gBusy = false
                guard let candidates else {
                    hotd0gStatus = "扫描失败，看下方日志"
                    return
                }
                if candidates.isEmpty {
                    hotd0gStatus = "没有可删的（7 天前且非 panic/jetsam）"
                } else {
                    hotd0gCandidates = candidates
                    showHotd0gConfirm = true
                }
            }
        }
    }

    private func deleteHotd0gCandidates() {
        let candidates = hotd0gCandidates
        hotd0gCandidates = []
        hotd0gBusy = true
        hotd0gStatus = "删除中…"
        DispatchQueue.global(qos: .userInitiated).async {
            let (deleted, skipped, freed) = Hotd0gEngine.deleteCrashLogs(candidates)
            DispatchQueue.main.async {
                hotd0gBusy = false
                hotd0gStatus = "已删 \(deleted) 个，跳过 \(skipped) 个，释放 \(ByteCountFormatter.string(fromByteCount: freed, countStyle: .file))"
            }
        }
    }
}
