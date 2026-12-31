import SwiftUI

struct VoiceLevel: View {
    let power: Float
    var body: some View {
        HStack(spacing: 5) {
            ForEach(0..<13, id: \.self) { i in
                let weight = 1 - abs(6 - Double(i)) / 8
                Capsule().fill(Color.jadeText)
                    .frame(width: 4, height: 5 + weight * Double(power) * (i.isMultiple(of: 2) ? 46 : 78))
            }
        }
        .frame(height: 84).animation(.linear(duration: 0.12), value: power)
        .accessibilityHidden(true)
    }
}

struct VoiceInputView: View {
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var session = LiveSession()
    @State private var useResult = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                if let failure = session.failure {
                    InlineFailure(message: failure, retry: { begin() }, settings: {
                        session.cancel()
                        dismiss()
                        app.openSettings(.speech)
                    })
                    Button(l("App permissions", "应用权限")) { UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!) }
                }
                if !session.text.isEmpty {
                    ScrollView {
                        Text(session.text).font(.title2).frame(maxWidth: .infinity, alignment: .leading)
                    }.defaultScrollAnchor(.bottom, for: .sizeChanges)
                } else {
                    Spacer()
                    Text(session.phase == .preparing ? l("Preparing…", "正在准备…") :
                            session.phase == .listening ? l("Listening…", "正在听…") : "")
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if session.phase == .listening {
                    VoiceLevel(power: session.level)
                    Text(TranscriptFormat.time(session.elapsed)).monospacedDigit().foregroundStyle(.secondary)
                }
                if session.phase == .preparing || session.phase == .finishing {
                    ProgressView().padding(20)
                } else if session.active {
                    Button {
                        useResult = true
                        session.finish()
                    } label: {
                        Label(l("Translate", "翻译"), systemImage: "stop.fill").frame(minWidth: 125, minHeight: 38)
                    }.jadeButtonStyle().accessibilityIdentifier("voice.finish")
                } else if !session.text.isEmpty {
                    Button(l("Use text", "使用此文本")) { submit() }.jadeButtonStyle()
                }
            }
            .contentColumn().padding(.vertical, 20)
            .background(WorkspaceBackground())
            .navigationTitle(app.pair.from.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { CloseButton() } }
            .task { begin() }
            .onChange(of: session.phase) { _, state in
                if state == .idle && useResult && session.failure == nil && !session.text.isEmpty { submit() }
            }
            .onChange(of: phase) { _, value in if value == .background { useResult = false; session.cancel() } }
            .onDisappear { useResult = false; session.cancel() }
        }.presentationDetents([.medium, .large])
    }

    private func begin() {
        useResult = false
        session.clear()
        session.start(app, pair: app.pair, translate: false)
    }
    private func submit() {
        let text = [app.work.input.trimmed, session.text].filter { !$0.isEmpty }.joined(separator: "\n")
        dismiss()
        app.work.edit(text, app: app)
    }
}
