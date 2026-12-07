import SwiftUI

struct RecordView: View {
    @EnvironmentObject var recorder: Recorder

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.07, green: 0.07, blue: 0.11), Color(red: 0.16, green: 0.05, blue: 0.10)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            VStack(spacing: 24) {
                VStack(spacing: 6) {
                    Text("StudioRec")
                        .font(.system(size: 44, weight: .heavy, design: .rounded))
                    Text("מסך, מצלמה ומיקרופון במקביל. איכות אולפן. הכל על המחשב.")
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 14) {
                    devicePicker("מסך", "display", $recorder.displayID, recorder.displays)
                    HStack {
                        devicePicker("מצלמה", "video", $recorder.cameraID, recorder.cameras)
                            .disabled(!recorder.recordCamera)
                        Toggle("", isOn: $recorder.recordCamera).labelsHidden().toggleStyle(.switch)
                    }
                    devicePicker("מיקרופון", "mic", $recorder.micID, recorder.mics)
                    Toggle(isOn: $recorder.recordSystemAudio) {
                        Label("גם סאונד מהמחשב", systemImage: "speaker.wave.2")
                    }
                    .toggleStyle(.switch)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                .disabled(recorder.isRecording)

                Button {
                    Task {
                        if recorder.isRecording { await recorder.stop() } else { await recorder.start() }
                    }
                } label: {
                    ZStack {
                        Circle()
                            .fill(recorder.isRecording ? Color.white : Color.red)
                            .frame(width: 104, height: 104)
                            .shadow(color: .red.opacity(0.6), radius: recorder.isRecording ? 4 : 22)
                        if recorder.isRecording {
                            RoundedRectangle(cornerRadius: 7).fill(.red).frame(width: 36, height: 36)
                        } else {
                            Circle().stroke(.white.opacity(0.8), lineWidth: 3).frame(width: 90, height: 90)
                        }
                    }
                }
                .buttonStyle(.plain)
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .help("התחל או עצור הקלטה  ⇧⌘R")

                Text(recorder.isRecording ? timeString(recorder.elapsed) : recorder.status)
                    .font(.title3.monospacedDigit())
                    .foregroundStyle(recorder.isRecording ? .red : .secondary)

                Button("רענן מכשירים") { Task { await recorder.refreshDevices() } }
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
            .frame(maxWidth: 540)
            .padding(30)

            if let c = recorder.countdown {
                Text("\(c)")
                    .font(.system(size: 180, weight: .black, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(radius: 24)
                    .transition(.scale.combined(with: .opacity))
                    .id(c)
            }
        }
        .animation(.spring(duration: 0.35), value: recorder.countdown)
        .task { await recorder.refreshDevices() }
    }

    private func devicePicker(_ title: String, _ icon: String, _ sel: Binding<String>, _ options: [DeviceOption]) -> some View {
        Picker(selection: sel) {
            ForEach(options) { Text($0.name).tag($0.id) }
        } label: {
            Label(title, systemImage: icon).frame(width: 110, alignment: .leading)
        }
    }
}
