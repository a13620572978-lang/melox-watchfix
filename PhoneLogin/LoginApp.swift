import UIKit
import SwiftUI
import Combine
import WatchConnectivity
import WebKit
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
    @State private var showingWeb = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                if let account = bridge.account {
                    Image(systemName: "applewatch").font(.largeTitle)
                    Text(account.nickname ?? "网易云音乐已登录").font(.title2)
                    Button("同步到 Apple Watch") { bridge.sync() }.buttonStyle(.borderedProminent)
                    Button("退出手机登录", role: .destructive) { bridge.logout() }
                } else {
                    Button {
                        showingWeb = true
                    } label: {
                        Label("网易云音乐网页登录", systemImage: "safari")
                    }
                    .buttonStyle(.borderedProminent)
                    Text("在网易云官网完成登录后，账号将同步到 Apple Watch。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if !bridge.status.isEmpty { Text(bridge.status).foregroundStyle(.secondary) }
            }
            .multilineTextAlignment(.center)
            .padding().navigationTitle("MeloX")
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.protectedDataDidBecomeAvailableNotification)) { _ in
                bridge.unlocked()
            }
            .onChange(of: bridge.account) { _, value in
                if value != nil { showingWeb = false }
            }
            .fullScreenCover(isPresented: $showingWeb) {
                WebLoginScreen(bridge: bridge)
            }
        }
    }
}

private struct WebLoginScreen: View {
    @ObservedObject var bridge: PhoneBridge
    @StateObject private var page = WebLogin()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if page.loading { ProgressView().padding(6) }
                Browser(view: page.view)
                Divider()
                VStack(spacing: 8) {
                    Text(page.message).font(.footnote).multilineTextAlignment(.center)
                    Button(page.checking ? "正在验证…" : "已登录，检查账号") {
                        page.check(manual: true)
                    }
                    .disabled(page.checking)
                }.padding(12)
            }
            .navigationTitle("music.163.com")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { page.stop(); dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("刷新", systemImage: "arrow.clockwise") { page.open() }
                }
            }
            .onAppear {
                page.start { account in
                    guard bridge.account == nil else { return nil }
                    bridge.save(account)
                    return bridge.account == nil ? bridge.status : nil
                }
            }
            .onDisappear { page.stop() }
            .onChange(of: phase) { _, state in
                if state == .active { page.check() }
            }
        }
    }
}

private struct Browser: UIViewRepresentable {
    let view: WKWebView
    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

@MainActor
private final class WebLogin: NSObject, ObservableObject, WKNavigationDelegate, WKHTTPCookieStoreObserver {
    private static let login = URL(string: "https://music.163.com/#/login")!
    private static let endpoint = URL(string: "https://music.163.com/api/w/nuser/account/get")!
    private static let hint = "请在网易云网页内登录。若未弹出登录框，请点网页上的「登录」。"
    let view: WKWebView
    @Published var message = ""
    @Published var loading = false
    @Published var checking = false
    private var store: WKHTTPCookieStore { view.configuration.websiteDataStore.httpCookieStore }
    private var completion: ((MeloXWatchAccountSnapshot) -> String?)?
    private var task: Task<Void, Never>?
    private var lastAttempt: String?

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.preferredContentMode = .desktop
        view = WKWebView(frame: .zero, configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func start(_ completion: @escaping (MeloXWatchAccountSnapshot) -> String?) {
        guard self.completion == nil else { return }
        self.completion = completion
        store.add(self)
        open()
    }

    func open() {
        task?.cancel()
        checking = false
        lastAttempt = nil
        message = Self.hint
        loading = true
        view.load(URLRequest(url: Self.login, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 40))
    }

    func stop() {
        guard completion != nil else { return }
        completion = nil
        store.remove(self)
        task?.cancel()
        view.stopLoading()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else { decisionHandler(.allow); return }
        guard let url = action.request.url, url.scheme == "https", url.host == "music.163.com",
              url.port == nil || url.port == 443 else { decisionHandler(.cancel); return }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            webView.load(action.request)
        } else {
            decisionHandler(.allow)
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loading = false
        check()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        failed(error)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        failed(URLError(.cannotLoadFromNetwork))
    }

    private func failed(_ error: Error) {
        guard (error as? URLError)?.code != .cancelled else { return }
        loading = false
        message = "网页加载失败，请检查网络后点右上角刷新。"
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) { check() }

    private static func header(_ cookies: [HTTPCookie]) -> String? {
        let jar = URLSessionConfiguration.ephemeral.httpCookieStorage!
        for cookie in cookies where cookie.expiresDate.map({ $0 > Date() }) ?? true {
            let domain = cookie.domain.lowercased()
            guard ["music.163.com", ".music.163.com", ".163.com"].contains(domain),
                  ["MUSIC_U", "__csrf", "MUSIC_A", "NMTID", "MUSIC_R_T"].contains(cookie.name) else { continue }
            jar.setCookie(cookie)
        }
        let applicable = jar.cookies(for: endpoint) ?? []
        guard applicable.contains(where: { $0.name == "MUSIC_U" && !$0.value.isEmpty }) else { return nil }
        return HTTPCookie.requestHeaderFields(with: applicable)["Cookie"]
    }

    func check(manual: Bool = false) {
        guard completion != nil, !checking else { return }
        task?.cancel()
        task = Task { [weak self] in
            guard let self else { return }
            let cookies = await store.allCookies()
            guard !Task.isCancelled, completion != nil else { return }
            guard let candidate = Self.header(cookies) else {
                if manual { message = "尚未检测到登录，请在网页上完成登录。" }
                return
            }
            guard manual || candidate != lastAttempt else { return }
            lastAttempt = candidate
            checking = true
            message = "正在确认网易云账号…"
            defer { if !Task.isCancelled { checking = false } }
            do {
                let account = try await Self.verify(candidate)
                try Task.checkCancellation()
                let current = await store.allCookies()
                guard !Task.isCancelled, let completion else { return }
                guard Self.header(current) == candidate else {
                    checking = false
                    check()
                    return
                }
                if let error = completion(account) { message = error }
                else { stop() }
            } catch {
                guard !Task.isCancelled else { return }
                message = (error as? URLError)?.code == .timedOut
                    ? "账号验证超时，请点下方按钮重试，无需刷新网页。"
                    : "未能确认账号，请完成网页验证后重试。"
            }
        }
    }

    private struct Reply: Decodable {
        struct Account: Decodable { let id: Int64 }
        struct Profile: Decodable { let nickname: String?; let avatarUrl: String? }
        let code: Int
        let account: Account?
        let profile: Profile?
    }

    private static func verify(_ cookie: String) async throws -> MeloXWatchAccountSnapshot {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint, timeoutInterval: 25)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("web", forHTTPHeaderField: "x-os")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == endpoint else {
            throw URLError(.badServerResponse)
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard reply.code == 200, let id = reply.account?.id, id > 0 else {
            throw URLError(.userAuthenticationRequired)
        }
        return .init(cookie: cookie, nickname: reply.profile?.nickname,
                     avatarURLString: reply.profile?.avatarUrl, updatedAt: Date(), userID: id)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}
