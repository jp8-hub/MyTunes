import SwiftUI
import UIKit

/// One edit: an on/off switch plus a slider that shows its exact value, such as "-20".
struct FeatureRow: View {
    let feature: EditFeature
    /// The editor's look: icon tile, value pill and a slim slider.
    var compact = false
    /// How many of the user's photos this value was learned from (nil: not learned).
    var learned: Int? = nil
    @Binding var setting: FeatureSetting

    var body: some View {
        if compact {
            modern
        } else if feature.isSwitchOnly {
            Toggle(feature.title, isOn: $setting.enabled)
        } else {
            slider
        }
    }

    // MARK: Editor row

    private var modern: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Theme.soft)
                    .frame(width: 32, height: 32)
                    .overlay(Image(systemName: feature.symbol).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.blush))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(feature.title).font(.subheadline.weight(.semibold)).foregroundStyle(Theme.ink)
                    if let learned, learned > 0 {
                        Text("Learned from \(learned) photo\(learned == 1 ? "" : "s")")
                            .font(.caption2).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 8)
                if feature.isSwitchOnly {
                    Toggle(feature.title, isOn: $setting.enabled).labelsHidden().tint(Theme.blush)
                } else {
                    valuePill
                }
            }
            if !feature.isSwitchOnly {
                VStack(alignment: .leading, spacing: 8) {
                    if !feature.shades.isEmpty && setting.amount > 0 { shadePicker }
                    TuneSlider(value: Binding(get: { setting.amount }, set: { setAmount($0) }),
                               range: feature.range, onReset: reset)
                        .accessibilityLabel(feature.title)
                        .accessibilityValue(formatted)
                    if let ends = feature.endLabels, setting.amount != 0 {
                        HStack { Text(ends.minus); Spacer(); Text(ends.plus) }
                            .font(.caption2).foregroundStyle(Theme.muted)
                    }
                }
                .padding(.leading, 44)
            }
        }
        .padding(.vertical, 12)
    }

    private var valuePill: some View {
        let on = setting.amount != 0
        return Text(on ? formatted : "0")
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(on ? Theme.blush : Theme.muted)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(on ? Theme.soft : Color(white: 0.5, opacity: 0.12)))
            .onTapGesture(count: 2) { reset() }
            .accessibilityHidden(true)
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
                        .overlay(Circle().stroke(Theme.ink, lineWidth: picked == shade.id ? 2 : 0).padding(-3))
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

/// A slim slider: 3 pt track, a tick at 0 for two-way values, blush fill from 0, a white knob.
/// Double-tap puts it back to 0.
struct TuneSlider: View {
    @Binding var value: Double
    let range: ClosedRange<Double>
    var onReset: () -> Void = {}
    @State private var dragging = false
    @State private var sideways: Bool?

    private let knob: CGFloat = 24

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width - knob
            let span = range.upperBound - range.lowerBound
            let fraction = CGFloat((min(max(value, range.lowerBound), range.upperBound) - range.lowerBound) / span)
            let zero = CGFloat((0 - range.lowerBound) / span)
            let x = knob / 2 + width * fraction
            let x0 = knob / 2 + width * zero
            ZStack(alignment: .leading) {
                Capsule().fill(Color(white: 0.5, opacity: 0.2)).frame(height: 3)
                    .padding(.horizontal, knob / 2)
                if range.lowerBound < 0 {
                    Capsule().fill(Color(white: 0.5, opacity: 0.45)).frame(width: 2, height: 10)
                        .position(x: x0, y: geo.size.height / 2)
                }
                Capsule().fill(Theme.blush)
                    .frame(width: abs(x - x0), height: 3)
                    .position(x: (x + x0) / 2, y: geo.size.height / 2)
                Circle().fill(.white)
                    .frame(width: knob, height: knob)
                    .shadow(color: .black.opacity(dragging ? 0.28 : 0.18), radius: dragging ? 6 : 3, y: 1)
                    .overlay(Circle().stroke(Color(white: 0.5, opacity: 0.15), lineWidth: 0.5))
                    .scaleEffect(dragging ? 1.12 : 1)
                    .position(x: x, y: geo.size.height / 2)
            }
            .contentShape(Rectangle())
            // A finger that moves up or down is scrolling the panel, not setting the value: only a
            // sideways drag moves the slider (scrolling past a slider used to change it by accident).
            .gesture(DragGesture(minimumDistance: 8)
                .onChanged { g in
                    if sideways == nil { sideways = abs(g.translation.width) > abs(g.translation.height) }
                    guard sideways == true else { return }
                    if !dragging { withAnimation(.snappy(duration: 0.15)) { dragging = true } }
                    let f = min(max((g.location.x - knob / 2) / max(width, 1), 0), 1)
                    value = range.lowerBound + Double(f) * span
                }
                .onEnded { _ in
                    sideways = nil
                    withAnimation(.snappy(duration: 0.2)) { dragging = false }
                })
            .simultaneousGesture(TapGesture(count: 2).onEnded { onReset() })
        }
        .frame(height: 30)
        .accessibilityElement()
        .accessibilityValue(Text("\(Int((value * 100).rounded()))"))
        .accessibilityAdjustableAction { direction in
            let step = (range.upperBound - range.lowerBound) / 20
            switch direction {
            case .increment: value = min(range.upperBound, value + step)
            case .decrement: value = max(range.lowerBound, value - step)
            @unknown default: break
            }
        }
        .accessibilityAction(named: "Reset to 0") { onReset() }
    }
}
