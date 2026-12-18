import Foundation

/// 再生リストの1曲
struct Track: Codable, Identifiable, Hashable {
    var id: String              // 動画ID (sm/so/nm)
    var title: String
    var chorusStart: Double?    // 最初のサビの開始(秒)
    var chorusEnd: Double?      // 最初のサビの終了(秒)
    var manualEnd: Double?      // リストで指定された終了位置(秒)
    var songleChecked: Bool     // Songleに問い合わせ済みか
    var unplayable: Bool = false
}

/// 再生の設定
struct PlayerSettings: Codable, Equatable {
    var tail: Double = 1.5        // サビ終わり後の余韻(秒)
    var fallback: Double = 90     // サビ情報がない曲の再生時間(秒)
    var fade: Double = 2.0        // フェードアウトの長さ(秒)。0で無効
}

/// 1番の終わり位置と、その根拠
struct EndInfo {
    var seconds: Double?
    var source: String
    var isManual: Bool
}

enum TextParsing {
    /// 「sm123」「https://www.nicovideo.jp/watch/sm123 1:25」などを1行1曲として読む
    static func parseIDs(_ text: String) -> [Track] {
        var seen = Set<String>()
        var result: [Track] = []
        let idRegex = try! NSRegularExpression(pattern: "\\b((?:sm|so|nm)\\d+)\\b")
        let timeRegex = try! NSRegularExpression(pattern: "(\\d+):(\\d{1,2})(?:\\.(\\d))?")
        for line in text.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let m = idRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            let id = ns.substring(with: m.range(at: 1))
            if seen.contains(id) { continue }
            seen.insert(id)
            let restStart = m.range.location + m.range.length
            let rest = ns.substring(from: restStart)
            var manual: Double? = nil
            let rns = rest as NSString
            if let t = timeRegex.firstMatch(in: rest, range: NSRange(location: 0, length: rns.length)) {
                let mm = Double(rns.substring(with: t.range(at: 1))) ?? 0
                let ss = Double(rns.substring(with: t.range(at: 2))) ?? 0
                var tenth = 0.0
                if t.range(at: 3).location != NSNotFound { tenth = (Double(rns.substring(with: t.range(at: 3))) ?? 0) / 10 }
                manual = mm * 60 + ss + tenth
            }
            result.append(Track(id: id, title: id, chorusStart: nil, chorusEnd: nil, manualEnd: manual, songleChecked: false))
        }
        return result
    }

    /// 「62265356」「https://www.nicovideo.jp/user/1/mylist/62265356」からマイリストIDを取り出す
    static func mylistID(_ text: String) -> String? {
        let ns = text as NSString
        if let m = try! NSRegularExpression(pattern: "mylist/(\\d+)").firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
            return ns.substring(with: m.range(at: 1))
        }
        let digits = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return digits.allSatisfy(\.isNumber) && !digits.isEmpty ? digits : nil
    }

    static func time(_ s: Double?) -> String {
        guard let s, s.isFinite else { return "--:--" }
        let t = max(0, Int(s.rounded()))
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// JSON をパスでたどる小さなヘルパー
func dig(_ obj: Any?, _ path: [Any]) -> Any? {
    var cur = obj
    for p in path {
        if let k = p as? String {
            cur = (cur as? [String: Any])?[k]
        } else if let i = p as? Int {
            guard let a = cur as? [Any], i >= 0, i < a.count else { return nil }
            cur = a[i]
        }
        if cur == nil { return nil }
    }
    return cur
}
