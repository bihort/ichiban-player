import SwiftUI
import UIKit

struct ContentView: View {
    @EnvironmentObject var engine: PlayerEngine
    @State private var showList = false
    @State private var showSettings = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                NowPlayingCard()
                    .padding(.horizontal)
                    .padding(.top, 8)
                TrackList()
            }
            .navigationTitle("1番だけプレイヤー")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showSettings = true } label: { Image(systemName: "gearshape") }
                        .accessibilityLabel("設定")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("リスト") { showList = true }
                }
            }
            .sheet(isPresented: $showList) { ListSourceView() }
            .sheet(isPresented: $showSettings) { SettingsView() }
        }
    }
}

struct NowPlayingCard: View {
    @EnvironmentObject var engine: PlayerEngine

    var body: some View {
        let track = engine.currentTrack
        let end = track.map { engine.endInfo(for: $0) }
        VStack(alignment: .leading, spacing: 10) {
            Text(engine.listName)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(track?.title ?? "曲がありません")
                .font(.headline)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            ProgressBar(current: engine.currentTime,
                        end: end?.seconds,
                        chorusStart: track?.chorusStart,
                        chorusEnd: track?.chorusEnd)

            HStack {
                Text("\(TextParsing.time(engine.currentTime)) / 1番終わり \(TextParsing.time(end?.seconds))")
                    .monospacedDigit()
                Spacer()
                Text(end?.source ?? "")
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            if !engine.status.isEmpty {
                Text(engine.status)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            HStack(spacing: 12) {
                ControlButton(symbol: "backward.fill", label: "前へ") { engine.previous() }
                ControlButton(symbol: engine.isPlaying ? "pause.fill" : "play.fill",
                              label: engine.isPlaying ? "一時停止" : "再生",
                              prominent: true) { engine.togglePlay() }
                ControlButton(symbol: "forward.fill", label: "次へ") { engine.next() }
                ControlButton(symbol: "shuffle", label: "シャッフル", active: engine.shuffle) { engine.shuffle.toggle() }
            }

            HStack(spacing: 8) {
                Text("終わり位置")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                SmallButton(title: "−2秒") { engine.adjustEnd(by: -2) }
                SmallButton(title: "＋2秒") { engine.adjustEnd(by: 2) }
                SmallButton(title: "ここで終わる") { engine.endHere() }
                SmallButton(title: "自動") { engine.resetEnd() }
            }
        }
        .padding()
        .background(RoundedRectangle(cornerRadius: 16).fill(Color(.secondarySystemBackground)))
    }
}

struct ProgressBar: View {
    var current: Double
    var end: Double?
    var chorusStart: Double?
    var chorusEnd: Double?

    var body: some View {
        GeometryReader { geo in
            let span = max(end ?? 1, 1)
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.tertiarySystemFill))
                if let s = chorusStart, let e = chorusEnd, end != nil {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.3))
                        .frame(width: max(0, CGFloat((min(e, span) - s) / span) * w))
                        .offset(x: CGFloat(s / span) * w)
                }
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: CGFloat(min(1, max(0, current / span))) * w)
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
        .accessibilityHidden(true)
    }
}

struct ControlButton: View {
    var symbol: String
    var label: String
    var prominent = false
    var active = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.title3)
                .frame(maxWidth: .infinity, minHeight: 48)
                .foregroundStyle(prominent ? Color.black : (active ? Color.accentColor : Color.primary))
                .background(RoundedRectangle(cornerRadius: 12)
                    .fill(prominent ? Color.accentColor : Color(.tertiarySystemFill)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct SmallButton: View {
    var title: String
    var action: () -> Void
    var body: some View {
        Button(title, action: action)
            .font(.caption)
            .buttonStyle(.bordered)
            .controlSize(.small)
    }
}

struct TrackList: View {
    @EnvironmentObject var engine: PlayerEngine

    var body: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(engine.order.indices, id: \.self) { pos in
                    let index = engine.order[pos]
                    let t = engine.tracks[index]
                    let end = engine.endInfo(for: t)
                    let isCurrent = pos == engine.position
                    Button {
                        engine.playTrack(index: index)
                    } label: {
                        HStack(spacing: 10) {
                            Text("\(pos + 1)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(width: 28, alignment: .trailing)
                            Text(t.title)
                                .font(.subheadline.weight(isCurrent ? .bold : .regular))
                                .foregroundStyle(isCurrent ? Color.accentColor : (t.unplayable ? Color.secondary : Color.primary))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Text(t.unplayable ? "再生不可" : TextParsing.time(end.seconds))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(end.isManual ? Color.orange : Color.secondary)
                        }
                    }
                    .id(pos)
                }
            }
            .listStyle(.plain)
            .onChange(of: engine.position) { p in
                withAnimation { proxy.scrollTo(p, anchor: .center) }
            }
        }
    }
}

struct ListSourceView: View {
    @EnvironmentObject var engine: PlayerEngine
    @Environment(\.dismiss) private var dismiss
    @State private var mylist = ""
    @State private var pasted = ""
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例: 62265356 またはマイリストのURL", text: $mylist)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button(engine.isLoadingList ? "読み込み中…" : "このマイリストを読み込む") {
                        Task {
                            do {
                                let n = try await engine.loadMylist(mylist)
                                message = n > 0 ? "\(n)曲を読み込みました" : "曲が見つかりませんでした"
                                if n > 0 { dismiss() }
                            } catch {
                                message = error.localizedDescription
                            }
                        }
                    }
                    .disabled(mylist.isEmpty || engine.isLoadingList)
                } header: {
                    Text("公開マイリスト")
                }

                Section {
                    TextEditor(text: $pasted)
                        .frame(minHeight: 140)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("このリストを読み込む") {
                        let n = engine.loadPasted(pasted)
                        message = n > 0 ? "\(n)曲を読み込みました" : "動画IDが見つかりませんでした"
                        if n > 0 { dismiss() }
                    }
                    .disabled(pasted.isEmpty)
                } header: {
                    Text("動画IDを貼り付け")
                } footer: {
                    Text("1行に1曲。sm/so/nmのIDかURL。行末に「1:25」と書くとその時間で終わります。")
                }

                Section {
                    Button("同梱のマイリスト「ボカロ」に戻す") {
                        engine.loadBundled()
                        dismiss()
                    }
                    Button("今のリストをコピー") {
                        UIPasteboard.general.string = engine.exportText()
                        message = "コピーしました(調整した終わり位置つき)"
                    }
                }

                if !message.isEmpty {
                    Section { Text(message).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("リスト")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } }
            }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject var engine: PlayerEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Stepper(value: $engine.settings.tail, in: 0...10, step: 0.5) {
                        LabeledContent("サビ後の余韻", value: String(format: "%.1f秒", engine.settings.tail))
                    }
                    Stepper(value: $engine.settings.fade, in: 0...5, step: 0.5) {
                        LabeledContent("フェードアウト", value: engine.settings.fade == 0 ? "なし" : String(format: "%.1f秒", engine.settings.fade))
                    }
                    Stepper(value: $engine.settings.fallback, in: 30...300, step: 5) {
                        LabeledContent("サビ情報がない曲", value: String(format: "%.0f秒", engine.settings.fallback))
                    }
                } footer: {
                    Text("1番の終わり = Songleが判定した最初のサビの終わり + 余韻。曲ごとの調整はメイン画面のボタンで行えます。")
                }
                Section {
                    Text("サビ位置はSongle(産総研)の自動解析です。音声はニコニコ動画の非公式な仕組みで取得しているため、仕様変更で再生できなくなることがあります。個人利用に限ってください。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("閉じる") { dismiss() } }
            }
        }
    }
}
