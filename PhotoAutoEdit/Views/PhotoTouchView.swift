import SwiftUI
import UIKit

/// All touches on the photo, handled in one place so they never fight each other:
/// - two fingers always zoom and move the photo (also while painting with a brush),
/// - one finger paints when a brush is on, or moves the zoomed photo otherwise,
/// - holding one finger still shows the original (not while painting),
/// - a double tap zooms in or out.
struct PhotoTouchView: UIViewRepresentable {
    var brushActive: Bool
    var onPaint: (_ phase: Phase, _ location: CGPoint) -> Void
    var onTransform: (_ phase: Phase, _ scale: CGFloat, _ startMidpoint: CGPoint, _ midpoint: CGPoint) -> Void
    var onPan: (_ phase: Phase, _ translation: CGSize) -> Void
    var onCompare: (Bool) -> Void
    var onDoubleTap: (CGPoint) -> Void

    enum Phase { case began, changed, ended, cancelled }

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        let doubleTap = UITapGestureRecognizer(target: view, action: #selector(TouchView.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.cancelsTouchesInView = false
        doubleTap.delaysTouchesEnded = false
        view.addGestureRecognizer(doubleTap)
        return view
    }

    func updateUIView(_ view: TouchView, context: Context) {
        view.owner = self
    }

    final class TouchView: UIView {
        var owner: PhotoTouchView?
        private var touches: [UITouch] = []
        private enum Mode { case none, paint, pan, transform, compare }
        private var mode: Mode = .none
        private var startPoint: CGPoint = .zero
        private var transformStart: (distance: CGFloat, midpoint: CGPoint)?
        private var compareTimer: Timer?

        @objc func doubleTapped(_ recognizer: UITapGestureRecognizer) {
            guard owner?.brushActive == false else { return }
            owner?.onDoubleTap(recognizer.location(in: self))
        }

        override func touchesBegan(_ new: Set<UITouch>, with event: UIEvent?) {
            touches.append(contentsOf: new)
            if touches.count >= 2 {
                startTransform()
            } else if let touch = touches.first {
                startPoint = touch.location(in: self)
                if owner?.brushActive == true {
                    mode = .paint
                    owner?.onPaint(.began, startPoint)
                } else {
                    mode = .none
                    compareTimer?.invalidate()
                    compareTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: false) { [weak self] _ in
                        guard let self, self.mode == .none, self.touches.count == 1 else { return }
                        self.mode = .compare
                        self.owner?.onCompare(true)
                    }
                }
            }
        }

        private func startTransform() {
            // A second finger: stop painting or comparing, and zoom/move instead.
            compareTimer?.invalidate()
            switch mode {
            case .paint: owner?.onPaint(.cancelled, startPoint)
            case .compare: owner?.onCompare(false)
            case .pan: owner?.onPan(.ended, .zero)
            case .transform: owner?.onTransform(.ended, 1, .zero, .zero)
            case .none: break
            }
            let a = touches[0].location(in: self), b = touches[1].location(in: self)
            transformStart = (max(hypot(a.x - b.x, a.y - b.y), 1), CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
            mode = .transform
            owner?.onTransform(.began, 1, transformStart!.midpoint, transformStart!.midpoint)
        }

        override func touchesMoved(_ moved: Set<UITouch>, with event: UIEvent?) {
            switch mode {
            case .transform:
                guard touches.count >= 2, let start = transformStart else { return }
                let a = touches[0].location(in: self), b = touches[1].location(in: self)
                let distance = max(hypot(a.x - b.x, a.y - b.y), 1)
                owner?.onTransform(.changed, distance / start.distance, start.midpoint,
                                   CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2))
            case .paint:
                guard let touch = touches.first else { return }
                for sample in event?.coalescedTouches(for: touch) ?? [touch] {
                    owner?.onPaint(.changed, sample.location(in: self))
                }
            case .none, .pan:
                guard let touch = touches.first else { return }
                let p = touch.location(in: self)
                let moved = CGSize(width: p.x - startPoint.x, height: p.y - startPoint.y)
                if mode == .none, hypot(moved.width, moved.height) > 6 {
                    compareTimer?.invalidate()
                    mode = .pan
                    owner?.onPan(.began, .zero)
                }
                if mode == .pan { owner?.onPan(.changed, moved) }
            case .compare:
                break
            }
        }

        override func touchesEnded(_ ended: Set<UITouch>, with event: UIEvent?) { finish(ended, cancelled: false) }
        override func touchesCancelled(_ ended: Set<UITouch>, with event: UIEvent?) { finish(ended, cancelled: true) }

        private func finish(_ ended: Set<UITouch>, cancelled: Bool) {
            touches.removeAll { ended.contains($0) }
            compareTimer?.invalidate()
            switch mode {
            case .paint:
                owner?.onPaint(cancelled ? .cancelled : .ended, ended.first?.location(in: self) ?? startPoint)
                mode = .none
            case .compare:
                owner?.onCompare(false)
                mode = .none
            case .pan:
                owner?.onPan(.ended, .zero)
                mode = .none
            case .transform:
                if touches.count < 2 {
                    owner?.onTransform(.ended, 1, .zero, .zero)
                    // The finger left on the photo starts nothing new until it is lifted.
                    mode = touches.isEmpty ? .none : .compare
                    if mode == .compare { mode = .none; startPoint = touches.first?.location(in: self) ?? .zero; mode = .pan; owner?.onPan(.began, .zero) }
                }
            case .none:
                break
            }
            if touches.isEmpty { mode = .none }
        }
    }
}
