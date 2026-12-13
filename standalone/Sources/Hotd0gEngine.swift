// SPDX-License-Identifier: GPL-3.0-only
//
//  Hotd0gEngine.swift
//  Thin Swift wrapper over the hotd0g shim (exploit/Hotd0gShim.{h,m}),
//  ported from huami1314/Facet (GPL-3.0), itself based on hotd0g by
//  Simon Münch (lostfnm): https://github.com/lostfnm/hotd0g
//
//  Test-build only: proves grant + list + delete on
//  /private/var/mobile/Library/Logs/CrashReporter. The shim blocks on XPC
//  replies, so every entry point here must be called off the main thread.
//  It never makes the gated getVoiceShortcuts control call (that poisons
//  the connection); resolveBookmarkData is the ungated path.
//

import Foundation
import Darwin

enum Hotd0gEngine {
    static let crashReporterPath = "/private/var/mobile/Library/Logs/CrashReporter"
    /// Crash-log locations, primary first (same candidates as WQFiles'
    /// WQCacheCrashLogCandidates). The osanalytics fallback may not exist.
    static let crashLogRoots = [
        crashReporterPath,
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/Library/Logs/CrashReporter"
    ]
    static let containersPath = "/private/var/mobile/Containers/Data/Application"

    private static var loggerInstalled = false

    static func installLogger() {
        guard !loggerInstalled else { return }
        loggerInstalled = true
        hd_set_logger { _, message in
            guard let message else { return }
            AppLog.shared.append("[hotd0g] " + String(cString: message))
        }
    }

    private static func dict(_ value: Any?) -> [String: Any] {
        if let d = value as? [String: Any] { return d }
        if let d = value as? NSDictionary {
            var out: [String: Any] = [:]
            for (k, v) in d { if let k = k as? String { out[k] = v } }
            return out
        }
        return [:]
    }

    /// Grant sandbox access to `path`. Logs stage/detail either way.
    @discardableResult
    static func grant(_ path: String) -> Bool {
        installLogger()
        let result = dict(hd_grant_path(path))
        let ok = result["ok"] as? Bool == true
        let stage = result["stage"] as? String ?? "?"
        let detail = result["detail"] as? String ?? ""
        let route = result["route"] as? String ?? "-"
        log("hotd0g grant \(path) -> ok=\(ok) route=\(route) stage=\(stage)\(detail.isEmpty ? "" : " detail=\(detail)")")
        return ok
    }

    struct DirSummary {
        var fileCount = 0
        var dirCount = 0
        var totalBytes: Int64 = 0
        var oldest: Date?
        var newest: Date?
    }

    /// Top-level listing summary; nil when the directory cannot be read.
    static func summarize(_ path: String) -> DirSummary? {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: path) else {
            log("hotd0g list \(path) failed errno=\(errno) \(String(cString: strerror(errno)))")
            return nil
        }
        var summary = DirSummary()
        for name in names {
            let full = (path as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                summary.dirCount += 1
                continue
            }
            summary.fileCount += 1
            summary.totalBytes += Int64(st.st_size)
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if summary.oldest == nil || modified < summary.oldest! { summary.oldest = modified }
            if summary.newest == nil || modified > summary.newest! { summary.newest = modified }
        }
        return summary
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private static func dateText(_ date: Date?) -> String {
        guard let date else { return "-" }
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f.string(from: date)
    }

    /// Connection test: signing self-check + grant CrashReporter + list it,
    /// then a containers grant as a control. Everything goes to the log.
    static func runConnectionTest() {
        installLogger()
        log("hotd0g test: bundle=\(Bundle.main.bundleIdentifier ?? "?")")
        let signing = dict(hd_signing_info())
        log("hotd0g signing: \(signing["summary"] as? String ?? "unknown")")
        if signing["bundleMismatch"] as? Bool == true {
            log("hotd0g WARNING: application-identifier does not match bundle ID; siriactionsd will refuse with 4097")
        }
        if grant(crashReporterPath), let s = summarize(crashReporterPath) {
            log("hotd0g CrashReporter: files=\(s.fileCount) dirs=\(s.dirCount) total=\(sizeText(s.totalBytes)) oldest=\(dateText(s.oldest)) newest=\(dateText(s.newest))")
        }
        if grant(containersPath), let s = summarize(containersPath) {
            log("hotd0g Containers/Data/Application: entries=\(s.fileCount + s.dirCount) (dirs=\(s.dirCount))")
        }
        log("hotd0g test done")
    }

    // MARK: - Crash log cleanup (delete proof, strictly scoped)

    struct CleanCandidate {
        let path: String
        let bytes: Int64
    }

    /// Files in CrashReporter older than 7 days, panic/jetsam excluded.
    /// Returns nil when grant/list fails. Top level only, regular files only.
    static func crashLogCandidates() -> [CleanCandidate]? {
        guard grant(crashReporterPath) else { return nil }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: crashReporterPath) else {
            log("hotd0g clean: list failed errno=\(errno) \(String(cString: strerror(errno)))")
            return nil
        }
        let cutoff = Date().addingTimeInterval(-7 * 24 * 3600)
        var candidates: [CleanCandidate] = []
        var keptRecent = 0
        var keptProtected = 0
        for name in names {
            let lower = name.lowercased()
            let full = (crashReporterPath as NSString).appendingPathComponent(name)
            var st = stat()
            guard lstat(full, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { continue }
            if lower.contains("panic") || lower.contains("jetsam") {
                keptProtected += 1
                continue
            }
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if modified < cutoff {
                candidates.append(CleanCandidate(path: full, bytes: Int64(st.st_size)))
            } else {
                keptRecent += 1
            }
        }
        let total = candidates.reduce(Int64(0)) { $0 + $1.bytes }
        log("hotd0g clean scan: candidates=\(candidates.count) (\(sizeText(total))) keptRecent=\(keptRecent) keptPanicJetsam=\(keptProtected)")
        return candidates
    }

    /// Deletes the given candidates (paths are re-validated against the
    /// CrashReporter prefix). Returns (deleted, skipped, freedBytes).
    static func deleteCrashLogs(_ candidates: [CleanCandidate]) -> (Int, Int, Int64) {
        guard grant(crashReporterPath) else { return (0, candidates.count, 0) }
        var deleted = 0
        var skipped = 0
        var freed: Int64 = 0
        for candidate in candidates {
            guard candidate.path.hasPrefix(crashReporterPath + "/"),
                  !candidate.path.dropFirst(crashReporterPath.count + 1).contains("/") else {
                skipped += 1
                log("hotd0g clean: refused out-of-scope path \(candidate.path)")
                continue
            }
            if unlink(candidate.path) == 0 {
                deleted += 1
                freed += candidate.bytes
            } else {
                skipped += 1
                log("hotd0g clean: unlink failed \(candidate.path) errno=\(errno) \(String(cString: strerror(errno)))")
            }
        }
        log("hotd0g clean done: deleted=\(deleted) skipped=\(skipped) freed=\(sizeText(freed))")
        return (deleted, skipped, freed)
    }

    // MARK: - Analytics log browser (manual single/multi delete)

    struct CrashLogFile: Identifiable {
        let path: String          // absolute path
        let relativePath: String  // relative to CrashReporter, includes subdir
        let name: String
        let subdir: String        // "" for top level
        let bytes: Int64
        let date: Date            // filename date if parseable, else mtime
        let isPanicJetsam: Bool
        var id: String { path }
    }

    /// Extracts yyyy-MM-dd[-HHmmss] from a log filename, if present.
    private static func filenameDate(_ name: String) -> Date? {
        let pattern = #"\d{4}-\d{2}-\d{2}(?:-\d{6})?"#
        guard let range = name.range(of: pattern, options: .regularExpression) else { return nil }
        let text = String(name[range])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = text.count > 10 ? "yyyy-MM-dd-HHmmss" : "yyyy-MM-dd"
        return f.date(from: text)
    }

    /// Recursive listing of every regular file under CrashReporter
    /// (subdirectories included), newest first. Nil when grant/list fails.
    static func listCrashLogs() -> [CrashLogFile]? {
        var files: [CrashLogFile] = []
        var skippedNonRegular = 0
        var listedAny = false
        for root in crashLogRoots {
            guard grant(root) else {
                log("hotd0g analytics: grant failed for \(root)")
                continue
            }
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(atPath: root) else {
                log("hotd0g analytics: enumerate failed for \(root) errno=\(errno) \(String(cString: strerror(errno)))")
                continue
            }
            listedAny = true
            for case let relative as String in enumerator {
            let full = (root as NSString).appendingPathComponent(relative)
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR { continue }
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                skippedNonRegular += 1
                continue
            }
            let name = (relative as NSString).lastPathComponent
            let subdir = (relative as NSString).deletingLastPathComponent
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            let lower = name.lowercased()
            files.append(CrashLogFile(
                path: full,
                relativePath: relative,
                name: name,
                subdir: subdir,
                bytes: Int64(st.st_size),
                date: filenameDate(name) ?? modified,
                isPanicJetsam: lower.contains("panic") || lower.contains("jetsam")
            ))
            }
        }
        guard listedAny else { return nil }
        files.sort { $0.date > $1.date }
        let total = files.reduce(Int64(0)) { $0 + $1.bytes }
        let inSubdirs = files.filter { !$0.subdir.isEmpty }.count
        log("hotd0g analytics list: files=\(files.count) (subdir=\(inSubdirs)) total=\(sizeText(total)) skippedNonRegular=\(skippedNonRegular)")
        return files
    }

    /// Manual delete (single or multi) from the analytics tab. No age or
    /// panic/jetsam protection here: the user picked these files explicitly.
    /// Scope is still strictly the CrashReporter tree; directories are
    /// never removed. Returns deleted paths, skipped count, freed bytes.
    static func deleteCrashLogFiles(_ files: [CrashLogFile]) -> (Set<String>, Int, Int64) {
        var grantedRoots: [String] = []
        for root in crashLogRoots where grant(root) {
            grantedRoots.append(root)
        }
        guard !grantedRoots.isEmpty else {
            log("hotd0g analytics delete: grant failed, nothing deleted")
            return ([], files.count, 0)
        }
        var deletedPaths: Set<String> = []
        var skipped = 0
        var freed: Int64 = 0
        for file in files {
            let root = grantedRoots.first { file.path.hasPrefix($0 + "/") }
            let relative = root.map { String(file.path.dropFirst($0.count + 1)) } ?? ""
            guard root != nil,
                  !relative.isEmpty,
                  !relative.split(separator: "/").contains("..") else {
                skipped += 1
                log("hotd0g analytics delete: refused out-of-scope path \(file.path)")
                continue
            }
            var st = stat()
            guard lstat(file.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
                skipped += 1
                log("hotd0g analytics delete: not a regular file \(file.relativePath) errno=\(errno) \(String(cString: strerror(errno)))")
                continue
            }
            if unlink(file.path) == 0 {
                deletedPaths.insert(file.path)
                freed += file.bytes
                log("hotd0g analytics delete: ok \(file.relativePath) (\(sizeText(file.bytes)))")
            } else {
                skipped += 1
                log("hotd0g analytics delete: unlink failed \(file.relativePath) errno=\(errno) \(String(cString: strerror(errno)))")
            }
        }
        log("hotd0g analytics delete done: deleted=\(deletedPaths.count) skipped=\(skipped) freed=\(sizeText(freed))")
        return (deletedPaths, skipped, freed)
    }

    // MARK: - DiagnosticReports probe (read-only)

    /// Candidate primary stores for Settings > Analytics Data. The
    /// osanalytics system-group DiagnosticReports dir is the suspected
    /// main store; CrashReporter turned out to be a copy/retirement area.
    static let probePaths = [
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics/DiagnosticReports",
        "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.osanalytics",
        "/private/var/mobile/Library/OSAnalytics",
        "/private/var/mobile/Library/Logs/AppleSupport",
    ]

    /// Read-only recursive enumeration summary for the probe. Returns
    /// false when the directory cannot be enumerated at all.
    private static func probeEnumerate(_ path: String, via engine: String) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(atPath: path) else {
            log("probe: \(engine) enumerate failed \(path) errno=\(errno) \(String(cString: strerror(errno)))")
            return false
        }
        var fileCount = 0
        var dirCount = 0
        var totalBytes: Int64 = 0
        var awemeNames: [String] = []
        var sampleNames: [String] = []
        var oldestName = ""
        var newestName = ""
        var oldestDate: Date?
        var newestDate: Date?
        for case let relative as String in enumerator {
            let full = (path as NSString).appendingPathComponent(relative)
            var st = stat()
            guard lstat(full, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                dirCount += 1
                continue
            }
            guard (st.st_mode & S_IFMT) == S_IFREG else { continue }
            fileCount += 1
            totalBytes += Int64(st.st_size)
            let name = (relative as NSString).lastPathComponent
            if sampleNames.count < 5 { sampleNames.append(relative) }
            if name.hasPrefix("Aweme") { awemeNames.append(name) }
            let modified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
            if oldestDate == nil || modified < oldestDate! {
                oldestDate = modified
                oldestName = relative
            }
            if newestDate == nil || modified > newestDate! {
                newestDate = modified
                newestName = relative
            }
        }
        log("probe: \(engine) OK \(path) files=\(fileCount) dirs=\(dirCount) total=\(sizeText(totalBytes)) aweme=\(awemeNames.count)")
        log("probe: \(engine) samples=\(sampleNames) awemeSamples=\(Array(awemeNames.prefix(5)))")
        log("probe: \(engine) oldest=\(oldestName) (\(dateText(oldestDate))) newest=\(newestName) (\(dateText(newestDate)))")
        return true
    }

    /// Read-only probe of the suspected Analytics Data main store.
    /// For each candidate path: try the hotd0g grant first, fall back
    /// to worse_query, enumerate only. Never writes or deletes.
    static func runDiagnosticReportsProbe() {
        installLogger()
        log("probe: DiagnosticReports probe start (read-only)")
        for path in probePaths {
            log("probe: trying \(path)")
            if grant(path), probeEnumerate(path, via: "hotd0g") {
                continue
            }
            let handle = ContainerStore.grantContainerAccess(path)
            log("probe: worse_query \(path) -> handle=\(handle)")
            if handle >= 0 {
                _ = probeEnumerate(path, via: "worse_query")
                worse_query_release(handle)
            }
        }
        log("probe: DiagnosticReports probe done")
    }
}
