import AppKit
import CoreText
import Foundation

/// A small paginating layout engine on top of Core Text. Content is laid out top-down
/// into pages first, so the total page count is known before anything is drawn
/// ("Page 3 of 12", Bates numbers).
final class PageLayout {
    static let pageSize = CGSize(width: 612, height: 792) // US Letter, points
    let marginLeft: CGFloat = 60
    let marginRight: CGFloat = 60
    let contentTop: CGFloat = 78
    let contentBottom: CGFloat = 792 - 66

    var contentWidth: CGFloat { Self.pageSize.width - marginLeft - marginRight }

    enum Item {
        case text(CTFramesetter, CFRange, CGRect)
        case image(CGImage, CGRect)
        case line(CGPoint, CGPoint, CGColor, CGFloat)
        case box(CGRect, CGColor)
    }

    private(set) var pages: [[Item]] = [[]]
    private(set) var y: CGFloat

    init() {
        y = contentTop
    }

    var remaining: CGFloat { contentBottom - y }
    var atTopOfPage: Bool { y <= contentTop + 0.5 }

    func newPage() {
        pages.append([])
        y = contentTop
    }

    func space(_ h: CGFloat) {
        if !atTopOfPage { y = min(y + h, contentBottom) }
    }

    func measure(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard text.length > 0 else { return 0 }
        let fs = CTFramesetterCreateWithAttributedString(text as CFAttributedString)
        let size = CTFramesetterSuggestFrameSizeWithConstraints(
            fs, CFRange(location: 0, length: 0), nil,
            CGSize(width: width, height: .greatestFiniteMagnitude), nil)
        return ceil(size.height)
    }

    /// Adds text, splitting it across pages when needed. If the whole block is no taller
    /// than `keepTogether`, it is moved to the next page instead of being split.
    func addText(_ text: NSAttributedString, indent: CGFloat = 0, keepTogether: CGFloat = 0, spacingAfter: CGFloat = 0) {
        guard text.length > 0 else { return }
        let width = contentWidth - indent
        let fs = CTFramesetterCreateWithAttributedString(text as CFAttributedString)

        if keepTogether > 0 {
            let full = measure(text, width: width)
            if full <= keepTogether && full > remaining && !atTopOfPage { newPage() }
        }

        var start = 0
        while start < text.length {
            var fit = CFRange()
            let size = CTFramesetterSuggestFrameSizeWithConstraints(
                fs, CFRange(location: start, length: 0), nil,
                CGSize(width: width, height: remaining), &fit)
            if fit.length == 0 {
                if atTopOfPage { break } // cannot fit even one line; avoid looping forever
                newPage()
                continue
            }
            let h = ceil(size.height)
            pages[pages.count - 1].append(.text(fs, CFRange(location: start, length: fit.length),
                                                CGRect(x: marginLeft + indent, y: y, width: width, height: h)))
            y += h
            start += fit.length
            if start < text.length { newPage() }
        }
        y += spacingAfter
    }

    func addImage(_ image: CGImage, maxWidth: CGFloat, maxHeight: CGFloat, indent: CGFloat = 0, spacingAfter: CGFloat = 0) {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        guard w > 0, h > 0 else { return }
        let scale = min(maxWidth / w, maxHeight / h, 1.0)
        let size = CGSize(width: w * scale, height: h * scale)
        if size.height > remaining && !atTopOfPage { newPage() }
        pages[pages.count - 1].append(.image(image, CGRect(x: marginLeft + indent, y: y, width: size.width, height: size.height)))
        y += size.height + spacingAfter
    }

    func addRule(color: CGColor = CGColor(gray: 0.75, alpha: 1), width: CGFloat = 0.5, spacing: CGFloat = 6) {
        if remaining < spacing * 2 { newPage(); return }
        y += spacing
        pages[pages.count - 1].append(.line(CGPoint(x: marginLeft, y: y), CGPoint(x: marginLeft + contentWidth, y: y), color, width))
        y += spacing
    }

    // MARK: - Drawing

    /// Converts top-down layout coordinates to PDF (bottom-up) coordinates.
    private func flip(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: Self.pageSize.height - r.maxY, width: r.width, height: r.height)
    }

    func draw(page index: Int, in ctx: CGContext) {
        ctx.textMatrix = .identity
        for item in pages[index] {
            switch item {
            case .text(let fs, let range, let rect):
                // A little extra room at the bottom so rounding never drops the last line.
                var r = flip(rect)
                r.origin.y -= 4
                r.size.height += 4
                let frame = CTFramesetterCreateFrame(fs, range, CGPath(rect: r, transform: nil), nil)
                CTFrameDraw(frame, ctx)
            case .image(let img, let rect):
                ctx.interpolationQuality = .high
                ctx.draw(img, in: flip(rect))
                ctx.setStrokeColor(CGColor(gray: 0.8, alpha: 1))
                ctx.setLineWidth(0.5)
                ctx.stroke(flip(rect))
            case .line(let a, let b, let color, let w):
                ctx.setStrokeColor(color)
                ctx.setLineWidth(w)
                ctx.move(to: CGPoint(x: a.x, y: Self.pageSize.height - a.y))
                ctx.addLine(to: CGPoint(x: b.x, y: Self.pageSize.height - b.y))
                ctx.strokePath()
            case .box(let rect, let color):
                ctx.setFillColor(color)
                ctx.fill(flip(rect))
            }
        }
    }

    /// Draws one line of text with its baseline at `baseline` (top-down coordinates).
    static func drawLine(_ text: NSAttributedString, in ctx: CGContext, x: CGFloat, baseline: CGFloat, alignRight: Bool = false, center: Bool = false) {
        let line = CTLineCreateWithAttributedString(text as CFAttributedString)
        let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        var px = x
        if alignRight { px = x - width }
        if center { px = x - width / 2 }
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: px, y: pageSize.height - baseline)
        CTLineDraw(line, ctx)
    }
}

/// Text styling helpers. Core Text attribute keys are used directly so styling is
/// honored when drawing into a PDF context.
enum Style {
    static let ink = CGColor(gray: 0.08, alpha: 1)
    static let muted = CGColor(gray: 0.42, alpha: 1)
    static let me = CGColor(red: 0.0, green: 0.33, blue: 0.75, alpha: 1)
    static let them = CGColor(red: 0.12, green: 0.12, blue: 0.12, alpha: 1)
    static let warn = CGColor(red: 0.62, green: 0.18, blue: 0.0, alpha: 1)
    static let verified = CGColor(red: 0.08, green: 0.45, blue: 0.22, alpha: 1)

    static func paragraph(_ alignment: CTTextAlignment = .left, lineSpacing: CGFloat = 1.5) -> CTParagraphStyle {
        var align = alignment
        var spacing = lineSpacing
        return withUnsafeBytes(of: &align) { a in
            withUnsafeBytes(of: &spacing) { s in
                let settings = [
                    CTParagraphStyleSetting(spec: .alignment, valueSize: MemoryLayout<CTTextAlignment>.size, value: a.baseAddress!),
                    CTParagraphStyleSetting(spec: .lineSpacingAdjustment, valueSize: MemoryLayout<CGFloat>.size, value: s.baseAddress!),
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }
    }

    static func attrs(size: CGFloat, weight: NSFont.Weight = .regular, color: CGColor = ink,
                      italic: Bool = false, mono: Bool = false, alignment: CTTextAlignment = .left) -> [NSAttributedString.Key: Any] {
        var font: NSFont = mono ? .monospacedSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        if italic {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): color,
            NSAttributedString.Key(kCTParagraphStyleAttributeName as String): paragraph(alignment),
        ]
    }

    static func text(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, color: CGColor = ink,
                     italic: Bool = false, mono: Bool = false, alignment: CTTextAlignment = .left) -> NSMutableAttributedString {
        NSMutableAttributedString(string: s, attributes: attrs(size: size, weight: weight, color: color, italic: italic, mono: mono, alignment: alignment))
    }
}

extension NSMutableAttributedString {
    @discardableResult
    func add(_ s: String, size: CGFloat, weight: NSFont.Weight = .regular, color: CGColor = Style.ink,
             italic: Bool = false, mono: Bool = false) -> NSMutableAttributedString {
        append(Style.text(s, size: size, weight: weight, color: color, italic: italic, mono: mono))
        return self
    }
}
