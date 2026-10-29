import SwiftUI

struct VADSettingsView: View {
    @Binding var threshold: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Voice Activity Detection")
                .font(.headline)
                .foregroundColor(.primary)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speech Threshold:")
                        .font(.subheadline)
                    Spacer()
                    Text(String(format: "%.2f", threshold))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .monospacedDigit()
                }

                Slider(value: $threshold, in: 0.1...0.9, step: 0.05)
                    .accessibilityLabel("Voice Activity Detection Threshold")
                    .accessibilityValue(String(format: "%.2f", threshold))

                Text("Lower values keep quieter speech. Higher values filter more background noise.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.controlBackgroundColor).opacity(0.3))
        .cornerRadius(12)
    }
}

struct VADSettingsPreview: View {
    @State private var threshold = 0.5

    var body: some View {
        VADSettingsView(threshold: $threshold)
            .padding()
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
