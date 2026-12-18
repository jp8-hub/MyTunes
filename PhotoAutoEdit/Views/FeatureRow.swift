import SwiftUI

/// One edit: an on/off switch plus a slider that shows its exact value, such as "-20".
struct FeatureRow: View {
    let feature: EditFeature
    @Binding var setting: FeatureSetting

    var body: some View {
        if feature.isSwitchOnly {
            Toggle(feature.title, isOn: $setting.enabled)
        } else {
            slider
        }
    }

    /// A slider with its exact number. 0 = unchanged.
    private var slider: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(feature.title)
                Spacer()
                if setting.amount != 0 {
                    Button("Reset") { setting.amount = 0 }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
                Text(formatted)
                    .monospacedDigit()
                    .foregroundStyle(setting.amount == 0 ? .tertiary : .secondary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            Slider(value: Binding(get: { setting.amount },
                                  set: { setting = FeatureSetting(enabled: true, amount: abs($0) < 0.02 ? 0 : $0,
                                                                  option: setting.option) }),
                   in: feature.range, step: 0.01)
                .tint(Theme.blush)
            if let ends = feature.endLabels {
                HStack {
                    Text(ends.minus)
                    Spacer()
                    Text(ends.plus)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if feature == .lipColour && setting.amount > 0 {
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
