import Foundation
import SwiftUI

private struct CloudSyncPlan: Decodable {
    let safe: Bool
    let localOnly: Int
    let serverOnly: Int
    let matching: Int
    let conflicts: [CloudSyncConflict]
    let warnings: [String]?
    let preferencesConflict: Bool
    let duplicateNumbers: [String]
    let serverVersion: Int
    let serverCount: Int
    let localCount: Int
    let mergedCount: Int
}

private struct CloudSyncConflict: Decodable, Identifiable {
    let id: String
    let number: String
    let issue: String
}

private struct CloudSyncCommit: Decodable {
    let ok: Bool
    let version: Int
    let payload: FullBackupArchive
}

private enum CloudSyncFailure: LocalizedError {
    case message(String)
    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

@MainActor
final class CloudSyncProManager: ObservableObject {
    static let shared = CloudSyncProManager()
    @Published var busy = false
    @Published var status = "Сначала проверьте различия с сервером."
    @Published var preview: String = ""
    @Published var conflicts: [String] = []
    @Published var warnings: [String] = []
    @Published var canApply = false
    @Published var autoEnabled = UserDefaults.standard.bool(forKey: "P2P.CloudSyncPro.Enabled")
    @Published var lastSync: Date?
    private var plannedVersion: Int?
    private var endpoint: URL { P2PServerConfig.origin.appendingPathComponent("api/mobile-sync") }
    private var lastAutomaticAttempt = Date.distantPast
    private var baselineKey: String { "P2P.CloudSyncPro.KnownIDs.3030.\(P2PServerConfig.origin.host ?? "unknown")" }

    func enableAuto(_ on: Bool) {
        autoEnabled = on
        UserDefaults.standard.set(on, forKey: "P2P.CloudSyncPro.Enabled")
        if !on { status = "Автосинхронизация выключена" }
    }

    private func request<T: Decodable>(_ action: String, local: FullBackupArchive, baseVersion: Int? = nil) async throws -> T {
        let token = WebAdminStorage.loadToken()
        guard !token.isEmpty else { throw CloudSyncFailure.message("Сначала откройте «Веб-админ» и получите токен") }
        var req = URLRequest(url: endpoint.appendingPathComponent(action))
        req.httpMethod = "POST"
        req.timeoutInterval = 35
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        req.setValue("WebAdmin \(token)", forHTTPHeaderField: "Authorization")
        let encoder = JSONEncoder()
        struct Payload: Encodable { let local: FullBackupArchive; let baseVersion: Int?; let knownIDs: [String] }
        let previous = UserDefaults.standard.stringArray(forKey: baselineKey) ?? []
        req.httpBody = try encoder.encode(Payload(local: local, baseVersion: baseVersion, knownIDs: previous))
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw CloudSyncFailure.message("Сервер не ответил") }
        guard (200...299).contains(http.statusCode) else {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = json?["detail"] as? String
            if http.statusCode == 409 { throw CloudSyncFailure.message("Версия сервера изменилась или есть конфликт. Повторите проверку; ничего не перезаписано.") }
            throw CloudSyncFailure.message(detail ?? "Ошибка HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func localArchive(_ store: AppStore) throws -> FullBackupArchive {
        guard let bytes = store.backupData() else { throw CloudSyncFailure.message("Не удалось создать локальную копию") }
        return try JSONDecoder().decode(FullBackupArchive.self, from: bytes)
    }

    private func financialFingerprint(_ store: AppStore) throws -> Data {
        struct FinancialState: Encodable {
            let transactions: [MoneyTransaction]
            let reportBalanceCheckpoints: [ReportBalanceCheckpoint]
            let openingBalances: [Currency: Decimal]
            let usdToTJSRate: Decimal
        }
        let state = FinancialState(transactions: store.transactions,
                                   reportBalanceCheckpoints: store.reportBalanceCheckpoints,
                                   openingBalances: store.preferences.openingBalances,
                                   usdToTJSRate: store.preferences.usdToTJSRate)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(state)
    }

    func check(_ store: AppStore) async {
        guard !busy else { return }
        busy = true; canApply = false; plannedVersion = nil; warnings = []; conflicts = []
        defer { busy = false }
        do {
            let plan: CloudSyncPlan = try await request("plan", local: localArchive(store))
            let info = "На iPhone: \(plan.localCount), сайт: \(plan.serverCount). Общих: \(plan.matching). Только iPhone: \(plan.localOnly). Только сайт: \(plan.serverOnly). После объединения: \(plan.mergedCount)."
            preview = info
            conflicts = plan.conflicts.map { "\($0.number): \($0.issue)" }
            warnings = plan.warnings ?? []
            if plan.preferencesConflict { conflicts.append("Начальные остатки или валютный курс различаются — проверьте вручную") }
            if !plan.duplicateNumbers.isEmpty { warnings.append("Повтор номера \(plan.duplicateNumbers.joined(separator: ", ")); операции имеют разные ID и сохраняются отдельно.") }
            if plan.safe {
                canApply = true; plannedVersion = plan.serverVersion
                status = "Проверка выполнена. Нажмите «Объединить», когда убедитесь в количестве операций."
            } else { status = "Обнаружены конфликты. Автоматическое объединение запрещено." }
        } catch { status = "Ошибка проверки: \(error.localizedDescription)" }
    }

    func apply(_ store: AppStore, automatic: Bool = false) async {
        guard !busy else { return }
        if !automatic && !canApply { status = "Сначала выполните проверку"; return }
        busy = true; defer { busy = false }
        do {
            let original = try localArchive(store)
            let version: Int
            if automatic {
                let plan: CloudSyncPlan = try await request("plan", local: original)
                if !plan.safe { enableAuto(false); status = "Синхронизация остановлена: реальные расхождения. Откройте Cloud Sync Pro."; return }
                version = plan.serverVersion
            } else {
                guard let plannedVersion else { throw CloudSyncFailure.message("Сначала проверьте данные") }
                version = plannedVersion
            }
            // Track all financial content, not only transaction IDs (amount edits
            // with unchanged IDs must also prevent overwriting local data).
            let localBefore = try financialFingerprint(store)
            let result: CloudSyncCommit = try await request("commit", local: original, baseVersion: version)
            guard localBefore == (try financialFingerprint(store)) else {
                status = "Операции на iPhone изменились во время синхронизации. Обновите сравнение; локальная копия не заменена."
                return
            }
            try store.applyCloudSyncArchive(result.payload)
            UserDefaults.standard.set(result.payload.transactions.map { $0.id.uuidString.lowercased() }, forKey: baselineKey)
            lastSync = Date(); canApply = false; plannedVersion = nil
            status = "Синхронизировано: \(result.payload.transactions.count) операций. Версия сервера \(result.version)."
            if !automatic { enableAuto(true) }
        } catch {
            if automatic { enableAuto(false) }
            canApply = false; plannedVersion = nil
            status = "Остановлено без изменения локальной базы: \(error.localizedDescription)"
        }
    }

    func autoTick(_ store: AppStore) async {
        guard autoEnabled && !busy && Date().timeIntervalSince(lastAutomaticAttempt)>18 else { return }
        lastAutomaticAttempt = Date()
        await apply(store, automatic: true)
    }
}

struct CloudSyncProView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var sync = CloudSyncProManager.shared
    @State private var showConfirm = false

    var body: some View {
        Form {
            Section {
                Label("iPhone ↔ Cloudflare D1 ↔ Сайт", systemImage: "arrow.triangle.2.circlepath.icloud")
                    .font(.headline).foregroundStyle(.green)
                Text("Единый список операций. Клиенты и касса пересчитываются из операций. Ничего не удаляется автоматически.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Проверка перед синхронизацией") {
                Button { Task { await sync.check(store) } } label: { Label("Сравнить iPhone и сервер", systemImage: "rectangle.on.rectangle") }
                    .disabled(sync.busy)
                if !sync.preview.isEmpty { Text(sync.preview).font(.subheadline) }
                ForEach(Array(Set(sync.warnings)).sorted(), id: \.self) { msg in
                    Label(msg, systemImage: "info.circle.fill").font(.footnote).foregroundStyle(.secondary)
                }
                ForEach(Array(Set(sync.conflicts)).sorted(), id: \.self) { msg in
                    Label(msg, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.orange)
                }
                Button { showConfirm = true } label: { Label("Объединить и создать копии", systemImage: "checkmark.shield.fill") }
                    .disabled(!sync.canApply || sync.busy)
            }
            Section("Состояние") {
                if sync.busy { ProgressView("Сверка данных…") }
                Text(sync.status).font(.subheadline)
                if let date = sync.lastSync { LabeledContent("Последний обмен", value: date.formatted()) }
                Toggle("Автообмен при открытом приложении", isOn: Binding(get: { sync.autoEnabled }, set: { sync.enableAuto($0) }))
                    .disabled(sync.lastSync == nil && !sync.autoEnabled)
                Text("Проверка при активном приложении примерно раз в 20 секунд. Изменённые или удалённые записи с тем же ID требуют ручной проверки.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Защита данных") {
                Label("Перед обновлением сервер сохраняет копию в Backup Vault.", systemImage: "externaldrive.badge.timemachine")
                Label("Перед обновлением iPhone сохраняет JSON в Documents/CloudSync-Recovery.", systemImage: "doc.zipper")
                Text("Не очищайте данные приложения и не удаляйте предыдущие резервные копии до тестирования на отдельной базе.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Cloud Sync Pro")
        .alert("Подтвердить объединение?", isPresented: $showConfirm) {
            Button("Отмена", role: .cancel) { }
            Button("Объединить") { Task { await sync.apply(store) } }
        } message: {
            Text("Все уникальные операции будут сохранены. Если есть конфликты, сервер откажет в записи. Старую копию iPhone можно будет восстановить.")
        }
    }
}
