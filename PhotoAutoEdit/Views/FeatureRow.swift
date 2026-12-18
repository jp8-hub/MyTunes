import SwiftUI

/// One edit: an on/off switch plus a slider that shows its exact value, such as "-20".
struct FeatureRow: View {
    let feature: EditFeature
    @Binding var setting: FeatureSetting

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: $setting.enabled) {
                HStack {
                    Text(feature.title)
                    Spacer()
                    if setting.enabled && !feature.isSwitchOnly {
                        Text(formatted)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if setting.enabled && !feature.isSwitchOnly {
                Slider(value: $setting.amount, in: feature.range, step: 0.01)
                    .tint(Theme.blush)
            }
            if setting.enabled && feature == .lipColour {
                shadePicker
            }
        }
    }

    private var shadePicker: some View {
        HStack(spacing: 12) {
            ForEach(LipShade.allCases) { shade in
                let selected = (setting.option ?? LipShade.rose.rawValue) == shade.rawValue
                Button {
                    setting.option = shade.rawValue
                } label: {
                    Circle()
                        .fill(Color(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue))
                        .frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Color.primary, lineWidth: selected ? 2 : 0).padding(-3))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shade.name)
            }
        }
        .padding(.vertical, 4)
    }

    private var formatted: String {
        let value = feature.displayValue(setting.amount)
        return value > 0 ? "+\(value)" : "\(value)"
    }
}
