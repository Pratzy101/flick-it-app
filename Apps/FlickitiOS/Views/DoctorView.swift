import FlickCore
import SwiftUI

/// The connection doctor: after a send fails for a reachability reason, says which case it is and
/// the fix for that computer's OS. Shown from the failed state of the flick screen (app only).
struct DoctorView: View {
    let model: SenderModel

    var body: some View {
        if let advice = model.diagnosis?.advice(for: model.lastTargetOS) {
            VStack(alignment: .leading, spacing: 8) {
                Label(advice.headline, systemImage: "stethoscope")
                    .font(.subheadline.weight(.semibold))
                if let name = model.lastTargetName {
                    Text(verbatim: name)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(advice.steps.enumerated()), id: \.offset) { index, step in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: "\(index + 1).")
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        Text(verbatim: step)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.footnote)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            .accessibilityElement(children: .combine)
            .accessibilityHint("Steps to fix the connection, then tap Retry.")
        }
    }
}
