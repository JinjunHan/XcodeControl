//
//  AppNameReader.swift
//  XcodeControl
//

import Foundation

/// 只读本地元数据，避免为列表中每个工程启动一次 xcodebuild 或解析依赖。
struct AppNameReader {
    private let language: String
    private var inputs: [String: Date] = [:]

    @concurrent
    static func read(
        _ project: XcodeProject, language: String, product: URL? = nil
    ) async -> AppNameRecord? {
        let cached = project.cachedAppName
        let url = URL(fileURLWithPath: project.lastKnownPath)
        guard FileManager.default.fileExists(atPath: url.path) else { return cached }
        if product == nil, let cached, cached.language == language,
           cached.modificationDates.allSatisfy({ modified($0.key) == $0.value }) {
            return cached
        }

        var reader = AppNameReader(language: language)
        let sourceName = reader.sourceName(for: project, at: url)
        // 编译后的 plist 已展开 xcconfig、条件设置和构建变量。仅用源码文件判定失效，
        // 这样清理 DerivedData 后仍能显示上次构建的名字。
        let builtName = product.flatMap { reader.builtName(at: $0) }
        guard let name = builtName ?? sourceName else { return nil }
        return AppNameRecord(name: name, language: language, modificationDates: reader.inputs)
    }

    private static func modified(_ path: String) -> Date {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        return attributes?[.modificationDate] as? Date ?? .distantPast
    }

    private mutating func track(_ url: URL) {
        inputs[url.path] = Self.modified(url.path)
    }

    private typealias Object = [String: Any]

    private struct Target {
        let id: String
        let name: String
        let bundle: URL
        let settings: [String: String]
    }

    private mutating func sourceName(for project: XcodeProject, at url: URL) -> String? {
        if project.kind == .workspace { track(url.appendingPathComponent("contents.xcworkspacedata")) }
        let bundles = SharedSchemeMetadataReader.projectBundles(referencedBy: url, kind: project.kind)
            .filter { !$0.pathComponents.contains("Pods") }
        let launchID = project.lastScheme.flatMap { scheme in
            launchTargetID(scheme: scheme, containers: project.kind == .workspace ? [url] + bundles : bundles)
        }
        var apps: [Target] = []
        for bundle in bundles {
            guard !Task.isCancelled else { return nil }
            track(bundle.appendingPathComponent("project.pbxproj"))
            guard let (root, objects) = SharedSchemeMetadataReader.projectContents(in: bundle) else { continue }

            func settings(_ owner: Object) -> [String: String] {
                guard let key = owner["buildConfigurationList"] as? String,
                      let list = objects[key] as? Object,
                      let ids = list["buildConfigurations"] as? [String] else { return [:] }
                let configs = ids.compactMap { objects[$0] as? Object }
                let config = configs.first { $0["name"] as? String == project.lastConfiguration } ?? configs.first
                let values = config?["buildSettings"] as? Object ?? [:]
                return values.compactMapValues { $0 as? String }
            }

            let base = settings(root)
            for id in root["targets"] as? [String] ?? [] {
                guard let target = objects[id] as? Object,
                      target["productType"] as? String == "com.apple.product-type.application",
                      let name = target["name"] as? String else { continue }
                var merged = base.merging(settings(target)) { $1 == "$(inherited)" ? $0 : $1 }
                merged["CONFIGURATION"] = project.lastConfiguration
                apps.append(Target(id: id, name: name, bundle: bundle, settings: merged))
            }
        }

        // 自定义 Scheme 名可以与 Target 完全不同。无法唯一定位时避免误用另一个 App。
        let matches = apps.filter { app in
            if let launchID { return app.id == launchID }
            return app.name == (project.lastScheme ?? project.name)
        }
        if matches.count == 1 { return sourceName(for: matches[0]) }
        if launchID == nil, apps.count == 1 { return sourceName(for: apps[0]) }
        return nil
    }

    private mutating func launchTargetID(scheme: String, containers: [URL]) -> String? {
        guard !scheme.contains("/") else { return nil }
        for container in containers {
            let file = container.appendingPathComponent("xcshareddata/xcschemes/\(scheme).xcscheme")
            track(file)
            guard let data = try? Data(contentsOf: file),
                  let xml = try? XMLDocument(data: data, options: .nodeLoadExternalEntitiesNever),
                  let node = try? xml.nodes(forXPath: "//LaunchAction/BuildableProductRunnable/BuildableReference/@BlueprintIdentifier").first
            else { continue }
            return node.stringValue
        }
        return nil
    }

    private mutating func sourceName(for app: Target) -> String? {
        let root = app.bundle.deletingLastPathComponent()
        var values = app.settings
        values["SRCROOT"] = root.path
        values["PROJECT_DIR"] = root.path
        values["PROJECT_NAME"] = app.bundle.deletingPathExtension().lastPathComponent
        values["TARGET_NAME"] = app.name
        values["PRODUCT_NAME"] = values["PRODUCT_NAME"] ?? app.name

        // 支持嵌套设置（如 Info.plist → PRODUCT_NAME → TARGET_NAME），循环或未解析的变量不展示。
        func expand(_ raw: String?) -> String? {
            guard var text = raw else { return nil }
            for _ in 0..<8 {
                if !text.contains("$("), !text.contains("${") {
                    return Self.clean(text)
                }
                let next = text.replacing(#/\$\((\w+)\)|\$\{(\w+)\}/#) { match in
                    guard let key = match.1 ?? match.2 else { return String(match.0) }
                    return values[String(key)] ?? String(match.0)
                }
                guard next != text, next.utf8.count < 4096 else { return nil }
                text = next
            }
            return nil
        }

        var info: Object = [:]
        var folder = root.appendingPathComponent(app.name)
        if let path = expand(values["INFOPLIST_FILE"]) {
            let file = URL(fileURLWithPath: path, relativeTo: root).standardizedFileURL
            track(file)
            info = Self.plist(file)
            folder = file.deletingLastPathComponent()
        }
        let localized = localizedInfo(in: folder, trackChanges: true)
        let candidates = [
            localized["CFBundleDisplayName"] as? String,
            values["INFOPLIST_KEY_CFBundleDisplayName"], info["CFBundleDisplayName"] as? String,
            localized["CFBundleName"] as? String,
            values["INFOPLIST_KEY_CFBundleName"], info["CFBundleName"] as? String,
            values["PRODUCT_NAME"]
        ]
        for candidate in candidates {
            if let name = expand(candidate) { return name }
        }
        return nil
    }

    private mutating func builtName(at product: URL) -> String? {
        guard product.pathExtension == "app" else { return nil }
        let macInfo = product.appendingPathComponent("Contents/Info.plist")
        let mac = FileManager.default.fileExists(atPath: macInfo.path)
        let info = Self.plist(mac ? macInfo : product.appendingPathComponent("Info.plist"))
        let resources = mac ? product.appendingPathComponent("Contents/Resources") : product
        let localized = localizedInfo(in: resources, trackChanges: false)
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = Self.clean(localized[key] as? String) ?? Self.clean(info[key] as? String) {
                return name
            }
        }
        return nil
    }

    private mutating func localizedInfo(in folder: URL, trackChanges: Bool) -> Object {
        let base = String(language.prefix { $0 != "-" })
        let tags = language == base ? [language] : [language, base]
        for tag in tags {
            let file = folder.appendingPathComponent("\(tag).lproj/InfoPlist.strings")
            if trackChanges { track(file) }
            let strings = Self.plist(file)
            if !strings.isEmpty { return strings }
        }
        // String Catalog 在编译后会生成上面的 .strings 文件，未构建时直接读源码。
        guard trackChanges else { return [:] }
        let catalog = folder.appendingPathComponent("InfoPlist.xcstrings")
        track(catalog)
        guard let data = try? Data(contentsOf: catalog),
              let root = try? JSONSerialization.jsonObject(with: data) as? Object,
              let entries = root["strings"] as? [String: Object] else { return [:] }
        var result: Object = [:]
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            guard let translations = entries[key]?["localizations"] as? [String: Object] else { continue }
            for tag in tags {
                if let unit = translations[tag]?["stringUnit"] as? Object, let value = unit["value"] as? String {
                    result[key] = value
                    break
                }
            }
        }
        return result
    }

    private static func plist(_ url: URL) -> Object {
        guard let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil)
        else { return [:] }
        return object as? Object ?? [:]
    }

    private static func clean(_ raw: String?) -> String? {
        guard let name = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty, !name.contains("$("), !name.contains("${") else { return nil }
        return name
    }
}
