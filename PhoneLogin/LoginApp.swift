import UIKit
import SwiftUI
import Combine
import WatchConnectivity
import CoreImage.CIFilterBuiltins
import Security

@main
struct MeloXLoginApp: App {
    @StateObject private var bridge = PhoneBridge()
    var body: some Scene {
        WindowGroup { LoginScreen(bridge: bridge) }
    }
}

@MainActor
private final class PhoneBridge: NSObject, ObservableObject, WCSessionDelegate {
    @Published var account: MeloXWatchAccountSnapshot?
    @Published var status = ""
    private static let versionKey = "MeloX.PhoneLogin.revision"
    private var revision = UserDefaults.standard.object(forKey: versionKey) as? Date ?? .distantPast
    private var keychainReadable = false
    private func bumpRevision() {
        revision = max(Date(), revision.addingTimeInterval(0.001))
        UserDefaults.standard.set(revision, forKey: Self.versionKey)
    }

    private var key: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "MeloX.PhoneLogin",
         kSecAttrAccount as String: "current"]
    }

    override init() {
        super.init()
        restore()
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
    }

    private func restore() {
        var query = key
        query[kSecReturnData as String] = true
        var result: CFTypeRef?
        let read = SecItemCopyMatching(query as CFDictionary, &result)
        keychainReadable = read == errSecSuccess || read == errSecItemNotFound
        if read == errSecSuccess,
           let data = result as? Data {
            account = try? JSONDecoder().decode(MeloXWatchAccountSnapshot.self, from: data)
        }
        if keychainReadable, revision == .distantPast { bumpRevision() }
    }

    func save(_ value: MeloXWatchAccountSnapshot) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        var record = key
        record[kSecValueData as String] = data
        record[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let added = SecItemAdd(record as CFDictionary, nil)
        guard added == errSecSuccess || (added == errSecDuplicateItem &&
            SecItemUpdate(key as CFDictionary, [kSecValueData as String: data] as CFDictionary) == errSecSuccess)
        else { status = "无法保存登录信息，请重试"; return }
        keychainReadable = true
        account = value
        sync()
    }

    private var payload: [String: Any] {
        guard keychainReadable else { return [:] }
        return MeloXWatchEnvelope.message(snapshot: .init(account: account ?? .empty, updatedAt: revision))
    }

    func unlocked() {
        if !keychainReadable { publish() }
    }

    func sync() {
        bumpRevision()
        publish()
    }

    private func publish() {
        if !keychainReadable { restore() }
        guard keychainReadable, WCSession.isSupported() else { return }
        let session = WCSession.default
        guard session.activationState == .activated, session.isPaired, session.isWatchAppInstalled else {
            if account != nil { status = "请确认手表已安装 MeloX，连接后将重试" }
            return
        }
        do {
            try session.updateApplicationContext(payload)
            if account != nil {
                status = "已提交同步，等待手表接收"
                acknowledge(session.receivedApplicationContext)
            }
        } catch { status = account == nil ? "手机已退出，连接手表后将重试清除同步记录" : "同步失败，请重试" }
    }

    private func acknowledge(_ message: [String: Any]) {
        guard account != nil, message[MeloXWatchSnapshot.receiptKey] as? Date == revision else { return }
        status = "手表已收到，请在手表确认账号"
    }

    func logout() {
        let result = SecItemDelete(key as CFDictionary)
        guard result == errSecSuccess || result == errSecItemNotFound else {
            status = "退出失败，请重试"; return
        }
        account = nil
        status = "已退出手机登录，手表请单独退出"
        keychainReadable = true
        bumpRevision()
        publish()
    }

    nonisolated func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        Task { @MainActor in if state == .activated { self.publish() } }
    }
    nonisolated func sessionWatchStateDidChange(_ session: WCSession) {
        Task { @MainActor in self.publish() }
    }
    nonisolated func sessionReachabilityDidChange(_ session: WCSession) {
        if session.isReachable { Task { @MainActor in self.publish() } }
    }
    nonisolated func session(_ session: WCSession, didReceiveApplicationContext context: [String: Any]) {
        Task { @MainActor in self.acknowledge(context) }
    }

    nonisolated func session(_ session: WCSession, didReceiveMessage message: [String: Any],
                             replyHandler: @escaping ([String: Any]) -> Void) {
        guard MeloXWatchEnvelope.decode(message)?.kind == .requestSnapshot else {
            replyHandler([:])
            return
        }
        Task { @MainActor in
            if !self.keychainReadable { self.restore() }
            replyHandler(self.payload)
        }
    }

    nonisolated func sessionDidBecomeInactive(_ session: WCSession) {}
    nonisolated func sessionDidDeactivate(_ session: WCSession) { session.activate() }
}

private struct LoginScreen: View {
    @ObservedObject var bridge: PhoneBridge
    @State private var attempt = 0
    @State private var image: UIImage?
    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let account = bridge.account {
                    Image(systemName: "applewatch").font(.largeTitle)
                    Text(account.nickname ?? "网易云音乐已登录").font(.title2)
                    Button("同步到 Apple Watch") { bridge.sync() }.buttonStyle(.borderedProminent)
                    Button("退出手机登录", role: .destructive) { bridge.logout() }
                } else {
                    if let image {
                        Image(uiImage: image).interpolation(.none).resizable().scaledToFit()
                            .frame(width: 225, height: 225).padding().background(.white)
                    }
                    Button(image == nil ? "获取登录二维码" : "刷新二维码") { attempt += 1 }
                        .buttonStyle(.borderedProminent)
                }
                Text(bridge.status).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }
            .padding().navigationTitle("MeloX")
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                bridge.unlocked()
            }
            .task(id: attempt) {
                guard attempt > 0, bridge.account == nil else { return }
                image = nil
                bridge.status = "正在获取二维码…"
                let client = NeteaseLoginSession()
                do {
                    let qr = try await client.makeQR()
                    try Task.checkCancellation()
                    let filter = CIFilter.qrCodeGenerator()
                    filter.message = Data(qr.url.absoluteString.utf8)
                    guard let output = filter.outputImage,
                          let cg = CIContext().createCGImage(output, from: output.extent)
                    else { throw URLError(.cannotDecodeContentData) }
                    image = UIImage(cgImage: cg)
                    bridge.status = "请用网易云音乐扫码，确认后将同步到手表"
                    for _ in 0..<90 {
                        try await Task.sleep(for: .seconds(2))
                        let state = try await client.poll(qr)
                        try Task.checkCancellation()
                        switch state {
                        case .waiting: continue
                        case .scanned: bridge.status = "请在网易云音乐中确认登录"
                        case .expired: image = nil; bridge.status = "二维码已过期"; return
                        case .signedIn:
                            image = nil
                            if let account = client.account, bridge.account == nil { bridge.save(account) }
                            return
                        }
                    }
                    image = nil
                    bridge.status = "二维码已过期"
                } catch {
                    if !Task.isCancelled { image = nil; bridge.status = error.localizedDescription }
                }
            }
        }
    }
}

import Foundation

@MainActor
final class NeteaseLoginSession {
    static let origin = URL(string: "https://music.163.com")!
    private let session: URLSession
    private let cookies: HTTPCookieStorage

    init(configuration: URLSessionConfiguration = .ephemeral) {
        configuration.httpCookieAcceptPolicy = .always
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        cookies = configuration.httpCookieStorage!
        session = URLSession(configuration: configuration)
    }

    struct QR {
        let key: String
        let chainID: String
        let url: URL
    }

    enum Status {
        case waiting, scanned, expired, signedIn(String)
    }

    func makeQR() async throws -> QR {
        let reply = try await request("login/qrcode/unikey", form: ["type": "1"])
        guard reply.code == 200, let key = reply.unikey, !key.isEmpty else { throw reply.error }
        let device = cookies.cookies(for: Self.origin)?.first { $0.name == "sDeviceId" }?.value
        let chainID = "v1_\(device ?? "unknown-" + String(Int.random(in: 0..<1_000_000)))_web_login_\(Int64(Date.now.timeIntervalSince1970 * 1000))"
        let url = Self.origin.appending(path: "st/platform/scanlogin").appending(queryItems: [
            .init(name: "codekey", value: key), .init(name: "chainId", value: chainID),
            .init(name: "hdw_device", value: "web"), .init(name: "hdw_appid", value: "web"), .init(name: "hitExp", value: "1")
        ])
        return QR(key: key, chainID: chainID, url: url)
    }

    func poll(_ qr: QR) async throws -> Status {
        let reply = try await request("login/qrcode/client/login", form: ["key": qr.key, "type": "1"],
                                      headers: ["X-loginMethod": "QrCode", "x-login-chain-id": qr.chainID])
        switch reply.code {
        case 800: return .expired
        case 801: return .waiting
        case 802: return .scanned
        case 803:
            let cookie = Self.cookieHeader(from: cookies.cookies ?? [])
            return .signedIn(try await verifiedCookie(cookie))
        default: throw reply.error
        }
    }

    /// Verify a candidate in this login transaction before replacing the current MeloX account.
    private(set) var account: MeloXWatchAccountSnapshot?
    func verifiedCookie(_ candidate: String?) async throws -> String {
        guard let candidate else { throw LoginError.noSession }
        let response = try await request("w/nuser/account/get", headers: ["Cookie": candidate])
        guard response.code == 200, let id = response.account?.id, id > 0 else { throw LoginError.noSession }
        account = .init(cookie: candidate, nickname: response.profile?.nickname,
                        avatarURLString: response.profile?.avatarUrl, updatedAt: Date(), userID: id)
        return candidate
    }

    static func cookieHeader(from cookies: [HTTPCookie]) -> String? {
        guard cookies.contains(where: { $0.name == "MUSIC_U" && !$0.value.isEmpty }) else { return nil }
        let now = Date.now
        let url = origin.appending(path: "api/w/nuser/account/get")
        // Let the system apply cookie domain and path scoping, including the host-only and secure flags.
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage!
        for cookie in cookies where cookie.expiresDate.map({ $0 > now }) ?? true { jar.setCookie(cookie) }
        let applicable = jar.cookies(for: url) ?? []
        guard applicable.contains(where: { $0.name == "MUSIC_U" && !$0.value.isEmpty }) else { return nil }
        return HTTPCookie.requestHeaderFields(with: applicable)["Cookie"]
    }

    private func request(_ route: String, form: [String: String] = [:],
                         headers: [String: String] = [:]) async throws -> Reply {
        let url = Self.origin.appending(path: "api/" + route)
        var request = URLRequest(url: url)
        request.httpMethod = form.isEmpty ? "GET" : "POST"
        request.setValue(Self.origin.absoluteString + "/", forHTTPHeaderField: "Referer")
        request.setValue("web", forHTTPHeaderField: "x-os")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        if let saved = cookies.cookies(for: url), !saved.isEmpty {
            request.setValue(HTTPCookie.requestHeaderFields(with: saved)["Cookie"], forHTTPHeaderField: "Cookie")
        }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if !form.isEmpty {
            var body = URLComponents()
            body.queryItems = form.map { URLQueryItem(name: $0.key, value: $0.value) }
            request.httpBody = Data((body.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              response.url?.host == Self.origin.host else { throw URLError(.badServerResponse) }
        if let fields = http.allHeaderFields as? [String: String] {
            let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
            cookies.setCookies(received, for: url, mainDocumentURL: Self.origin)
        }
        return try JSONDecoder().decode(Reply.self, from: data)
    }

    private struct Reply: Decodable {
        struct Account: Decodable { let id: Int64 }
        let code: Int
        let unikey: String?
        let account: Account?
        struct Profile: Decodable { let nickname: String?; let avatarUrl: String? }
        let profile: Profile?
        let message: String?
        var error: LoginError { .service(message) }
    }

    enum LoginError: LocalizedError {
        case noSession
        case service(String?)

        var errorDescription: String? {
            switch self {
            case .noSession: "未取得有效登录凭据，请重新扫码"
            case .service(let message): message ?? "登录失败，请稍后再试"
            }
        }
    }
}
