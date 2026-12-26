import SwiftUI
import Security

// Separate web-admin registration credential, not a browser password or QR device token.
enum WebAdminStorage {
    static let urlKey = "webAdminURL.v1"
    static let service = "com.unistyle.p2poffline.webadmin"
    static let account = "web-admin-token-v1"
    static var defaultURL: String { P2PServerConfig.origin.appendingPathComponent("admin").absoluteString }
    static func loadURL() -> String { UserDefaults.standard.string(forKey: urlKey) ?? defaultURL }
    static func saveURL(_ v: String) { UserDefaults.standard.set(v, forKey: urlKey) }
    static func query() -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    static func loadToken() -> String {
        var q = query(); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func saveToken(_ v: String) -> Bool {
        guard let data = v.data(using: .utf8) else { return false }
        let q = query()
        if SecItemUpdate(q as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess { return true }
        var add = q; add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }
    static func clearToken() -> Bool { let s = SecItemDelete(query() as CFDictionary); return s == errSecSuccess || s == errSecItemNotFound }
}

private struct WebAdminTokenResponse: Decodable {
    let ok: Bool
    let token: String?
    let expiresAt: Int?
    let connected: Bool?
    let revoked: Bool?
}

private enum WebAdminIssueError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let message) = self { return message }; return nil }
}

@MainActor
struct WebAdminSettingsView: View {
    @Environment(\.openURL) private var openURL
    @State private var address = WebAdminStorage.defaultURL
    @State private var password = ""
    @State private var tokenStored = false
    @State private var busy = false
    @State private var status = ""
    @State private var confirmRevoke = false

    private var validatedURL: URL? {
        guard let u = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              u.scheme?.lowercased() == "https", u.host?.lowercased() == P2PServerConfig.origin.host?.lowercased(),
              u.user == nil, u.password == nil, u.port == nil else { return nil }
        return u
    }

    private func call(_ endpoint: String, password: String? = nil, token: String? = nil) async throws -> WebAdminTokenResponse {
        let url = P2PServerConfig.origin.appendingPathComponent("api/webadmin/token/\(endpoint)")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"; request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let token { request.setValue("WebAdmin \(token)", forHTTPHeaderField: "Authorization") }
        request.httpBody = try JSONSerialization.data(withJSONObject: password.map { ["password": $0] } ?? [:])
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.url?.scheme == "https", http.url?.host == P2PServerConfig.origin.host else {
            throw WebAdminIssueError.message("Неправильный ответ сервера")
        }
        if !(200...299).contains(http.statusCode) {
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let detail = (json?["detail"] as? String) ?? (json?["error"] as? String)
            throw WebAdminIssueError.message(detail ?? "Ошибка HTTP \(http.statusCode)")
        }
        return try JSONDecoder().decode(WebAdminTokenResponse.self, from: data)
    }

    private func issue() async {
        guard !busy else { return }
        guard validatedURL != nil else { status = "Укажи правильный адрес сайта"; return }
        guard !password.isEmpty else { status = "Введите пароль администратора"; return }
        busy = true; status = "Подключение к серверу…"
        let enteredPassword = password
        password = ""
        defer { busy = false }
        do {
            let r = try await call("issue", password: enteredPassword)
            guard r.ok, let token = r.token, !token.isEmpty else { throw WebAdminIssueError.message("Сервер не выдал токен") }
            guard WebAdminStorage.saveToken(token) else {
                // Do not display or log a secret. Revoke it if secure local storage fails.
                _ = try? await call("revoke", token: token)
                throw WebAdminIssueError.message("Не удалось сохранить токен в Keychain")
            }
            WebAdminStorage.saveURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
            tokenStored = true
            status = "Токен получен и сохранён в Keychain. Срок действия — 90 дней."
        } catch { status = "Ошибка: \(error.localizedDescription)" }
    }

    private func check() async {
        guard !busy else { return }
        let token = WebAdminStorage.loadToken()
        guard !token.isEmpty else { status = "Сначала получите токен"; tokenStored = false; return }
        busy = true; defer { busy = false }
        do {
            let r = try await call("status", token: token)
            status = r.connected == true ? "Связь с сервером подтверждена. Токен действителен." : "Токен не подтверждён"
        } catch { status = "Ошибка проверки: \(error.localizedDescription)" }
    }

    private func revoke() async {
        guard !busy else { return }
        let token = WebAdminStorage.loadToken()
        busy = true; defer { busy = false }
        if !token.isEmpty {
            do { _ = try await call("revoke", token: token) }
            catch { status = "Не удалось отключить токен на сервере: \(error.localizedDescription)"; return }
        }
        if WebAdminStorage.clearToken() {
            tokenStored = false
            status = "Токен отключён на сервере и удалён с iPhone."
        } else { status = "Ошибка удаления токена из Keychain" }
    }

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    Image(systemName: "lock.iphone")
                        .font(.title2).foregroundStyle(.green)
                        .frame(width: 44, height: 44)
                        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Веб-админ").font(.headline)
                        Text("Подключение iPhone к серверу").font(.caption).foregroundStyle(.secondary)
                    }
                }.padding(.vertical, 5)
            }
            Section("Адрес веб-панели") {
                TextField("Адрес", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                Button {
                    guard let url = validatedURL else { status = "Неправильный адрес"; return }
                    WebAdminStorage.saveURL(address.trimmingCharacters(in: .whitespacesAndNewlines))
                    openURL(url)
                } label: { Label("Открыть сайт", systemImage: "arrow.up.right.square") }
                .disabled(validatedURL == nil || busy)
            }
            Section("Получение токена") {
                SecureField("Пароль администратора", text: $password)
                    .textContentType(.password).privacySensitive()
                Button { Task { await issue() } } label: {
                    HStack {
                        Label("Получить токен", systemImage: "key.horizontal.fill")
                        Spacer()
                        if busy { ProgressView() }
                    }
                }
                .disabled(busy || validatedURL == nil || password.isEmpty)
            }
            Section("Статус подключения") {
                Label(tokenStored ? "Токен сохранён в Keychain" : "Токен не получен", systemImage: tokenStored ? "checkmark.shield.fill" : "lock.shield")
                    .foregroundStyle(tokenStored ? Color.green : Color.secondary)
                Button { Task { await check() } } label: { Label("Проверить подключение", systemImage: "arrow.clockwise") }
                    .disabled(!tokenStored || busy)
                Button(role: .destructive) { confirmRevoke = true } label: {
                    Label("Отключить токен", systemImage: "xmark.shield")
                }.disabled(!tokenStored || busy)
                if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            }
            Section {
                Text("Токен используется только для проверки регистрации веб-админа на сервере. Он не открывает сайт без пароля и не заменяет QR Login Pro. Финансовые операции iPhone и сайта остаются раздельными.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Веб-админ")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { address = WebAdminStorage.loadURL(); tokenStored = !WebAdminStorage.loadToken().isEmpty }
        .confirmationDialog("Отключить токен на сервере?", isPresented: $confirmRevoke) {
            Button("Отключить токен", role: .destructive) { Task { await revoke() } }
        }
    }
}
