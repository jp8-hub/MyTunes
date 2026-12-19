import SwiftUI
import UIKit

/// One edit: an on/off switch plus a slider that shows its exact value, such as "-20".
struct FeatureRow: View {
    let feature: EditFeature
    var compact = false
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
        VStack(alignment: .leading, spacing: compact ? 0 : 4) {
            HStack {
                Text(feature.title).font(compact ? .subheadline : .body)
                Spacer()
                if setting.amount != 0 {
                    Button("Reset") { reset() }
                        .font(.caption)
                        .buttonStyle(.borderless)
                }
                Text(formatted)
                    .monospacedDigit()
                    .foregroundStyle(setting.amount == 0 ? .tertiary : .secondary)
                    .frame(minWidth: 40, alignment: .trailing)
            }
            Slider(value: Binding(get: { setting.amount }, set: { setAmount($0) }),
                   in: feature.range, step: 0.01)
                .tint(Theme.blush)
                // Double-tap the slider to put it back to 0.
                .simultaneousGesture(TapGesture(count: 2).onEnded { reset() })
                .accessibilityAction(named: "Reset to 0") { reset() }
            if let ends = feature.endLabels, !compact || setting.amount != 0 {
                HStack {
                    Text(ends.minus)
                    Spacer()
                    Text(ends.plus)
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            if !feature.shades.isEmpty && setting.amount > 0 {
                shadePicker
            }
        }
    }

    /// Sets the value, snapping to 0 near the middle, with a light tap when it reaches 0.
    private func setAmount(_ raw: Double) {
        let value = abs(raw) < 0.02 ? 0 : raw
        let old = setting.amount
        setting = FeatureSetting(enabled: true, amount: value, option: setting.option)
        // Reaching or crossing 0 gives a small haptic click, like other photo apps.
        if old != 0 && (value == 0 || (old < 0) != (value < 0)) { Haptics.tick() }
    }

    private func reset() {
        guard setting.amount != 0 else { return }
        setting = FeatureSetting(enabled: true, amount: 0, option: setting.option)
        Haptics.tick()
    }


    private var shadePicker: some View {
        let picked = feature.shade(setting.option).id
        return HStack(spacing: 12) {
            ForEach(feature.shades) { shade in
                Button {
                    setting.option = shade.id
                } label: {
                    Circle()
                        .fill(Color(red: shade.rgb.red, green: shade.rgb.green, blue: shade.rgb.blue))
                        .frame(width: 28, height: 28)
                        .overlay(Circle().stroke(Color.primary, lineWidth: picked == shade.id ? 2 : 0).padding(-3))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(shade.name)
                .accessibilityAddTraits(picked == shade.id ? .isSelected : [])
            }
            Spacer(minLength: 0)
            Text(feature.shade(setting.option).name)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var formatted: String {
        let value = feature.displayValue(setting.amount)
        return value > 0 ? "+\(value)" : "\(value)"
    }
}
