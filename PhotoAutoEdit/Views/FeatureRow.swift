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
            }
        }
    }

    private var formatted: String {
        let value = feature.displayValue(setting.amount)
        return value > 0 ? "+\(value)" : "\(value)"
    }
}
