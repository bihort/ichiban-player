import Foundation

/// 再生に使うHLSのURLと、その再生に必要なCookie
struct StreamInfo {
    let url: URL
    let cookies: [HTTPCookie]
    let title: String?
    let duration: Double?
}

enum NicoError: LocalizedError {
    case http(Int, String)
    case noWatchData
    case notPlayable(String)
    case noAudio

    var errorDescription: String? {
        switch self {
        case .http(let code, let what): return "\(what)の取得に失敗しました(HTTP \(code))"
        case .noWatchData: return "動画情報を読み取れませんでした"
        case .notPlayable(let r): return "再生できない動画です(\(r))"
        case .noAudio: return "音声が見つかりませんでした"
        }
    }
}

/// ニコニコ動画から音声ストリームを取得する(非公式な仕組みを使うため、仕様変更で動かなくなる可能性あり)
final class NiconicoClient {
    static let shared = NiconicoClient()

    private let session: URLSession
    private let frontHeaders = ["X-Frontend-Id": "6", "X-Frontend-Version": "0"]

    init() {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        session = URLSession(configuration: config)
    }

    func stream(for videoID: String) async throws -> StreamInfo {
        // 1. 視聴ページから再生用の鍵(accessRightKey)と音声の種類を読む
        let watchURL = URL(string: "https://www.nicovideo.jp/watch/\(videoID)")!
        var req = URLRequest(url: watchURL)
        req.setValue("ja-JP", forHTTPHeaderField: "Accept-Language")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let html = String(data: data, encoding: .utf8) else { throw NicoError.noWatchData }
        guard let json = Self.serverResponse(in: html) else {
            if code != 200 { throw NicoError.http(code, "視聴ページ") }
            throw NicoError.noWatchData
        }
        let root = dig(json, ["data", "response"])
        guard let watch = dig(root, ["$watchV4", "data"]) else {
            let reason = dig(root, ["reason"]) as? String ?? "HTTP \(code)"
            throw NicoError.notPlayable(reason)
        }
        guard let ark = dig(watch, ["media", "accessRightKey"]) as? String,
              let trackID = dig(watch, ["client", "watchTrackId"]) as? String else {
            throw NicoError.notPlayable(dig(watch, ["okReason"]) as? String ?? "鍵なし")
        }
        let audios = (dig(watch, ["media", "contents", "audios"]) as? [[String: Any]]) ?? []
        let audio = audios
            .filter { ($0["isAvailable"] as? Bool) == true }
            .max { ($0["qualityLevel"] as? Int ?? 0) < ($1["qualityLevel"] as? Int ?? 0) }
        guard let audioID = audio?["id"] as? String else { throw NicoError.noAudio }
        let title = dig(watch, ["video", "title"]) as? String
        let duration = (dig(watch, ["video", "duration"]) as? NSNumber)?.doubleValue

        // 2. 音声だけのHLSの再生権を取る(応答のCookieが再生に必要)
        var comps = URLComponents(string: "https://nvapi.nicovideo.jp/v1/watch/\(videoID)/access-rights/hls")!
        comps.queryItems = [URLQueryItem(name: "actionTrackId", value: trackID)]
        var post = URLRequest(url: comps.url!)
        post.httpMethod = "POST"
        frontHeaders.forEach { post.setValue($1, forHTTPHeaderField: $0) }
        post.setValue("nicovideo", forHTTPHeaderField: "X-Request-With")
        post.setValue(ark, forHTTPHeaderField: "X-Access-Right-Key")
        post.setValue("application/json", forHTTPHeaderField: "Content-Type")
        post.httpBody = try JSONSerialization.data(withJSONObject: ["outputs": [[audioID]]])
        let (pdata, presp) = try await session.data(for: post)
        guard let http = presp as? HTTPURLResponse else { throw NicoError.noWatchData }
        guard (200..<300).contains(http.statusCode) else { throw NicoError.http(http.statusCode, "再生権") }
        let pjson = try JSONSerialization.jsonObject(with: pdata)
        guard let urlString = dig(pjson, ["data", "contentUrl"]) as? String,
              let contentURL = URL(string: urlString) else { throw NicoError.noWatchData }

        var fields: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let k = k as? String, let v = v as? String { fields[k] = v }
        }
        var cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: comps.url!)
        if cookies.isEmpty, let stored = session.configuration.httpCookieStorage?.cookies(for: contentURL) {
            cookies = stored
        }
        return StreamInfo(url: contentURL, cookies: cookies, title: title, duration: duration)
    }

    /// <meta name="server-response" content="..."> のJSONを取り出す
    static func serverResponse(in html: String) -> Any? {
        guard let start = html.range(of: "name=\"server-response\" content=\"") else { return nil }
        guard let end = html[start.upperBound...].firstIndex(of: "\"") else { return nil }
        let raw = String(html[start.upperBound..<end])
        let text = raw
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#039;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        guard let d = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d)
    }

    /// 公開マイリストの曲を取得
    func mylist(_ id: String) async throws -> (name: String, tracks: [Track]) {
        var name = "マイリスト \(id)"
        var tracks: [Track] = []
        var page = 1
        while page <= 20 {
            var req = URLRequest(url: URL(string: "https://nvapi.nicovideo.jp/v2/mylists/\(id)?pageSize=100&page=\(page)")!)
            frontHeaders.forEach { req.setValue($1, forHTTPHeaderField: $0) }
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw NicoError.http(code, "マイリスト") }
            let json = try JSONSerialization.jsonObject(with: data)
            if let n = dig(json, ["data", "mylist", "name"]) as? String { name = "マイリスト「\(n)」" }
            let items = (dig(json, ["data", "mylist", "items"]) as? [[String: Any]]) ?? []
            for it in items {
                guard let vid = it["watchId"] as? String else { continue }
                let title = dig(it, ["video", "title"]) as? String ?? vid
                tracks.append(Track(id: vid, title: title, chorusStart: nil, chorusEnd: nil, manualEnd: nil, songleChecked: false))
            }
            let hasNext = dig(json, ["data", "mylist", "hasNext"]) as? Bool ?? false
            if !hasNext || items.isEmpty { break }
            page += 1
        }
        return (name, tracks)
    }
}

/// Songle(産総研)の楽曲構造データからサビ区間を取る
enum SongleClient {
    static func firstChorus(videoID: String) async -> (start: Double, end: Double)? {
        guard let url = URL(string: "https://widget.songle.jp/api/v1/song/chorus.json?url=www.nicovideo.jp/watch/\(videoID)") else { return nil }
        guard let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let segments = (dig(json, ["chorusSegments"]) as? [[String: Any]]) ?? []
        var repeats: [(Double, Double)] = []
        for seg in segments {
            for r in (seg["repeats"] as? [[String: Any]]) ?? [] {
                if let s = (r["start"] as? NSNumber)?.doubleValue, let d = (r["duration"] as? NSNumber)?.doubleValue {
                    repeats.append((s, d))
                }
            }
        }
        guard let first = repeats.min(by: { $0.0 < $1.0 }) else { return nil }
        return (first.0 / 1000, (first.0 + first.1) / 1000)
    }

    static func title(videoID: String) async -> String? {
        guard let url = URL(string: "https://widget.songle.jp/api/v1/song.json?url=www.nicovideo.jp/watch/\(videoID)"),
              let (data, resp) = try? await URLSession.shared.data(from: url),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        return dig(json, ["title"]) as? String
    }
}
