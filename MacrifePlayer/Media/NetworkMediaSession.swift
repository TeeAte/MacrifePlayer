// NetworkMediaSession.swift
// Macrife Player

import Foundation
import Security

enum NetworkMediaSession {
    static let automatic = "auto"

    struct Quality: Equatable {
        let id: String
        let title: String
    }

    struct QualityState {
        let options: [Quality]
        let active: Quality
        let requested: String
    }

    struct Resolution {
        let inputs: [Input]
        let qualities: [Quality]
        let danmaku: BilibiliDanmakuSource?

        init(inputs: [Input], qualities: [Quality] = [], danmaku: BilibiliDanmakuSource? = nil) {
            self.inputs = inputs
            self.qualities = qualities
            self.danmaku = danmaku
        }
    }

    struct Input {
        let url: URL
        var referer: String? = nil
        var userAgent: String? = nil
        var audioURL: URL? = nil
        var quality: Quality? = nil
    }

    fileprivate static let browserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

    static func webURL(_ text: String) -> URL? {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }

        func check() throws {
            if isCancelled { throw CancellationError() }
        }
    }

    static func resolve(_ url: URL, quality: String, cancellation: Cancellation?) throws -> Resolution {
        if url.isFileURL { return Resolution(inputs: [Input(url: url)]) }
        guard webURL(url.absoluteString) != nil else { throw NetworkError.invalidURL }
        guard ["bilibili.com", "www.bilibili.com", "m.bilibili.com"].contains(url.host?.lowercased() ?? "")
        else { return Resolution(inputs: [Input(url: url)]) }

        let path = url.path.split(separator: "/")
        guard path.count == 2, path[0] == "video",
              path[1].range(of: #"^BV[A-Za-z0-9]+$"#, options: .regularExpression) != nil else {
            throw NetworkError.unsupportedPage
        }

        let bvid = String(path[1])
        let part = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "p" }?.value ?? "1"
        let referer = "https://www.bilibili.com/video/\(bvid)/"
        let video: Video = try request("/x/web-interface/view", ["bvid": bvid], referer: referer, cancellation: cancellation)
        guard let index = Int(part), index > 0, index <= video.pages.count else {
            throw NetworkError.invalidPart
        }

        let selectedPart = video.pages[index - 1]
        let parameters = ["bvid": bvid, "cid": String(selectedPart.cid)]
        let session = BilibiliLogin.storedSession()
        if session?.isExpired == true { throw NetworkError.sessionExpired }
        if let session {
            do {
                let account: Account = try request("/x/web-interface/nav", [:], referer: referer,
                                                   cancellation: cancellation, credential: session)
                if !account.isLogin { throw NetworkError.sessionExpired }
            } catch NetworkError.sessionExpired {
                throw NetworkError.sessionExpired
            } catch {
                // A transport error does not invalidate a saved login.
                try cancellation?.check()
            }
        }
        let requestedID = quality.hasPrefix("bilibili-") ? Int(quality.dropFirst("bilibili-".count)) : nil
        func playInfo(_ options: [String: String], quality id: Int? = nil,
                      credential: BilibiliLogin.Credential? = nil) throws -> Playback {
            var query = parameters.merging(options) { _, value in value }
            if let id { query["qn"] = String(id) }
            return try request("/x/player/playurl", query, referer: referer,
                               cancellation: cancellation, credential: credential)
        }

        // Protocol capability flags for DASH, HDR, 4K, 8K and AV1.
        // The response, rather than a resolution list, determines the menu.
        let dashOptions = ["fnval": String(16 | 64 | 128 | 1_024 | 2_048), "fourk": "1"]
        var variants: [Int: BilibiliVariant] = [:]
        var highestAdvertised: Int?
        do {
            let reply = try playInfo(dashOptions, quality: requestedID, credential: session)
            highestAdvertised = reply.highestAdvertisedQuality
            variants = reply.adaptiveVariants(referer: referer)
            if session != nil, requestedID == nil,
               let missing = reply.advertisedQualities.filter({ variants[$0] == nil }).max() {
                let highest = try playInfo(dashOptions, quality: missing, credential: session)
                variants.merge(highest.adaptiveVariants(referer: referer)) { _, latest in latest }
            }
        } catch NetworkError.sessionExpired {
            throw NetworkError.sessionExpired
        } catch {
            try cancellation?.check()
        }

        // Bilibili's HTML5 MP4 can be higher quality than the DASH response for guests.
        let progressiveOptions = ["fnval": "1", "platform": "html5", "fourk": "1"]
        func addProgressive(_ reply: Playback) {
            guard let id = reply.quality,
                  let variant = reply.progressiveVariant(referer: referer) else { return }
            if let adaptive = variants[id] {
                variants[id] = BilibiliVariant(height: max(variant.height, adaptive.height),
                                                inputs: variant.inputs + adaptive.inputs)
            } else {
                variants[id] = variant
            }
        }
        do {
            let target = requestedID ?? highestAdvertised
            let reply = try playInfo(progressiveOptions, quality: target)
            addProgressive(reply)
            if target == nil, let highest = reply.highestAdvertisedQuality,
               highest > (reply.quality ?? 0) {
                let upgrade = try playInfo(progressiveOptions, quality: highest)
                if upgrade.quality != reply.quality { addProgressive(upgrade) }
            }
        } catch {
            try cancellation?.check()
            if variants.isEmpty { throw error }
        }

        var knownHeight = 0
        let ranked = variants.keys.sorted().map { id in
            let height = variants[id]?.height ?? 0
            if height > 0 { knownHeight = height }
            return (id: id, height: knownHeight)
        }
        let sorted = ranked.sorted { ($0.height, $0.id) > ($1.height, $1.id) }.map(\.id)
        let options = sorted.compactMap { variants[$0]?.inputs.first?.quality }
        guard !options.isEmpty else { throw NetworkError.noPlayableBilibiliStream }
        let inputs = quality == automatic
            ? sorted.flatMap { variants[$0]?.inputs ?? [] }
            : requestedID.flatMap { variants[$0]?.inputs } ?? []
        guard !inputs.isEmpty else { throw NetworkError.qualityUnavailable }
        let danmaku = BilibiliDanmakuSource(cid: selectedPart.cid, referer: referer,
                                          duration: Double(selectedPart.duration ?? 0))
        return Resolution(inputs: inputs, qualities: options, danmaku: danmaku)
    }

    static func loadDanmaku(for source: BilibiliDanmakuSource, segment: Int) async throws -> [DanmakuComment] {
        var url = URLComponents()
        url.scheme = "https"
        url.host = "api.bilibili.com"
        url.path = "/x/v2/dm/web/seg.so"
        url.queryItems = [URLQueryItem(name: "type", value: "1"),
                          URLQueryItem(name: "oid", value: String(source.cid)),
                          URLQueryItem(name: "segment_index", value: String(segment))]
        var request = URLRequest(url: url.url!, timeoutInterval: 8)
        request.setValue(source.referer, forHTTPHeaderField: "Referer")
        request.setValue(browserAgent, forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        let (data, response) = try await BilibiliLogin.apiSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        try Task.checkCancellation()
        return try BilibiliDanmaku.decode(data)
    }

    private struct Account: Decodable { let isLogin: Bool }

    private struct BilibiliVariant {
        let height: Int
        let inputs: [Input]
    }

    fileprivate struct APIResponse<Value: Decodable>: Decodable {
        let code: Int
        let message: String?
        let data: Value?
    }

    private struct Video: Decodable {
        struct Part: Decodable {
            let cid: Int64
            let duration: Int?
        }
        let pages: [Part]
    }

    private struct Playback: Decodable {
        struct Media: Decodable {
            let url: String
            let backupURL: [String]?
            enum CodingKeys: String, CodingKey {
                case url
                case backupURL = "backup_url"
            }
        }
        struct Format: Decodable {
            let quality: Int
            let displayDescription: String?
            let description: String?
            let suffix: String?

            enum CodingKeys: String, CodingKey {
                case quality
                case displayDescription = "display_desc"
                case description = "new_description"
                case suffix = "superscript"
            }

            var title: String? {
                let display = displayDescription?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !display.isEmpty {
                    let detail = suffix?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    return detail.isEmpty ? display : "\(display) \(detail)"
                }
                return description.flatMap { $0.isEmpty ? nil : $0 }
            }
        }

        let quality: Int?
        let durl: [Media]?
        let dash: DASH?
        let formats: [Format]?
        let accepted: [Int]?

        enum CodingKeys: String, CodingKey {
            case quality, durl, dash
            case formats = "support_formats"
            case accepted = "accept_quality"
        }

        var advertisedQualities: [Int] { (accepted ?? []) + (formats ?? []).map(\.quality) }
        var highestAdvertisedQuality: Int? { advertisedQualities.max() }

        private func option(_ id: Int, height: Int?) -> Quality {
            let label = formats?.first(where: { $0.quality == id })?.title
            let fallback = height.map { "\($0)p" } ?? MPText.t("清晰度 \(id)", "Quality \(id)")
            return Quality(id: "bilibili-\(id)", title: label ?? fallback)
        }

        func progressiveVariant(referer: String) -> BilibiliVariant? {
            guard let quality, durl?.count == 1, let media = durl?.first else { return nil }
            let entry = option(quality, height: nil)
            let inputs = secureURLs([media.url] + (media.backupURL ?? []).prefix(2)).map {
                Input(url: $0, referer: referer, userAgent: browserAgent, quality: entry)
            }
            guard !inputs.isEmpty else { return nil }
            // A progressive response has a label but no DASH video dimensions.
            let digits = entry.title.prefix { $0.isASCII && $0.isNumber }
            let height = entry.title.dropFirst(digits.count).first?.lowercased() == "p" ? Int(digits) ?? 0 : 0
            return BilibiliVariant(height: height, inputs: inputs)
        }

        func adaptiveVariants(referer: String) -> [Int: BilibiliVariant] {
            guard let dash else { return [:] }
            let audio = dash.audio?.sorted { ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0) }
                .first(where: { !$0.urls.isEmpty })?.urls ?? []
            var variants: [Int: BilibiliVariant] = [:]
            for (id, tracks) in Dictionary(grouping: dash.video, by: \.id) {
                let candidates = tracks.filter { !$0.urls.isEmpty }.sorted {
                    if $0.codecPreference != $1.codecPreference { return $0.codecPreference < $1.codecPreference }
                    return ($0.bandwidth ?? 0) > ($1.bandwidth ?? 0)
                }
                guard let first = candidates.first else { continue }
                let entry = option(id, height: first.height)
                let inputs = candidates.flatMap { video in
                    video.urls.prefix(2).enumerated().map { index, address in
                        Input(url: address, referer: referer, userAgent: browserAgent,
                              audioURL: audio.dropFirst(index).first ?? audio.first, quality: entry)
                    }
                }
                variants[id] = BilibiliVariant(height: first.height ?? 0, inputs: inputs)
            }
            return variants
        }
    }

    private static func secureURLs(_ addresses: [String]) -> [URL] {
        addresses.compactMap {
            guard let url = webURL($0), url.scheme?.lowercased() == "https" else { return nil }
            return url
        }
    }

    private struct DASH: Decodable {
        struct Track: Decodable {
            let id: Int
            let bandwidth: Int?
            let codecs: String?
            let height: Int?
            let baseUrl: String?
            let backupUrl: [String]?

            var urls: [URL] {
                secureURLs([baseUrl].compactMap { $0 } + (backupUrl ?? []))
            }

            var codecPreference: Int {
                let codec = codecs?.lowercased() ?? ""
                if codec.hasPrefix("avc") { return 0 }
                if codec.hasPrefix("hvc1") || codec.hasPrefix("hev1") { return 1 }
                return 2
            }
        }

        let video: [Track]
        let audio: [Track]?
    }

    // Runs on the media-open queue. URLSession delivers completion on its own queue.
    private static func request<Value: Decodable>(_ path: String, _ parameters: [String: String],
                                                  referer: String, cancellation: Cancellation?,
                                                  credential: BilibiliLogin.Credential? = nil) throws -> Value {
        try cancellation?.check()
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.bilibili.com"
        components.path = path
        components.queryItems = parameters.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: components.url!, timeoutInterval: 10)
        request.setValue(referer, forHTTPHeaderField: "Referer")
        request.setValue(browserAgent, forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        if let credential { request.setValue(credential.header, forHTTPHeaderField: "Cookie") }

        let completion = DispatchSemaphore(value: 0)
        let result = RequestResult()
        let task = BilibiliLogin.apiSession.dataTask(with: request) { data, response, error in
            defer { completion.signal() }
            if let error {
                result.value = .failure(error)
            } else if let data, let http = response as? HTTPURLResponse, http.statusCode == 200 {
                result.value = .success(data)
            } else {
                result.value = .failure(NetworkError.api("HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0)"))
            }
        }
        task.resume()
        defer { task.cancel() }
        let timeout = DispatchTime.now() + 10
        while completion.wait(timeout: min(.now() + .milliseconds(100), timeout)) == .timedOut {
            try cancellation?.check()
            if DispatchTime.now() >= timeout { throw URLError(.timedOut) }
        }
        try cancellation?.check()

        let response = try JSONDecoder().decode(APIResponse<Value>.self, from: result.value.get())
        if response.code == -101, credential != nil { throw NetworkError.sessionExpired }
        guard response.code == 0, let data = response.data else {
            throw NetworkError.api("\(response.message ?? "") (\(response.code))")
        }
        return data
    }

    private final class RequestResult: @unchecked Sendable {
        // Read only after the semaphore has synchronized with the URLSession callback.
        var value: Result<Data, Error> = .failure(URLError(.unknown))
    }

    enum NetworkError: LocalizedError {
        case invalidURL
        case unsupportedPage
        case invalidPart
        case noPlayableBilibiliStream
        case api(String)
        case loginFailed
        case sessionExpired
        case qualityUnavailable
        case keychain(OSStatus)

        var errorDescription: String? {
            switch self {
            case .invalidURL:
                return MPText.t("请输入有效的 HTTP 或 HTTPS 地址。", "Enter a valid HTTP or HTTPS URL.")
            case .unsupportedPage:
                return MPText.t("请输入含 BV 号的 B 站视频链接。", "Enter a Bilibili video URL with a BV ID.")
            case .invalidPart:
                return MPText.t("该 B 站视频没有指定的分 P。", "This Bilibili video does not have the requested part.")
            case .noPlayableBilibiliStream:
                return MPText.t("该分 P 暂无可播放的清晰度。", "No playable streams are available for this part.")
            case .sessionExpired:
                return MPText.t("B 站登录已过期，请重新扫码。", "Your Bilibili sign-in expired. Scan a new code.")
            case .qualityUnavailable:
                return MPText.t("这条网络流暂时没有所选清晰度。", "This network stream no longer offers the selected quality.")
            case .loginFailed:
                return MPText.t("B 站没有确认本次登录，请重新扫码。", "Bilibili could not confirm this sign-in. Scan a new code.")
            case .keychain(let status):
                return MPText.t("无法保存或移除钥匙串中的 B 站登录状态（\(status)）。",
                                "Could not update the Bilibili sign-in in Keychain (\(status)).")
            case .api(let message):
                return MPText.t("B 站接口返回错误：\(message)", "Bilibili API error: \(message)")
            }
        }
    }
}

enum BilibiliLogin {
    struct Code: Decodable {
        let url: URL
        let qrcode_key: String
    }

    struct Credential: Codable {
        fileprivate let value: String
        let expires: Date?

        var isExpired: Bool { expires.map { $0 <= Date() } ?? false }
        fileprivate var header: String { "SESSDATA=\(value)" }
    }

    enum Status {
        case waiting, confirm, expired, signedIn(Credential)
    }

    private struct Scan: Decodable { let code: Int }
    private struct Account: Decodable { let isLogin: Bool }

    // Only fixed HTTPS Bilibili endpoints receive the app's session cookie.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    fileprivate static let apiSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    static func generate() async throws -> Code {
        let (code, _): (Code, HTTPURLResponse) = try await passport("generate")
        guard code.url.scheme == "https",
              ["account.bilibili.com", "www.bilibili.com", "passport.bilibili.com"].contains(code.url.host ?? "") else {
            throw NetworkMediaSession.NetworkError.loginFailed
        }
        return code
    }

    static func poll(_ code: Code) async throws -> Status {
        let (scan, response): (Scan, HTTPURLResponse) = try await passport("poll", key: code.qrcode_key)
        switch scan.code {
        case 86101: return .waiting
        case 86090: return .confirm
        case 86038: return .expired
        case 0:
            let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
                if let name = entry.key as? String, let value = entry.value as? String { result[name] = value }
            }
            guard let url = response.url,
                  let cookie = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
                    .first(where: { $0.name == "SESSDATA" && !$0.value.isEmpty }),
                  !cookie.value.contains(where: { $0.isNewline || $0 == ";" }) else {
                throw NetworkMediaSession.NetworkError.loginFailed
            }
            let credential = Credential(value: cookie.value, expires: cookie.expiresDate)
            var request = URLRequest(url: URL(string: "https://api.bilibili.com/x/web-interface/nav")!, timeoutInterval: 10)
            request.setValue(credential.header, forHTTPHeaderField: "Cookie")
            let (account, _): (Account, HTTPURLResponse) = try await fetch(request)
            guard account.isLogin else { throw NetworkMediaSession.NetworkError.loginFailed }
            return .signedIn(credential)
        default:
            throw NetworkMediaSession.NetworkError.loginFailed
        }
    }

    private static func passport<Value: Decodable>(_ action: String, key: String? = nil)
        async throws -> (Value, HTTPURLResponse) {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "passport.bilibili.com"
        components.path = "/x/passport-login/web/qrcode/" + action
        if let key { components.queryItems = [URLQueryItem(name: "qrcode_key", value: key)] }
        return try await fetch(URLRequest(url: components.url!, timeoutInterval: 10))
    }

    private static func fetch<Value: Decodable>(_ input: URLRequest) async throws -> (Value, HTTPURLResponse) {
        var request = input
        request.httpShouldHandleCookies = false
        request.setValue("https://www.bilibili.com/", forHTTPHeaderField: "Referer")
        request.setValue(NetworkMediaSession.browserAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await apiSession.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw NetworkMediaSession.NetworkError.loginFailed
        }
        let reply = try JSONDecoder().decode(NetworkMediaSession.APIResponse<Value>.self, from: data)
        guard reply.code == 0, let value = reply.data else {
            throw NetworkMediaSession.NetworkError.api(reply.message ?? String(reply.code))
        }
        return (value, http)
    }

    private static var keychainQuery: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "MacrifePlayer") + ".bilibili",
         kSecAttrAccount as String: "web-session"]
    }

    static func session() -> Credential? {
        guard let stored = storedSession(), !stored.isExpired else { return nil }
        return stored
    }

    static func storedSession() -> Credential? {
        var query = keychainQuery
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let credential = try? JSONDecoder().decode(Credential.self, from: data) else { return nil }
        return credential
    }

    static func save(_ credential: Credential) throws {
        let data = try JSONEncoder().encode(credential)
        let fields = [kSecValueData as String: data]
        var status = SecItemUpdate(keychainQuery as CFDictionary, fields as CFDictionary)
        if status == errSecItemNotFound {
            var query = keychainQuery
            query[kSecValueData as String] = data
            status = SecItemAdd(query as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw NetworkMediaSession.NetworkError.keychain(status) }
    }

    static func signOut() throws {
        let status = SecItemDelete(keychainQuery as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw NetworkMediaSession.NetworkError.keychain(status)
        }
    }
}
