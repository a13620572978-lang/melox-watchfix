import Foundation
import QRCode
import SwiftUI

struct WatchQRLoginView: View {
    private enum Status {
        case generating
        case waitingForScan
        case generationFailed
        case expiredRefreshing
        case scannedWaitingForConfirmation
        case loginSucceeded
        case waitingForConfirmation
        case statusCheckFailed

        var title: String {
            switch self {
            case .generating:
                L10n.string("ui.watch.qr.generating")
            case .waitingForScan:
                L10n.string("ui.watch.qr.waiting_scan")
            case .generationFailed:
                L10n.string("ui.watch.qr.generation_failed")
            case .expiredRefreshing:
                L10n.string("ui.watch.qr.expired_refreshing")
            case .scannedWaitingForConfirmation:
                L10n.string("ui.watch.qr.scanned_confirm")
            case .loginSucceeded:
                L10n.string("ui.watch.qr.login_succeeded")
            case .waitingForConfirmation:
                L10n.string("ui.watch.qr.waiting_confirmation")
            case .statusCheckFailed:
                L10n.string("ui.watch.qr.status_check_failed")
            }
        }
    }

    @EnvironmentObject private var account: WatchAccountStore
    @EnvironmentObject private var connectivity: WatchConnectivityStore
    @Environment(\.dismiss) private var dismiss

    let api: WatchNeteaseAPI

    @State private var key: String?
    @State private var qrImage: CGImage?
    @State private var status = Status.generating
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                if let qrImage {
                    Image(
                        decorative: qrImage,
                        scale: 1,
                        orientation: .up
                    )
                    .resizable()
                    .interpolation(.none)
                    .scaledToFit()
                    .padding(8)
                    .background(.white, in: .rect(cornerRadius: 14))
                    .accessibilityLabel(
                        L10n.string("ui.watch.qr.accessibility")
                    )
                } else if isLoading {
                    ProgressView()
                        .frame(height: 120)
                }

                Text(status.title)
                    .font(.footnote)
                    .multilineTextAlignment(.center)

                Text("ui.watch.qr.instructions")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let errorMessage {
                    Text(errorMessage)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)

                    Button("ui.watch.qr.regenerate") {
                        Task { await generateAndPoll() }
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 8)
        }
        .navigationTitle("ui.watch.qr.title")
        .task {
            await generateAndPoll()
        }
    }

    private func generateAndPoll() async {
        key = nil
        qrImage = nil
        isLoading = true
        errorMessage = nil
        status = .generating
        do {
            // Use the same web login transaction as the iPhone build.
            let login = try WatchWebLoginSession()
            let qr = try await login.makeQR()
            self.key = qr.key
            qrImage = try makeQRCode(qr.url.absoluteString)
            isLoading = false
            status = .waitingForScan
            await poll(qr: qr, login: login)
        } catch is CancellationError {
        } catch {
            isLoading = false
            errorMessage = error.localizedDescription
            status = .generationFailed
        }
    }

    private func poll(qr: WatchWebLoginSession.QR, login: WatchWebLoginSession) async {
        while !Task.isCancelled, self.key == qr.key {
            do {
                let result = try await login.poll(qr)
                switch result {
                case .expired:
                    status = .expiredRefreshing
                    // Regenerate outside this polling task to avoid recursive
                    // async call chains when codes repeatedly expire.
                    qrImage = nil
                    errorMessage = status.title
                    return
                case .waiting:
                    status = .waitingForScan
                case .scanned:
                    status = .scannedWaitingForConfirmation
                case .signedIn(let cookie):
                    status = .loginSucceeded
                    account.saveQRLogin(
                        cookie: cookie,
                        profile: nil
                    )
                    if let profile = try? await api.accountProfile() {
                        account.updateProfile(profile)
                    }
                    connectivity.sendAccountToPhone()
                    dismiss()
                    return
                }
                try await Task.sleep(for: .seconds(1))
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
                status = .statusCheckFailed
                return
            }
        }
    }

    private func makeQRCode(_ string: String) throws -> CGImage {
        let document = try QRCode.Document(
            utf8String: string,
            errorCorrection: .medium
        )
        return try document.cgImage(dimension: 512)
    }
}

// Kept in sync with MeloXShared/Account/NeteaseLoginSession.swift; the
// watch target does not include the iOS/macOS login source group.
@MainActor
private final class WatchWebLoginSession {
    static let origin = URL(string: "https://music.163.com")!
    private let session: URLSession
    private let cookies: HTTPCookieStorage

    init(configuration: URLSessionConfiguration = .ephemeral) throws {
        configuration.httpCookieAcceptPolicy = .always
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        guard let storage = configuration.httpCookieStorage else { throw WatchNeteaseError.invalidResponse }
        cookies = storage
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
    func verifiedCookie(_ candidate: String?) async throws -> String {
        guard let candidate else { throw LoginError.noSession }
        let response = try await request("w/nuser/account/get", headers: ["Cookie": candidate])
        guard response.code == 200, let id = response.account?.id, id > 0 else { throw LoginError.noSession }
        return candidate
    }

    static func cookieHeader(from cookies: [HTTPCookie]) -> String? {
        guard cookies.contains(where: { $0.name == "MUSIC_U" && !$0.value.isEmpty }) else { return nil }
        let now = Date.now
        let url = origin.appending(path: "api/w/nuser/account/get")
        // Let the system apply cookie domain and path scoping, including the host-only and secure flags.
        guard let jar = URLSessionConfiguration.ephemeral.httpCookieStorage else { return nil }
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
        do {
            return try JSONDecoder().decode(Reply.self, from: data)
        } catch {
            throw WatchNeteaseError.responseDecoding(WatchNeteaseClient.decodingDiagnostic(
                error, data: data, endpoint: route, status: http.statusCode,
                mime: http.mimeType ?? "unknown"
            ))
        }
    }

    private struct Reply: Decodable {
        struct Account: Decodable { let id: Int64 }
        let code: Int
        let unikey: String?
        let account: Account?
        let message: String?
        var error: LoginError { .service(message) }
    }

    enum LoginError: LocalizedError {
        case noSession
        case service(String?)

        var errorDescription: String? {
            switch self {
            case .noSession: L10n.string("ui.netease.login.no_session")
            case .service(let message): message ?? L10n.string("ui.netease.login.use_web")
            }
        }
    }
}
