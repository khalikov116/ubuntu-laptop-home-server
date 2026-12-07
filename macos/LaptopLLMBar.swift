import AppKit
import Foundation
import SwiftUI

enum ServerModel: String, CaseIterable, Identifiable {
    case fast4b = "fast"
    case code9b = "code"
    case uncensored35b = "uncensored"

    var id: String { rawValue }

    var shortTitle: String {
        switch self {
        case .fast4b: return "Qwen 3.5 · 4B"
        case .code9b: return "Qwen 3.5 · 9B"
        case .uncensored35b: return "Qwen 4 · 35B"
        }
    }

    var subtitle: String {
        switch self {
        case .fast4b: return "Быстрая (логи / текст)"
        case .code9b: return "Кодинг и тесты"
        case .uncensored35b: return "Без цензуры (MoE)"
        }
    }

    var cliFlag: String {
        switch self {
        case .fast4b: return "--fast"
        case .code9b: return "--code"
        case .uncensored35b: return "--uncensored"
        }
    }
}

struct Qwen4DownloadInfo: Decodable {
    let ready: Bool?
    let state: String?
    let percent: Double?
    let downloaded_gib: Double?
    let total_gib: Double?
}

struct ServerStatus: Decodable {
    let cpu_percent: Double?
    let mem_total_gib: Double?
    let mem_used_gib: Double?
    let mem_avail_gib: Double?
    let mem_percent: Double?
    let disk_total_gib: Double?
    let disk_used_gib: Double?
    let disk_free_gib: Double?
    let disk_percent: Double?
    let pkg_temp_c: Double?
    let fan1_input: Int?
    let loaded_models: [String]?
    let qwen4_status: Qwen4DownloadInfo?
    let hostname: String?
    let ping_ms: Double?
    let route: String?
}

struct ChatMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let role: String
    let content: String
    let modelTitle: String
    let telemetry: String

    init(id: UUID = UUID(), role: String, content: String, modelTitle: String = "", telemetry: String = "") {
        self.id = id
        self.role = role
        self.content = content
        self.modelTitle = modelTitle
        self.telemetry = telemetry
    }
}

final class ServerStore: ObservableObject {
    @Published var status: ServerStatus?
    @Published var isRefreshing = false
    @Published var statusError: String?

    @Published var selectedModel: ServerModel = .uncensored35b
    @Published var enableThink = false
    @Published var promptText = ""
    @Published var messages: [ChatMessage] = []
    @Published var generationError: String?
    @Published var isGenerating = false
    @Published var elapsedSeconds = 0
    @Published var isPinned = false
    @Published var copiedMessageID: UUID?

    @Published var savedMemory = ""
    @Published var showMemoryEditor = false
    @Published var isSavingMemory = false
    @Published var memorySavedToast = false

    private let scriptPath: String = {
        if let envPath = ProcessInfo.processInfo.environment["LAPTOP_LLM_SCRIPT"], !envPath.isEmpty {
            return envPath
        }
        let repoRoot = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRoot.appendingPathComponent("scripts/laptop_llm.py").path
    }()
    private let memoryFileURL: URL
    private var activeGenProcess: Process?
    private var elapsedTimer: Timer?
    private var pollTimer: Timer?

    var onStatusUpdated: ((ServerStatus?, String?) -> Void)?
    var onPinChanged: ((Bool) -> Void)?
    var onCloseRequested: (() -> Void)?

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("LaptopLLMBar", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.memoryFileURL = dir.appendingPathComponent("memory.txt")
        if let loaded = try? String(contentsOf: memoryFileURL, encoding: .utf8) {
            self.savedMemory = loaded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    func persistMemory(_ text: String) {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        savedMemory = cleaned
        do {
            let dir = memoryFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if cleaned.isEmpty {
                try? FileManager.default.removeItem(at: memoryFileURL)
            } else {
                try cleaned.write(to: memoryFileURL, atomically: true, encoding: .utf8)
            }
        } catch {
            generationError = "Не удалось сохранить память: \(error.localizedDescription)"
        }
    }

    private func makeProcess(args: [String]) -> Process {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = [scriptPath] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin"
        env["HOME"] = FileManager.default.homeDirectoryForCurrentUser.path
        env["PYTHONIOENCODING"] = "utf-8"
        proc.environment = env
        return proc
    }

    func refreshStatus() {
        if isRefreshing { return }
        isRefreshing = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            let proc = self.makeProcess(args: ["--status"])
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                DispatchQueue.main.async {
                    self.isRefreshing = false
                    if proc.terminationStatus == 0,
                       let decoded = try? JSONDecoder().decode(ServerStatus.self, from: outData) {
                        self.status = decoded
                        self.statusError = nil
                        self.onStatusUpdated?(decoded, nil)
                    } else {
                        let msg = String(data: errData, encoding: .utf8)?
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let errText = (msg?.isEmpty == false) ? msg : "Сервер недоступен"
                        self.statusError = errText
                        self.onStatusUpdated?(self.status, errText)
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.isRefreshing = false
                    self.statusError = error.localizedDescription
                    self.onStatusUpdated?(self.status, error.localizedDescription)
                }
            }
        }
    }

    func startPopoverPolling() {
        refreshStatus()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 6.0, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    func stopPopoverPolling() {
        pollTimer?.invalidate()
        pollTimer = nil
    }

    func togglePinned() {
        isPinned.toggle()
        onPinChanged?(isPinned)
    }

    private func buildAPIMessages(from history: [ChatMessage]) -> [[String: String]] {
        var apiMsgs: [[String: String]] = []
        let mem = savedMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mem.isEmpty {
            apiMsgs.append([
                "role": "system",
                "content": "Сохранённая долговременная память о контексте и предпочтениях пользователя:\n\(mem)"
            ])
        }
        for msg in history.suffix(12) {
            apiMsgs.append(["role": msg.role, "content": msg.content])
        }
        return apiMsgs
    }

    func sendPrompt() {
        let trimmed = promptText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isGenerating, !isSavingMemory else { return }

        promptText = ""
        let userMsg = ChatMessage(role: "user", content: trimmed)
        messages.append(userMsg)

        isGenerating = true
        generationError = nil
        elapsedSeconds = 0

        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.elapsedSeconds += 1
        }

        let model = selectedModel
        let useThink = enableThink
        let apiMsgs = buildAPIMessages(from: messages)
        let reqPayload: [String: Any] = [
            "model": model.rawValue,
            "think": useThink,
            "keep_alive_s": 120,
            "messages": apiMsgs,
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: reqPayload) else {
            isGenerating = false
            elapsedTimer?.invalidate()
            generationError = "Ошибка сериализации запроса"
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let proc = self.makeProcess(args: ["--chat-json"])
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            DispatchQueue.main.async {
                self.activeGenProcess = proc
            }

            do {
                try proc.run()
                inPipe.fileHandleForWriting.write(payloadData)
                try? inPipe.fileHandleForWriting.close()

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let outText = (String(data: outData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let errText = (String(data: errData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                DispatchQueue.main.async {
                    self.activeGenProcess = nil
                    self.isGenerating = false
                    self.elapsedTimer?.invalidate()
                    self.elapsedTimer = nil

                    if proc.terminationReason == .uncaughtSignal {
                        self.generationError = "Запрос остановлен"
                    } else if proc.terminationStatus == 0 {
                        let assistantMsg = ChatMessage(
                            role: "assistant",
                            content: outText,
                            modelTitle: model.shortTitle,
                            telemetry: errText
                        )
                        self.messages.append(assistantMsg)
                    } else {
                        self.generationError = errText.isEmpty ? "Ошибка запуска (код \(proc.terminationStatus))" : errText
                    }
                    self.refreshStatus()
                }
            } catch {
                DispatchQueue.main.async {
                    self.activeGenProcess = nil
                    self.isGenerating = false
                    self.elapsedTimer?.invalidate()
                    self.elapsedTimer = nil
                    self.generationError = error.localizedDescription
                }
            }
        }
    }

    func rememberImportantContext() {
        guard !messages.isEmpty, !isGenerating, !isSavingMemory else { return }
        isSavingMemory = true
        generationError = nil

        let transcript = messages.map { msg in
            let who = msg.role == "user" ? "Пользователь" : "Ассистент"
            return "\(who): \(msg.content)"
        }.joined(separator: "\n\n")

        let existing = savedMemory.trimmingCharacters(in: .whitespacesAndNewlines)
        let oldBlock = existing.isEmpty ? "(пусто)" : existing
        let instruction = """
        Сожми диалог и обнови долговременную памятку контекста. Оставь ТОЛЬКО важные факты, цели, выбранный стек/архитектуру, ограничения, имена файлов/сервисов и ключевые решения (до 8 коротких буллетов на русском языке, без приветствий и воды). Если была старая память — аккуратно объедини её с новыми фактами.

        Старая память:
        \(oldBlock)

        Текущий диалог:
        \(transcript)
        """

        let model = selectedModel
        let reqPayload: [String: Any] = [
            "model": model.rawValue,
            "think": false,
            "keep_alive_s": 120,
            "max_tokens": 450,
            "messages": [
                ["role": "user", "content": instruction]
            ],
        ]
        guard let payloadData = try? JSONSerialization.data(withJSONObject: reqPayload) else {
            isSavingMemory = false
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let proc = self.makeProcess(args: ["--chat-json"])
            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            do {
                try proc.run()
                inPipe.fileHandleForWriting.write(payloadData)
                try? inPipe.fileHandleForWriting.close()

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let outText = (String(data: outData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let errText = (String(data: errData, encoding: .utf8) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.isSavingMemory = false
                    if proc.terminationStatus == 0, !outText.isEmpty {
                        self.persistMemory(outText)
                        self.memorySavedToast = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
                            self?.memorySavedToast = false
                        }
                    } else {
                        self.generationError = errText.isEmpty ? "Не удалось сжать контекст" : errText
                    }
                    self.refreshStatus()
                }
            } catch {
                DispatchQueue.main.async {
                    self.isSavingMemory = false
                    self.generationError = error.localizedDescription
                }
            }
        }
    }

    func startNewChat() {
        guard !isGenerating else { return }
        messages.removeAll()
        generationError = nil
    }

    func stopGeneration() {
        activeGenProcess?.terminate()
    }

    func copyMessage(_ msg: ChatMessage) {
        guard !msg.content.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(msg.content, forType: .string)
        copiedMessageID = msg.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            if self?.copiedMessageID == msg.id {
                self?.copiedMessageID = nil
            }
        }
    }
}

struct MetricCard: View {
    let title: String
    let valueText: String
    let subText: String
    let progress: Double?
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(valueText)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .foregroundStyle(tint)
            }
            if let progress {
                ProgressView(value: min(max(progress, 0), 100), total: 100)
                    .tint(tint)
                    .controlSize(.small)
            }
            Text(subText)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.75))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

struct PopoverContentView: View {
    @ObservedObject var store: ServerStore

    private var tempColor: Color {
        guard let t = store.status?.pkg_temp_c else { return .secondary }
        if t >= 75 { return .red }
        if t >= 60 { return .orange }
        return .green
    }

    private var cpuColor: Color {
        guard let c = store.status?.cpu_percent else { return .secondary }
        if c >= 85 { return .red }
        if c >= 50 { return .orange }
        return .blue
    }

    private var memColor: Color {
        guard let m = store.status?.mem_percent else { return .secondary }
        if m >= 85 { return .red }
        if m >= 65 { return .orange }
        return .purple
    }

    private var diskColor: Color {
        guard let d = store.status?.disk_percent else { return .secondary }
        if d >= 88 { return .red }
        if d >= 70 { return .orange }
        return .teal
    }

    var body: some View {
        VStack(spacing: 10) {
            // Header
            HStack(spacing: 8) {
                Circle()
                    .fill(store.status != nil && store.statusError == nil ? Color.green : (store.statusError != nil ? Color.red : Color.orange))
                    .frame(width: 8, height: 8)

                VStack(alignment: .leading, spacing: 1) {
                    Text(store.status?.hostname ?? "ubuntu-laptop")
                        .font(.system(size: 13, weight: .bold))
                    if let ping = store.status?.ping_ms {
                        let route = store.status?.route ?? "SSH"
                        Text("\(route) · \(Int(ping.rounded())) мс")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else if let err = store.statusError {
                        Text(err)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    } else {
                        Text("Подключение…")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    store.refreshStatus()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12))
                }
                .buttonStyle(.borderless)
                .disabled(store.isRefreshing)
                .help("Обновить телеметрию")

                Button {
                    store.togglePinned()
                } label: {
                    Image(systemName: store.isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 12))
                        .foregroundStyle(store.isPinned ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.borderless)
                .help(store.isPinned ? "Открепить окно" : "Закрепить окно поверх")

                Button {
                    store.isPinned = false
                    store.onPinChanged?(false)
                    store.onCloseRequested?()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Свернуть в верхнюю панель")

                Button {
                    NSApp.terminate(nil)
                } label: {
                    Image(systemName: "power")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Выйти из LaptopLLMBar")
            }

            // 2x2 Telemetry Grid
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                let cpuPct = store.status?.cpu_percent
                MetricCard(
                    title: "Процессор",
                    valueText: cpuPct.map { String(format: "%.1f%%", $0) } ?? "—",
                    subText: "i5-12450H · 12 потоков",
                    progress: cpuPct ?? 0,
                    tint: cpuColor
                )

                let temp = store.status?.pkg_temp_c
                let rpm = store.status?.fan1_input
                MetricCard(
                    title: "Температура",
                    valueText: temp.map { String(format: "%.0f °C", $0) } ?? "—",
                    subText: rpm.map { $0 > 0 ? "Кулер: \($0) RPM" : "Кулер: 0 RPM (тихо)" } ?? "Кулер: —",
                    progress: temp.map { min(100.0, max(0.0, ($0 - 20.0) / 70.0 * 100.0)) } ?? 0,
                    tint: tempColor
                )

                let memUsed = store.status?.mem_used_gib
                let memTotal = store.status?.mem_total_gib
                let memPct = store.status?.mem_percent
                let memAvail = store.status?.mem_avail_gib
                MetricCard(
                    title: "Память (RAM)",
                    valueText: memPct.map { String(format: "%.1f%%", $0) } ?? "—",
                    subText: (memUsed != nil && memTotal != nil && memAvail != nil)
                        ? String(format: "%.1f / %.1f ГБ (своб. %.1f)", memUsed!, memTotal!, memAvail!)
                        : "—",
                    progress: memPct ?? 0,
                    tint: memColor
                )

                let diskUsed = store.status?.disk_used_gib
                let diskTotal = store.status?.disk_total_gib
                let diskFree = store.status?.disk_free_gib
                let diskPct = store.status?.disk_percent
                MetricCard(
                    title: "Диск (NVMe)",
                    valueText: diskPct.map { String(format: "%.1f%%", $0) } ?? "—",
                    subText: (diskUsed != nil && diskTotal != nil && diskFree != nil)
                        ? String(format: "%.0f / %.0f ГБ (своб. %.0f)", diskUsed!, diskTotal!, diskFree!)
                        : "—",
                    progress: diskPct ?? 0,
                    tint: diskColor
                )
            }

            Divider()

            // Model Selector
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Модель")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Toggle("Think", isOn: $store.enableThink)
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .font(.caption)
                }

                Picker("", selection: $store.selectedModel) {
                    ForEach(ServerModel.allCases) { model in
                        Text(model.shortTitle).tag(model)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                HStack {
                    Text(store.selectedModel.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if store.selectedModel == .uncensored35b,
                       let q4 = store.status?.qwen4_status,
                       q4.ready != true {
                        Text(String(format: "Загрузка %.1f%%", q4.percent ?? 0))
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.orange)
                    } else if let loaded = store.status?.loaded_models, !loaded.isEmpty {
                        Text("RAM: тёплая (2м)")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.orange)
                    } else {
                        Text("RAM в простое: 0")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                }
            }

            // Context & Memory Bar
            HStack(spacing: 6) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        store.showMemoryEditor.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.savedMemory.isEmpty ? Color.secondary.opacity(0.4) : Color.green)
                            .frame(width: 6, height: 6)
                        Text("🧠 Память")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Просмотреть или отредактировать долговременную память")

                Spacer()

                Button {
                    store.rememberImportantContext()
                } label: {
                    if store.isSavingMemory {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("Сжимаю…")
                        }
                    } else if store.memorySavedToast {
                        Text("✓ В памяти")
                            .foregroundStyle(.green)
                    } else {
                        Text("Запомнить контекст")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.messages.isEmpty || store.isGenerating || store.isSavingMemory)
                .help("Сохранить важные факты и решения из текущего диалога в долговременную память")

                Button("Новый чат") {
                    store.startNewChat()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(store.messages.isEmpty || store.isGenerating)
                .help("Очистить текущий диалог (долговременная память сохранится)")
            }

            if store.showMemoryEditor {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("Долговременная память (подставляется во все чаты)")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !store.savedMemory.isEmpty {
                            Button("Очистить") {
                                store.persistMemory("")
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.red)
                        }
                    }
                    TextEditor(text: Binding(
                        get: { store.savedMemory },
                        set: { store.persistMemory($0) }
                    ))
                    .font(.system(size: 11))
                    .scrollContentBackground(.hidden)
                    .padding(5)
                    .frame(height: 68)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    )
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            // Chat Thread
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if store.messages.isEmpty && !store.isGenerating {
                            Text(store.savedMemory.isEmpty
                                 ? "Напиши сообщение — модель помнит контекст диалога и держит кэш 2 минуты."
                                 : "Напиши сообщение — долговременная память подключена к этому диалогу.")
                                .font(.system(size: 12))
                                .foregroundStyle(.tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                        }

                        ForEach(store.messages) { msg in
                            if msg.role == "user" {
                                HStack {
                                    Spacer(minLength: 36)
                                    Text(msg.content)
                                        .font(.system(size: 12))
                                        .textSelection(.enabled)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 7)
                                        .background(Color.accentColor.opacity(0.22))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .id(msg.id)
                            } else {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(msg.modelTitle.isEmpty ? "Сервер" : msg.modelTitle)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Button(store.copiedMessageID == msg.id ? "Скопировано" : "Копировать") {
                                            store.copyMessage(msg)
                                        }
                                        .buttonStyle(.borderless)
                                        .font(.system(size: 10))
                                    }

                                    Text(msg.content)
                                        .font(.system(size: 12))
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    if !msg.telemetry.isEmpty {
                                        Text(msg.telemetry)
                                            .font(.system(size: 9, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .padding(8)
                                .background(Color(nsColor: .controlBackgroundColor).opacity(0.85))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10)
                                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
                                )
                                .id(msg.id)
                            }
                        }

                        if store.isGenerating {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.mini)
                                Text("Думает… \(store.elapsedSeconds)с")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .id("thinking-indicator")
                        }

                        if let err = store.generationError {
                            Text(err)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.red)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .id("error-banner")
                        }
                    }
                    .padding(6)
                }
                .onChange(of: store.messages.count) { _, _ in
                    if let lastId = store.messages.last?.id {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
                .onChange(of: store.isGenerating) { _, generating in
                    if generating {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo("thinking-indicator", anchor: .bottom)
                        }
                    }
                }
            }
            .frame(maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor).opacity(0.78))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.primary.opacity(0.1), lineWidth: 1)
            )

            // Prompt Input
            ZStack(alignment: .topLeading) {
                TextEditor(text: $store.promptText)
                    .font(.system(size: 12.5))
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(height: 68)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Color.primary.opacity(0.15), lineWidth: 1)
                    )

                if store.promptText.isEmpty {
                    Text("Напиши задачу или код… (Enter — отправить, Shift+Enter — новая строка)")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 10)
                        .allowsHitTesting(false)
                }
            }

            // Action Bar
            HStack {
                if !store.promptText.isEmpty {
                    Button("Очистить ввод") {
                        store.promptText = ""
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.isGenerating)
                }

                Spacer()

                if store.isGenerating {
                    Button("Стоп") {
                        store.stopGeneration()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                } else {
                    Button("Отправить") {
                        store.sendPrompt()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(store.promptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSavingMemory)
                }
            }
        }
        .padding(12)
        .frame(width: 420, height: 620)
    }
}

private final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private final class HoverContainerView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    private var trackingRef: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingRef {
            removeTrackingArea(trackingRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }
}

private final class BadgePillView: NSView {
    var onHoverChanged: ((Bool) -> Void)?
    var onClick: (() -> Void)?
    var onDragDeltaX: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onBuildMenu: (() -> NSMenu)?

    private var trackingRef: NSTrackingArea?
    private var isHovering = false
    private var dragStartScreenX: CGFloat = 0
    private var didDrag = false

    private var statusColor: NSColor = .systemOrange
    private var labelText: String = "LLM"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(status: ServerStatus?, error: String?) {
        if let status, error == nil {
            let temp = status.pkg_temp_c
            if let temp {
                labelText = String(format: "%.0f°C", temp)
                if temp >= 75 {
                    statusColor = .systemRed
                } else if temp >= 60 {
                    statusColor = .systemOrange
                } else {
                    statusColor = .systemGreen
                }
            } else {
                labelText = "ON"
                statusColor = .systemGreen
            }
        } else if error != nil {
            statusColor = .systemRed
            labelText = "OFF"
        } else {
            statusColor = .systemOrange
            labelText = "LLM"
        }
        needsDisplay = true
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingRef {
            removeTrackingArea(trackingRef)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingRef = area
    }

    override func mouseEntered(with event: NSEvent) {
        isHovering = true
        needsDisplay = true
        onHoverChanged?(true)
    }

    override func mouseExited(with event: NSEvent) {
        isHovering = false
        needsDisplay = true
        onHoverChanged?(false)
    }

    override func mouseDown(with event: NSEvent) {
        dragStartScreenX = NSEvent.mouseLocation.x
        didDrag = false
    }

    override func mouseDragged(with event: NSEvent) {
        let nowX = NSEvent.mouseLocation.x
        let dx = nowX - dragStartScreenX
        if !didDrag && abs(dx) < 3 {
            return
        }
        didDrag = true
        dragStartScreenX = nowX
        onDragDeltaX?(dx)
    }

    override func mouseUp(with event: NSEvent) {
        if didDrag {
            onDragEnd?()
        } else {
            onClick?()
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onBuildMenu?()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let pillH: CGFloat = 22
        let pillW: CGFloat = bounds.width - 6
        let pillRect = NSRect(
            x: 3,
            y: ((bounds.height - pillH) * 0.5).rounded(),
            width: pillW,
            height: pillH
        )
        let path = CGPath(roundedRect: pillRect, cornerWidth: 11, cornerHeight: 11, transform: nil)

        ctx.saveGState()
        ctx.addPath(path)
        ctx.setFillColor(NSColor.black.withAlphaComponent(isHovering ? 0.94 : 0.82).cgColor)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(isHovering ? 0.45 : 0.22).cgColor)
        ctx.setLineWidth(0.9)
        ctx.strokePath()
        ctx.restoreGState()

        // Status dot
        let dotSize: CGFloat = 6
        let dotRect = CGRect(x: pillRect.minX + 8, y: pillRect.midY - dotSize * 0.5, width: dotSize, height: dotSize)
        ctx.setFillColor(statusColor.cgColor)
        ctx.fillEllipse(in: dotRect)

        // CPU SF Symbol
        if let sym = NSImage(systemSymbolName: "cpu", accessibilityDescription: "Laptop LLM") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            if let tinted = sym.withSymbolConfiguration(cfg) {
                tinted.isTemplate = true
                NSColor.white.withAlphaComponent(0.92).set()
                let iconRect = NSRect(x: dotRect.maxX + 5, y: pillRect.midY - 6.5, width: 13, height: 13)
                tinted.draw(in: iconRect)
            }
        }

        // Temperature / state text
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.95),
        ]
        let attrStr = NSAttributedString(string: labelText, attributes: attrs)
        let strSize = attrStr.size()
        let strPoint = NSPoint(
            x: pillRect.maxX - strSize.width - 8,
            y: pillRect.midY - strSize.height * 0.5 - 0.5
        )
        attrStr.draw(at: strPoint)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private static let badgeWidth: CGFloat = 88
    private static let popoverWidth: CGFloat = 420
    private static let popoverHeight: CGFloat = 620
    private static let badgeXKey = "LaptopLLMBar.badgeX"

    private let store = ServerStore()
    private var badgePanel: NSPanel!
    private var badgeView: BadgePillView!
    private var dropdownPanel: KeyablePanel!

    private var badgeHovered = false
    private var dropdownHovered = false
    private var openTimer: Timer?
    private var closeTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var outsideClickMonitor: Any?
    private var keyDownMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupEditMenu()
        setupPanels()

        store.onStatusUpdated = { [weak self] status, error in
            self?.badgeView.update(status: status, error: error)
        }
        store.onPinChanged = { [weak self] pinned in
            if !pinned {
                self?.scheduleCloseIfUnhovered()
            }
        }
        store.onCloseRequested = { [weak self] in
            self?.hideDropdownAnimated()
        }

        badgePanel.orderFrontRegardless()
        // Open immediately on first launch so the user sees both the notch-side pill and the window right away.
        store.isPinned = true
        showDropdown(activate: true)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.repositionPanels()
        }

        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self else { return }
            if self.dropdownPanel.isVisible && !self.store.isPinned && !self.store.isGenerating {
                self.hideDropdownAnimated()
            }
        }

        keyDownMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            guard self.dropdownPanel.isVisible,
                  self.dropdownPanel.isKeyWindow,
                  !self.store.showMemoryEditor,
                  let tv = self.dropdownPanel.firstResponder as? NSTextView,
                  !tv.hasMarkedText(),
                  (event.keyCode == 36 || event.keyCode == 76) else {
                return event
            }
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.shift) {
                return event
            }
            if !self.store.isGenerating {
                self.store.sendPrompt()
            }
            return nil
        }
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
        }
        if let keyDownMonitor {
            NSEvent.removeMonitor(keyDownMonitor)
        }
    }

    private func targetScreen() -> NSScreen? {
        NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 })
            ?? NSScreen.main
            ?? NSScreen.screens.first
    }

    private func defaultBadgeX(for screen: NSScreen) -> CGFloat {
        if let auxLeft = screen.auxiliaryTopLeftArea {
            return max(360, auxLeft.maxX - 185)
        }
        return screen.frame.midX - 180
    }

    private func setupPanels() {
        let initialScreen = targetScreen()
        let barHeight = max(28, initialScreen?.safeAreaInsets.top ?? 32)

        badgeView = BadgePillView(frame: NSRect(x: 0, y: 0, width: Self.badgeWidth, height: barHeight))
        badgePanel = NSPanel(
            contentRect: NSRect(x: 460, y: 900, width: Self.badgeWidth, height: barHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        badgePanel.isOpaque = false
        badgePanel.backgroundColor = .clear
        badgePanel.hasShadow = false
        badgePanel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 3)
        badgePanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        badgePanel.hidesOnDeactivate = false
        badgePanel.contentView = badgeView

        dropdownPanel = KeyablePanel(
            contentRect: NSRect(x: 320, y: 300, width: Self.popoverWidth, height: Self.popoverHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        dropdownPanel.isOpaque = false
        dropdownPanel.backgroundColor = .clear
        dropdownPanel.hasShadow = true
        dropdownPanel.level = .popUpMenu
        dropdownPanel.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]
        dropdownPanel.hidesOnDeactivate = false

        let container = HoverContainerView(frame: NSRect(x: 0, y: 0, width: Self.popoverWidth, height: Self.popoverHeight))
        container.wantsLayer = true

        let visualEffect = NSVisualEffectView(frame: container.bounds)
        visualEffect.autoresizingMask = [.width, .height]
        visualEffect.material = .popover
        visualEffect.blendingMode = .behindWindow
        visualEffect.state = .active
        visualEffect.wantsLayer = true
        visualEffect.layer?.cornerRadius = 14
        visualEffect.layer?.masksToBounds = true
        visualEffect.layer?.borderWidth = 1
        visualEffect.layer?.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor

        let host = NSHostingView(rootView: PopoverContentView(store: store))
        host.sizingOptions = []
        host.frame = visualEffect.bounds
        host.autoresizingMask = [.width, .height]
        visualEffect.addSubview(host)
        container.addSubview(visualEffect)
        dropdownPanel.contentView = container

        badgeView.onHoverChanged = { [weak self] inside in
            self?.handleBadgeHover(inside)
        }
        badgeView.onClick = { [weak self] in
            self?.handleBadgeClick()
        }
        badgeView.onDragDeltaX = { [weak self] dx in
            self?.moveBadge(by: dx)
        }
        badgeView.onDragEnd = { [weak self] in
            self?.saveBadgePosition()
        }
        badgeView.onBuildMenu = { [weak self] in
            self?.buildContextMenu() ?? NSMenu()
        }
        container.onHoverChanged = { [weak self] inside in
            self?.handleDropdownHover(inside)
        }

        repositionPanels()
    }

    private func repositionPanels() {
        guard let screen = targetScreen() else { return }
        let sf = screen.frame
        let barHeight = max(28, screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : 32)
        let savedX = UserDefaults.standard.object(forKey: Self.badgeXKey) as? CGFloat
        let rawX = savedX ?? defaultBadgeX(for: screen)
        let badgeX = max(sf.minX + 12, min(sf.maxX - Self.badgeWidth - 12, rawX)).rounded()
        let badgeY = (sf.maxY - barHeight).rounded()

        badgePanel.setFrame(
            NSRect(x: badgeX, y: badgeY, width: Self.badgeWidth, height: barHeight),
            display: true
        )
        badgeView.frame = NSRect(x: 0, y: 0, width: Self.badgeWidth, height: barHeight)

        repositionDropdownRelativeToBadge(on: screen, barHeight: barHeight)
    }

    private func repositionDropdownRelativeToBadge(on screen: NSScreen, barHeight: CGFloat) {
        let sf = screen.frame
        let rawPopX = badgePanel.frame.midX - Self.popoverWidth * 0.5
        let clampedPopX = max(sf.minX + 10, min(sf.maxX - Self.popoverWidth - 10, rawPopX)).rounded()
        let popY = (sf.maxY - barHeight - Self.popoverHeight - 6).rounded()
        dropdownPanel.setFrame(
            NSRect(x: clampedPopX, y: popY, width: Self.popoverWidth, height: Self.popoverHeight),
            display: dropdownPanel.isVisible
        )
    }

    private func moveBadge(by dx: CGFloat) {
        guard let screen = targetScreen() else { return }
        let sf = screen.frame
        let barHeight = max(28, screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : 32)
        let newX = max(sf.minX + 12, min(sf.maxX - Self.badgeWidth - 12, badgePanel.frame.minX + dx)).rounded()
        badgePanel.setFrameOrigin(NSPoint(x: newX, y: badgePanel.frame.minY))
        repositionDropdownRelativeToBadge(on: screen, barHeight: barHeight)
    }

    private func saveBadgePosition() {
        UserDefaults.standard.set(badgePanel.frame.minX, forKey: Self.badgeXKey)
    }

    private func resetBadgePosition() {
        UserDefaults.standard.removeObject(forKey: Self.badgeXKey)
        repositionPanels()
    }

    private func handleBadgeHover(_ inside: Bool) {
        badgeHovered = inside
        if inside {
            closeTimer?.invalidate()
            if !dropdownPanel.isVisible {
                openTimer?.invalidate()
                openTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
                    self?.showDropdown(activate: true)
                }
            }
        } else {
            openTimer?.invalidate()
            scheduleCloseIfUnhovered()
        }
    }

    private func handleDropdownHover(_ inside: Bool) {
        dropdownHovered = inside
        if inside {
            closeTimer?.invalidate()
        } else {
            scheduleCloseIfUnhovered()
        }
    }

    private func handleBadgeClick() {
        openTimer?.invalidate()
        closeTimer?.invalidate()
        if dropdownPanel.isVisible {
            store.isPinned = false
            hideDropdownAnimated()
        } else {
            store.isPinned = true
            showDropdown(activate: true)
        }
    }

    private func showDropdown(activate: Bool) {
        guard let screen = targetScreen() else { return }
        let barHeight = max(28, screen.safeAreaInsets.top > 0 ? screen.safeAreaInsets.top : 32)
        repositionDropdownRelativeToBadge(on: screen, barHeight: barHeight)

        if !dropdownPanel.isVisible {
            dropdownPanel.alphaValue = 0
            if activate {
                NSApp.activate(ignoringOtherApps: true)
                dropdownPanel.makeKeyAndOrderFront(nil)
            } else {
                dropdownPanel.orderFrontRegardless()
            }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                dropdownPanel.animator().alphaValue = 1.0
            }
            store.startPopoverPolling()
        } else if activate {
            NSApp.activate(ignoringOtherApps: true)
            dropdownPanel.makeKeyAndOrderFront(nil)
        }
    }

    private func scheduleCloseIfUnhovered() {
        closeTimer?.invalidate()
        closeTimer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: false) { [weak self] _ in
            guard let self else { return }
            if !self.badgeHovered && !self.dropdownHovered && !self.store.isPinned && !self.store.isGenerating {
                self.hideDropdownAnimated()
            }
        }
    }

    private func hideDropdownAnimated() {
        guard dropdownPanel.isVisible else { return }
        store.stopPopoverPolling()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            dropdownPanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self else { return }
            if !self.badgeHovered && !self.dropdownHovered && !self.store.isPinned {
                self.dropdownPanel.orderOut(nil)
            } else {
                self.dropdownPanel.alphaValue = 1.0
            }
        })
    }

    private func buildContextMenu() -> NSMenu {
        let menu = NSMenu()
        let toggleTitle = dropdownPanel.isVisible ? "Свернуть окно" : "Открыть окно"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuToggle), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let resetItem = NSMenuItem(title: "Сбросить позицию у чёлки", action: #selector(menuResetPosition), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)
        return menu
    }

    @objc private func menuToggle() {
        handleBadgeClick()
    }

    @objc private func menuResetPosition() {
        resetBadgePosition()
    }

    private func setupEditMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        let editMenuItem = NSMenuItem()
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Undo", action: Selector(("undo:")), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: "Redo", action: Selector(("redo:")), keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editMenuItem.submenu = editMenu

        NSApp.mainMenu = mainMenu
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
