import SwiftUI
import AVFoundation

struct RecordView: View {
    @EnvironmentObject var recorder: Recorder
    @EnvironmentObject var mic: MicMonitor

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.07, green: 0.07, blue: 0.11), Color(red: 0.16, green: 0.05, blue: 0.10)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()

            ScrollView {
                HStack(alignment: .top, spacing: 24) {
                    VStack(spacing: 20) {
                        VStack(spacing: 6) {
                            Text("StudioRec")
                                .font(.system(size: 44, weight: .heavy, design: .rounded))
                            Text(tr("מסך, מצלמה ומיקרופון במקביל. סאונד של אולפן. הכל על המחשב.",
                                    "Screen, camera and mic together. Studio sound. All on your Mac."))
                                .foregroundStyle(.secondary)
                        }
                        sources
                        recordButton
                        Text(recorder.isRecording ? timeString(recorder.elapsed) : recorder.status)
                            .font(.title3.monospacedDigit())
                            .foregroundStyle(recorder.isRecording ? .red : .secondary)
                        if recorder.isRecording {
                            HStack {
                                Button(recorder.isPaused ? tr("המשך", "Resume") : tr("השהה", "Pause")) {
                                    Task { await recorder.togglePause() }
                                }
                                Button(tr("עצור", "Stop")) { Task { await recorder.stop() } }.tint(.red)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                    .frame(maxWidth: 480)

                    prompterCard.frame(maxWidth: 420)
                }
                .padding(30)
                .frame(maxWidth: .infinity)
            }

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
        .task {
            await recorder.refreshDevices()
            mic.start(deviceID: recorder.micID)
        }
        .onChange(of: recorder.micID) { _, id in mic.start(deviceID: id) }
    }

    private var sources: some View {
        VStack(spacing: 14) {
            devicePicker(tr("מסך", "Screen"), "display", $recorder.displayID, recorder.displays)
            HStack {
                devicePicker(tr("מצלמה", "Camera"), "video", $recorder.cameraID, recorder.cameras)
                    .disabled(!recorder.recordCamera)
                Toggle("", isOn: $recorder.recordCamera).labelsHidden().toggleStyle(.switch)
            }
            devicePicker(tr("מיקרופון", "Microphone"), "mic", $recorder.micID, recorder.mics)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: mic.level > 0.08 ? "waveform" : "mic")
                        .foregroundStyle(mic.level > 0.08 ? .green : .secondary)
                    Text(mic.level > 0.08
                         ? tr("המיקרופון עובד, שומע אותך", "Microphone works, hearing you")
                         : tr("דבר כדי לבדוק את המיקרופון", "Say something to test the mic"))
                        .font(.callout)
                    Spacer()
                    Text(mic.deviceName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                LevelMeter(level: mic.level).frame(height: 10)
                Button {
                    AVCaptureDevice.showSystemUserInterface(.microphoneModes)
                } label: {
                    Label(tr("בידוד קול של אפל (Voice Isolation)", "Apple Voice Isolation"), systemImage: "person.wave.2")
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
            .padding(10)
            .background(.black.opacity(0.25), in: RoundedRectangle(cornerRadius: 10))

            Toggle(isOn: $recorder.recordSystemAudio) {
                Label(tr("גם סאונד מהמחשב", "Also record system audio"), systemImage: "speaker.wave.2")
            }
            .toggleStyle(.switch)
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(tr("רענן מכשירים", "Refresh devices")) { Task { await recorder.refreshDevices() } }
                .buttonStyle(.borderless)
                .font(.caption)
        }
        .padding(20)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
        .disabled(recorder.isRecording)
    }

    private var recordButton: some View {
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
        .help(tr("התחל או עצור הקלטה  ⇧⌘R", "Start or stop recording  ⇧⌘R"))
    }

    private var prompterCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(tr("טלפרומפטר", "Teleprompter"), systemImage: "text.alignleft").font(.headline)
            Text(tr("הדבק כאן את התסריט. בזמן הקלטה הוא גולל בפאנל שליד המצלמה ולא נכנס להקלטה.",
                    "Paste your script here. While recording it scrolls in the panel near the camera and is never recorded."))
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $recorder.script)
                .font(.system(size: 15))
                .frame(minHeight: 260)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            HStack {
                Text(tr("מהירות", "Speed")).font(.caption)
                Slider(value: $recorder.prompterSpeed, in: 0.2...4)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("פקודות בזמן הקלטה", "Commands while recording")).font(.caption.weight(.semibold))
                Text(tr("מספריים בפאנל, או להגיד בקול: קלוד מחק. המשפט האחרון יימחק אוטומטית בעריכה.",
                        "Scissors in the panel, or say: Claude delete. The last sentence is cut automatically."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
    }

    private func devicePicker(_ title: String, _ icon: String, _ sel: Binding<String>, _ options: [DeviceOption]) -> some View {
        Picker(selection: sel) {
            ForEach(options) { Text($0.name).tag($0.id) }
        } label: {
            Label(title, systemImage: icon).frame(width: 110, alignment: .leading)
        }
    }
}
