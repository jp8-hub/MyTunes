import UIKit

/// Pictures made for sharing: before/after side by side, and the photo in a post (4:5) or story (9:16)
/// frame. The whole photo always stays in (nothing is cut off); the rest of the frame is a soft,
/// blurred copy of the photo itself.
enum ShareFormat: String, CaseIterable, Identifiable {
    case photo, beforeAfter, post, story
    var id: String { rawValue }

    var title: String {
        switch self {
        case .photo: return "Photo"
        case .beforeAfter: return "Before & after"
        case .post: return "Post 4:5"
        case .story: return "Story 9:16"
        }
    }

    var symbol: String {
        switch self {
        case .photo: return "photo"
        case .beforeAfter: return "rectangle.split.2x1"
        case .post: return "rectangle.portrait"
        case .story: return "iphone"
        }
    }
}

enum SharePictures {
    /// Before on the left, after on the right (or top and bottom for a wide photo), with small labels.
    static func beforeAfter(original: UIImage, edited: UIImage, maxSide: CGFloat = 2400) -> UIImage {
        let a = original.resized(maxSide: maxSide / 2), b = edited.resized(maxSide: maxSide / 2)
        let size = b.size
        let wide = size.width > size.height * 1.15
        let gap: CGFloat = max(6, min(size.width, size.height) * 0.012)
        let canvas = wide ? CGSize(width: size.width, height: size.height * 2 + gap)
                          : CGSize(width: size.width * 2 + gap, height: size.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: canvas))
            let first = CGRect(origin: .zero, size: size)
            let second = wide ? CGRect(x: 0, y: size.height + gap, width: size.width, height: size.height)
                              : CGRect(x: size.width + gap, y: 0, width: size.width, height: size.height)
            a.draw(in: first)
            b.draw(in: second)
            label("Before", in: first, ctx: ctx.cgContext)
            label("After", in: second, ctx: ctx.cgContext)
        }
    }

    /// The photo in a 4:5 or 9:16 frame, whole, on a blurred copy of itself.
    static func framed(_ photo: UIImage, aspect: CGFloat, longSide: CGFloat = 2400) -> UIImage {
        let canvas = CGSize(width: (longSide * aspect).rounded(), height: longSide)
        let p = photo.resized(maxSide: longSide)
        let fit = min(canvas.width / p.size.width, canvas.height / p.size.height)
        let shown = CGSize(width: p.size.width * fit, height: p.size.height * fit)
        let rect = CGRect(x: (canvas.width - shown.width) / 2, y: (canvas.height - shown.height) / 2,
                          width: shown.width, height: shown.height)
        let fill = max(canvas.width / p.size.width, canvas.height / p.size.height)
        let back = CGSize(width: p.size.width * fill, height: p.size.height * fill)
        let blurred = blur(p, radius: longSide * 0.03)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: canvas, format: format).image { ctx in
            blurred.draw(in: CGRect(x: (canvas.width - back.width) / 2, y: (canvas.height - back.height) / 2,
                                    width: back.width, height: back.height))
            UIColor.black.withAlphaComponent(0.12).setFill()
            ctx.fill(CGRect(origin: .zero, size: canvas))
            p.draw(in: rect)
        }
    }

    /// Writes a JPEG to the temporary folder, for the share sheet.
    static func file(_ image: UIImage, name: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).jpg")
        guard let data = image.jpegData(compressionQuality: 0.92) else { return nil }
        do { try data.write(to: url, options: .atomic); return url } catch { return nil }
    }

    private static func label(_ text: String, in rect: CGRect, ctx: CGContext) {
        let size = max(14, min(rect.width, rect.height) * 0.045)
        let font = UIFont.systemFont(ofSize: size, weight: .semibold)
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.white]
        let textSize = (text as NSString).size(withAttributes: attributes)
        let pad = size * 0.55
        let pill = CGRect(x: rect.minX + size * 0.7, y: rect.minY + size * 0.7,
                          width: textSize.width + pad * 2, height: textSize.height + pad * 0.9)
        UIColor.black.withAlphaComponent(0.45).setFill()
        UIBezierPath(roundedRect: pill, cornerRadius: pill.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: pill.minX + pad, y: pill.minY + pad * 0.45), withAttributes: attributes)
    }

    private static func blur(_ image: UIImage, radius: CGFloat) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let input = CIImage(cgImage: cg)
        let out = input.clampedToExtent().applyingGaussianBlur(sigma: Double(radius)).cropped(to: input.extent)
        guard let made = PhotoEditor.context.createCGImage(out, from: input.extent) else { return image }
        return UIImage(cgImage: made)
    }
}
