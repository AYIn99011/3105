import SwiftUI
import UIKit

@main
struct QingsaoApp: App {
    init() {
        setupLogCapture()
        log("app: Qingsao launching — iOS \(AppInfo.osVersion) (\(AppInfo.osBuild)) \(AppInfo.machineName)")
    }

    var body: some Scene {
        WindowGroup {
            TabView {
                CleanerView()
                    .tabItem { Label("清理", systemImage: "trash") }

                QQImageCleanView()
                    .tabItem { Label("QQ清理", systemImage: "photo.stack") }

                WallpaperView()
                    .tabItem { Label("壁纸", systemImage: "photo.on.rectangle") }

                AnalyticsLogView()
                    .tabItem { Label("分析日志", systemImage: "list.bullet.rectangle") }

                LogView()
                    .tabItem { Label("日志", systemImage: "doc.text") }
            }
            .environment(\.appLanguage, .simplifiedChinese)
            .environment(\.locale, Locale(identifier: "zh-Hans"))
        }
    }
}
