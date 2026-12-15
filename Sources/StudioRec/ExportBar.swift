import SwiftUI

func durationLabel(_ seconds: Double) -> String {
    let s = Int(max(0, seconds).rounded())
    if s < 60 { return tr("\(s) שנ׳", "\(s)s") }
    let m = s / 60, r = s % 60
    return r == 0 ? tr("\(m) דק׳", "\(m) min") : tr("\(m) דק׳ \(r) שנ׳", "\(m)m \(r)s")
}

/// One big, always visible export area: export everything, only the master, or only the six clips.
/// Shows what will be made, how long it takes (learned from earlier runs) and live progress.
struct ExportBar: View {
    let session: RecSession
    @Binding var edit: EditState
    let provider: AIProviderKind
    @EnvironmentObject var engine: EngineRunner

    private func go(_ cmd: String, useProvider: Bool = false) {
        if session.has("edit.json") { edit.save(session) }
        engine.run(cmd, session: session, edit: edit, provider: useProvider ? provider : nil)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button { go("director_all", useProvider: true) } label: {
                    VStack(spacing: 2) {
                        Label(tr("ייצא הכל", "Export Everything"), systemImage: "square.and.arrow.up.fill")
                            .font(.title3.weight(.bold))
                        Text(tr("מאסטר + 3 ריל + 3 סטורי + MP3 + כתוביות · ~\(durationLabel(EngineRunner.estimate("director_all", session: session)))",
                                "Master + 3 Reels + 3 Stories + MP3 + captions · ~\(durationLabel(EngineRunner.estimate("director_all", session: session)))"))
                            .font(.caption2)
                            .opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.sr(.primary, size: .large))

                Button { go("render") } label: {
                    VStack(spacing: 2) {
                        Label(tr("רק מאסטר", "Master only"), systemImage: "film").font(.callout.weight(.semibold))
                        Text("~" + durationLabel(EngineRunner.estimate("render", session: session))).font(.caption2).opacity(0.8)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 6)
                }
                .buttonStyle(.sr(.secondary, size: .regular))

                Button { go("render_clips") } label: {
                    VStack(spacing: 2) {
                        Label(tr("רק 6 קליפים", "6 clips only"), systemImage: "rectangle.split.1x2").font(.callout.weight(.semibold))
                        Text("~" + durationLabel(EngineRunner.estimate("render_clips", session: session))).font(.caption2).opacity(0.8)
                    }
                    .padding(.vertical, 6).padding(.horizontal, 6)
                }
                .buttonStyle(.sr(.secondary, size: .regular))
                .disabled(edit.clips.isEmpty)
                .help(edit.clips.isEmpty ? tr("הקליפים נבחרים בייצוא הכל", "Clips are picked by Export Everything") : "")
            }
            .disabled(engine.running)

            if engine.running || engine.queuedCount > 0 {
                VStack(spacing: 4) {
                    HStack {
                        Text(engine.step).font(.callout.weight(.semibold))
                        if !engine.detail.isEmpty {
                            Text("· " + engine.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        if let eta = engine.etaSeconds, engine.running {
                            Text(tr("נותרו ~\(durationLabel(eta))", "~\(durationLabel(eta)) left"))
                                .font(.callout.monospacedDigit().weight(.semibold))
                        }
                        if engine.running {
                            Button(tr("עצור", "Stop")) { engine.cancel() }
                                .buttonStyle(.sr(.destructive, size: .small))
                        }
                    }
                    ProgressView(value: engine.progress)
                    if engine.queuedCount > 0 {
                        Text(tr("בתור אחריו: \(engine.queuedCount) משימות (~\(durationLabel(engine.queuedEtaSeconds)))",
                                "Queued next: \(engine.queuedCount) job(s) (~\(durationLabel(engine.queuedEtaSeconds)))"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(tr("אפשר להקליט משהו חדש בינתיים. ייצוא נוסף ייכנס לתור אוטומטית.",
                            "You can record something new meanwhile. Another export is queued automatically."))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .background(Theme.well)
    }
}
