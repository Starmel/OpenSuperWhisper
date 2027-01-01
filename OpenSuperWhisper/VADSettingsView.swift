import SwiftUI

struct VADSettingsView: View {
    @Binding var threshold: Double

    var body: some View {
        Section {
            LabeledContent("Speech threshold") {
                Slider(value: $threshold, in: 0.1...0.9, step: 0.05)
                    .labelsHidden()
                    .accessibilityLabel("Voice Activity Detection Threshold")
                    .accessibilityValue(String(format: "%.2f", threshold))
                Text(String(format: "%.2f", threshold))
                    .monospacedDigit()
            }
        } header: {
            Text("Voice Activity Detection")
        } footer: {
            Text("Lower values keep quieter speech. Higher values filter more background noise.")
        }
    }
}

struct VADSettingsPreview: View {
    @State private var threshold = 0.5

    var body: some View {
        Form { VADSettingsView(threshold: $threshold) }
            .formStyle(.grouped)
            .frame(width: 480)
            .background(Color(.windowBackgroundColor))
    }
}

#Preview("VAD — Light") {
    VADSettingsPreview().preferredColorScheme(.light)
}

#Preview("VAD — Dark") {
    VADSettingsPreview().preferredColorScheme(.dark)
}
