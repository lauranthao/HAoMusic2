import Combine
import Foundation
import os.log

/// One imported LX Music custom-source script.
struct CustomSource: Codable, Identifiable, Hashable, Sendable {
    let id: String
    var name: String
    var summary: String
    var version: String
    var author: String
    var homepage: String
    var script: String
    /// Where an online import came from, for re-downloading.
    var sourceURL: String?
    var isEnabled: Bool
    var importedAt: Date
    /// Platforms and tiers from the last successful load, shown before loading again.
    var capabilities: [String: [String]]?

    var info: [String: String] {
        ["name": name, "description": summary, "version": version, "author": author,
         "homepage": homepage, "rawScript": script]
    }
}

/// The user's imported audio sources: stored in Application Support, tried in
/// list order before the built-in platforms. Scripts are evaluated only when a
/// track needs them or the 音源 page is open. HAo Music ships no scripts;
/// every script here is one the user imported.
@MainActor
final class CustomSourceStore: ObservableObject {
    static let shared = CustomSourceStore()

    enum Status: Equatable {
        case idle
        case loading
        case ready
        case failed(String)
    }

    enum ImportError: LocalizedError {
        case empty, tooLarge, notScript, invalidURL, download(Int)
        /// The script loaded but is unusable; the message is the concrete load error.
        case invalidScript(String)

        var errorDescription: String? {
            switch self {
            case .empty: return String(localized: "文件为空")
            case .tooLarge: return String(localized: "脚本超过 5 MB")
            case .notScript: return String(localized: "不是有效的音源脚本")
            case .invalidURL: return String(localized: "请输入 http 或 https 链接")
            case .download(let status): return String(localized: "下载失败（HTTP \(status)）")
            case .invalidScript(let message): return message
            }
        }
    }

    static let maximumScriptSize = 5 * 1024 * 1024
    private static let log = Logger(subsystem: "sb.moe.kumone", category: "custom-source")

    @Published private(set) var sources: [CustomSource] = []
    @Published private(set) var statuses: [String: Status] = [:]
    @Published private(set) var updateNotices: [String: LXScriptRuntime.UpdateNotice] = [:]

    /// One latency check's state. Only in memory, never written to disk.
    enum Latency: Equatable {
        case measuring
        case measured(milliseconds: Int)
        case failed(String)
    }

    @Published private(set) var latencies: [String: Latency] = [:]

    /// Each script's last resolve time in seconds, in memory only
    /// (Phase 7, I5): the parallel race records it so a script that
    /// is always slow can be seen — and so the picker can rank by
    /// measured speed. This is NOT the latency check above: that one
    /// measures the fixed probe song and is shown in settings; this
    /// one measures real resolves and is never displayed.
    private(set) var lastScriptElapsed: [String: TimeInterval] = [:]

    /// Records one script's resolve time. Called from the parallel
    /// race after every script answers (or fails).
    func recordScriptElapsed(_ id: String, seconds: TimeInterval) {
        lastScriptElapsed[id] = seconds
    }

    /// True while any source is being measured.
    var isMeasuringLatency: Bool { latencies.values.contains { $0 == .measuring } }

    /// The measurement still running for each source, so a second tap
    /// returns the running task instead of starting a second request.
    private var measurements: [String: Task<Void, Never>] = [:]

    private var runtimes: [String: LXScriptRuntime] = [:]
    /// Finishes only once the runtime is registered, so every waiter can use it.
    private var loading: [String: (token: UUID, task: Task<LXScriptRuntime.Capabilities, Error>)] = [:]
    private let fileURL: URL

    init(fileURL: URL = HAoDirectories.applicationSupport("CustomSources").appendingPathComponent("sources.json")) {
        self.fileURL = fileURL
        if let data = try? Data(contentsOf: fileURL),
           let stored = try? JSONDecoder().decode([CustomSource].self, from: data) {
            sources = stored
        }
    }

    var enabledSources: [CustomSource] { sources.filter(\.isEnabled) }
    var hasEnabledSources: Bool { sources.contains(where: \.isEnabled) }

    // MARK: - Import

    /// Imports a script file; an existing source with the same name is replaced.
    @discardableResult
    func importScript(_ data: Data, fileName: String, sourceURL: String? = nil) async throws -> CustomSource {
        guard !data.isEmpty else { throw ImportError.empty }
        guard data.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw ImportError.notScript
        }
        guard text.contains("lx") else { throw ImportError.notScript }
        let fallbackName = (fileName as NSString).deletingPathExtension
        let header = CustomSourceLogic.header(of: text)
        let displayName = header["name"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        // A broken script is rejected here, with its concrete load error,
        // before it replaces anything in the store.
        try await validateScript(text, name: String(displayName.prefix(48)))
        let source = try upsert(script: text, fallbackName: fallbackName, sourceURL: sourceURL)
        _ = try? await capabilities(of: source.id)
        return source
    }

    /// Adds or replaces (by name) a source without loading it.
    @discardableResult
    private func upsert(script text: String, fallbackName: String, sourceURL: String?, isEnabled: Bool? = nil) throws -> CustomSource {
        guard !text.isEmpty else { throw ImportError.empty }
        guard text.utf8.count <= Self.maximumScriptSize else { throw ImportError.tooLarge }
        guard text.contains("lx") else { throw ImportError.notScript }
        let header = CustomSourceLogic.header(of: text)
        let name = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? String(localized: "未命名音源") : fallbackName)
        let existing = sources.firstIndex { $0.name == String(name.prefix(48)) }
        let source = CustomSource(
            id: existing.map { sources[$0].id } ?? UUID().uuidString,
            name: String(name.prefix(48)),
            summary: String((header["description"] ?? "").prefix(200)),
            version: String((header["version"] ?? "").prefix(24)),
            author: String((header["author"] ?? "").prefix(48)),
            homepage: String((header["homepage"] ?? "").prefix(200)),
            script: text,
            sourceURL: sourceURL,
            isEnabled: isEnabled ?? existing.map { sources[$0].isEnabled } ?? true,
            importedAt: Date(),
            capabilities: nil)
        if let existing {
            sources[existing] = source
        } else {
            sources.append(source)
        }
        unload(source.id)
        save()
        // 同名替换也是新脚本：与 setEnabled(true) 一样清掉 .custom 的
        // 失败记忆，否则旧的 noMatch/noStream 记忆会让新脚本在自动切歌
        // 时不被重试。
        Task { await UnblockFailureMemory.shared.remove(source: .custom) }
        return source
    }

    /// Loads a script once in a throwaway sandbox and rejects it when the
    /// load fails or it declares no usable platform — a broken script must
    /// fail at import time with its concrete error, not cost a 12-second
    /// load on every playback. The store is untouched when this throws,
    /// so replacing a good script with a broken one keeps the good one.
    private func validateScript(_ text: String, name: String) async throws {
        let probe = LXScriptRuntime(name: name)
        defer { probe.close() }
        let header = CustomSourceLogic.header(of: text)
        let info = ["name": name, "description": header["description"] ?? "", "version": header["version"] ?? "",
                    "author": header["author"] ?? "", "homepage": header["homepage"] ?? "", "rawScript": text]
        let capabilities = try await probe.load(script: text, info: info)
        guard !capabilities.isEmpty else {
            throw ImportError.invalidScript(String(localized: "脚本没有声明可用的平台"))
        }
    }

    // MARK: - Clipboard

    private struct Export: Codable {
        struct Item: Codable {
            let name: String?
            let script: String
            let sourceURL: String?
            let isEnabled: Bool
        }
        var format = Self.formatName
        var version = 1
        let sources: [Item]
        static let formatName = "hao.custom-sources"
        /// Legacy export wrapper: same shape, accepted on import so a user
        /// moving from another app using this format does not have to
        /// re-import by hand.
        static let legacyFormatName = "coda.custom-sources"
    }

    /// Every source, in order, with its script and on/off state.
    func exportData() throws -> String {
        let export = Export(sources: sources.map { .init(name: $0.name, script: $0.script, sourceURL: $0.sourceURL, isEnabled: $0.isEnabled) })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(export), as: UTF8.self)
    }

    /// Imports an export from `exportData`, a single script, or download links
    /// (one per line). Returns how many sources were added or replaced.
    func importData(_ text: String) async throws -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw ImportError.empty }
        if let data = trimmed.data(using: .utf8),
           let export = try? JSONDecoder().decode(Export.self, from: data),
           export.format == Export.formatName || export.format == Export.legacyFormatName {
            var count = 0
            var lastError: Error?
            for item in export.sources {
                do {
                    guard item.script.contains("lx") else { throw ImportError.notScript }
                    let header = CustomSourceLogic.header(of: item.script)
                    let displayName = header["name"].flatMap { $0.isEmpty ? nil : $0 }
                        ?? (item.name?.isEmpty == false ? item.name! : String(localized: "未命名音源"))
                    try await validateScript(item.script, name: String(displayName.prefix(48)))
                    if (try? upsert(script: item.script, fallbackName: item.name ?? "", sourceURL: item.sourceURL, isEnabled: item.isEnabled)) != nil {
                        count += 1
                    }
                } catch {
                    lastError = error
                }
            }
            guard count > 0 else { throw lastError ?? ImportError.notScript }
            Task { await loadEnabled() }
            return count
        }
        let lines = trimmed.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        if lines.allSatisfy({ $0.lowercased().hasPrefix("http://") || $0.lowercased().hasPrefix("https://") }) {
            var count = 0
            var lastError: Error?
            for line in lines {
                do { _ = try await importOnline(line); count += 1 } catch { lastError = error }
            }
            if count == 0, let lastError { throw lastError }
            return count
        }
        guard trimmed.contains("lx") else { throw ImportError.notScript }
        let header = CustomSourceLogic.header(of: trimmed)
        let displayName = header["name"].flatMap { $0.isEmpty ? nil : $0 } ?? String(localized: "未命名音源")
        try await validateScript(trimmed, name: String(displayName.prefix(48)))
        let source = try upsert(script: trimmed, fallbackName: "", sourceURL: nil)
        _ = try? await capabilities(of: source.id)
        return 1
    }

    func importOnline(_ address: String) async throws -> CustomSource {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { throw ImportError.invalidURL }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw ImportError.download(http.statusCode)
        }
        return try await importScript(data, fileName: url.lastPathComponent, sourceURL: url.absoluteString)
    }

    // MARK: - Editing

    func setEnabled(_ id: String, _ enabled: Bool) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        sources[index].isEnabled = enabled
        if !enabled {
            unload(id)
        } else {
            // A newly enabled script gets tried even if an earlier script
            // already missed the same song within the 10-minute window.
            Task { await UnblockFailureMemory.shared.remove(source: .custom) }
        }
        save()
    }

    /// Reorders for a List's `onMove`: `destination` counts the moved
    /// items when they sit before it, so it is converted to post-removal
    /// coordinates first. (The store imports Combine, not SwiftUI, so the
    /// framework's `Array.move` is not available here.)
    func move(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var updated = sources
        let moving = offsets.map { sources[$0] }
        for index in offsets.sorted(by: >) { updated.remove(at: index) }
        let removedBefore = offsets.filter { $0 < destination }.count
        let insertion = max(0, min(destination - removedBefore, updated.count))
        updated.insert(contentsOf: moving, at: insertion)
        sources = updated
        save()
    }

    /// Moves one source one step up (`-1`) or down (`+1`), for the row
    /// context menu. No-op at the ends.
    func moveSource(_ id: String, by offset: Int) {
        guard let index = sources.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard destination >= 0, destination < sources.count else { return }
        sources.swapAt(index, destination)
        save()
    }

    func remove(_ id: String) {
        unload(id)
        sources.removeAll { $0.id == id }
        statuses[id] = nil
        updateNotices[id] = nil
        save()
    }

    func reload(_ id: String) async {
        unload(id)
        _ = try? await capabilities(of: id)
    }

    /// Loads every enabled script so the settings page can show what each offers.
    func loadEnabled() async {
        await withTaskGroup(of: Void.self) { group in
            for source in enabledSources where runtimes[source.id] == nil && loading[source.id] == nil {
                group.addTask { _ = try? await self.capabilities(of: source.id) }
            }
        }
    }

    // MARK: - Latency

    /// Measures every enabled source, each in its own task so they run
    /// in parallel. Every check is a real request — some services count
    /// it against a quota — so this only runs when the user asks for it.
    func measureLatencies() {
        for source in enabledSources {
            _ = measureLatency(source.id)
        }
    }

    /// Measures one source, or returns the task already measuring it.
    /// Returns nil when the source does not exist or is not enabled.
    @discardableResult
    func measureLatency(_ id: String) -> Task<Void, Never>? {
        if let running = measurements[id] { return running }
        guard sources.contains(where: { $0.id == id && $0.isEnabled }) else { return nil }
        let task = Task { [weak self] in
            guard let self else { return }
            self.latencies[id] = .measuring
            defer { self.measurements[id] = nil }
            do {
                // Loading the script is not timed: the clock starts
                // inside the measurement, when the script is asked
                // for an address.
                let (runtime, capabilities) = try await self.runtime(for: id)
                let milliseconds = try await CustomAudioSourceProvider().measureLatency(runtime: runtime, capabilities: capabilities)
                guard !Task.isCancelled else { return }
                self.latencies[id] = .measured(milliseconds: milliseconds)
            } catch {
                guard !Task.isCancelled else { return }
                self.latencies[id] = .failed(PlaybackFailure.describe(error))
            }
        }
        measurements[id] = task
        return task
    }

    // MARK: - Runtimes

    /// The loaded runtime and its declared platforms, loading the script on first use.
    func runtime(for id: String) async throws -> (LXScriptRuntime, LXScriptRuntime.Capabilities) {
        let capabilities = try await capabilities(of: id)
        guard let runtime = runtimes[id] else { throw LXScriptRuntime.RuntimeError.notLoaded }
        return (runtime, capabilities)
    }

    @discardableResult
    private func capabilities(of id: String) async throws -> LXScriptRuntime.Capabilities {
        if let pending = loading[id] { return try await pending.task.value }
        guard let source = sources.first(where: { $0.id == id }) else { throw LXScriptRuntime.RuntimeError.notLoaded }
        if runtimes[id] != nil { return source.capabilities ?? [:] }

        let runtime = LXScriptRuntime(name: source.name)
        runtime.onUpdateNotice = { [weak self] notice in
            Task { @MainActor in self?.updateNotices[id] = notice }
        }
        statuses[id] = .loading
        let token = UUID()
        let task = Task { try await self.load(source, into: runtime, token: token) }
        loading[id] = (token, task)
        return try await task.value
    }

    private func load(_ source: CustomSource, into runtime: LXScriptRuntime, token: UUID) async throws -> LXScriptRuntime.Capabilities {
        let id = source.id
        do {
            let capabilities = try await runtime.load(script: source.script, info: source.info)
            // A newer import, reload or removal replaced this load while it ran.
            guard loading[id]?.token == token else { throw LXScriptRuntime.RuntimeError.notLoaded }
            loading[id] = nil
            runtimes[id] = runtime
            statuses[id] = capabilities.isEmpty ? .failed(String(localized: "脚本没有声明可用的平台")) : .ready
            if let index = sources.firstIndex(where: { $0.id == id }), sources[index].capabilities != capabilities {
                sources[index].capabilities = capabilities
                save()
            }
            return capabilities
        } catch {
            runtime.close()
            // Only the load that still owns the token clears it and writes
            // the status; a replaced load must not overwrite the new one.
            if loading[id]?.token == token {
                loading[id] = nil
                statuses[id] = .failed(error.localizedDescription)
            }
            Self.log.error("load script=\(source.name, privacy: .public) error=\(error.localizedDescription, privacy: .public)")
            throw error
        }
    }

    private func unload(_ id: String) {
        measurements[id]?.cancel()
        measurements[id] = nil
        latencies[id] = nil
        loading[id]?.task.cancel()
        loading[id] = nil
        runtimes.removeValue(forKey: id)?.close()
        statuses[id] = .idle
        updateNotices[id] = nil
    }

    private func save() {
        do {
            let data = try JSONEncoder().encode(sources)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            Self.log.error("save error=\(error.localizedDescription, privacy: .public)")
        }
    }
}
