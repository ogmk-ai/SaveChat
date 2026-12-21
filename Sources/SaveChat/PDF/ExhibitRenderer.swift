import AppKit
import CoreText
import Foundation
import ImageIO

struct ExhibitOptions {
    /// Exhibit label, case caption and Bates numbers are optional; empty means left off the PDF.
    var exhibitLabel = ""
    var caseCaption = ""
    var batesPrefix = ""
    var batesStart = 1
    var ownerName = "Me"
    var ownerHandle = ""
    var timeZone: TimeZone = .current
    var includeImages = true
    var preparedBy = ""
}

struct ExhibitContent {
    let conversation: Conversation
    let title: String
    let selected: [Message]
    let totalInRange: Int
    let rangeStart: Date
    let rangeEnd: Date
    let allMessagesByID: [String: Message]
    let extraction: ExtractionInfo
    let kakaoCheck: KakaoVerification?
    let resolver: NameResolver?
}

/// Renders a conversation as a paginated, court-exhibit style PDF:
/// a cover page with an extraction note, then a numbered transcript.
final class ExhibitRenderer {
    private let content: ExhibitContent
    private let options: ExhibitOptions
    private let layout = PageLayout()
    private let stamp: DateFormatter
    private let dayFormat: DateFormatter

    init(content: ExhibitContent, options: ExhibitOptions) {
        self.content = content
        self.options = options

        stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.timeZone = options.timeZone
        stamp.dateFormat = "MM/dd/yyyy h:mm:ss a zzz"

        dayFormat = DateFormatter()
        dayFormat.locale = Locale(identifier: "en_US_POSIX")
        dayFormat.timeZone = options.timeZone
        dayFormat.dateFormat = "EEEE, MMMM d, yyyy"
    }

    func render(to url: URL) throws {
        buildCover()
        layout.newPage()
        buildTranscript()
        try write(to: url)
    }

    // MARK: - Names

    private func name(for message: Message) -> String {
        message.isFromMe ? ownerLabel : person(message.senderHandle)
    }

    private var ownerLabel: String {
        let n = options.ownerName.isEmpty ? "Me" : options.ownerName
        return options.ownerHandle.isEmpty ? "\(n) (device owner)" : "\(n) (\(HandleFormat.pretty(options.ownerHandle)), device owner)"
    }

    private func person(_ handle: String?) -> String {
        guard let handle else { return "Unknown sender" }
        let pretty = HandleFormat.pretty(handle)
        if let n = content.resolver?.name(for: handle) { return "\(n) (\(pretty))" }
        return pretty
    }

    private func offsetDescription(_ date: Date) -> String {
        let tz = options.timeZone
        let secs = tz.secondsFromGMT(for: date)
        let sign = secs < 0 ? "\u{2212}" : "+"
        let h = abs(secs) / 3600, m = (abs(secs) % 3600) / 60
        return String(format: "UTC%@%02d:%02d", sign, h, m)
    }

    private static func bytes(_ n: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
    }

    // MARK: - Cover page

    private func row(_ label: String, _ value: String) {
        let t = NSMutableAttributedString()
        t.add("\(label)  ", size: 9.5, weight: .semibold, color: Style.muted)
        t.add(value, size: 10.5)
        layout.addText(t, spacingAfter: 5)
    }

    private func heading(_ s: String) {
        layout.space(10)
        layout.addText(Style.text(s.uppercased(), size: 9.5, weight: .bold, color: Style.muted), keepTogether: 40)
        layout.addRule(spacing: 4)
    }

    private func buildCover() {
        if options.exhibitLabel.isEmpty {
            layout.addText(Style.text(content.conversation.source.conversationHeading, size: 24, weight: .bold), spacingAfter: 4)
            layout.addText(Style.text(content.title, size: 15, weight: .medium, color: Style.muted), spacingAfter: 2)
        } else {
            layout.addText(Style.text(options.exhibitLabel, size: 26, weight: .bold), spacingAfter: 4)
            layout.addText(Style.text("Text message conversation", size: 15, weight: .medium, color: Style.muted), spacingAfter: 2)
        }
        if !options.caseCaption.isEmpty {
            layout.addText(Style.text(options.caseCaption, size: 11, italic: true), spacingAfter: 2)
        }
        layout.space(8)

        heading("Conversation")
        row("Conversation", content.title)
        row("Type", content.conversation.isGroup ? "Group conversation" : "One-on-one conversation")
        row("Device owner", ownerLabel)
        let others = content.conversation.handles.map { person($0) }.joined(separator: "\n")
        row(content.conversation.isGroup ? "Other participants" : "Other participant", others)
        row("Services", content.conversation.services.filter { !$0.isEmpty }.sorted().joined(separator: ", "))
        row("Date range", "\(stamp.string(from: content.rangeStart)) to \(stamp.string(from: content.rangeEnd))")
        row("Time zone", "\(options.timeZone.identifier) (\(offsetDescription(content.rangeStart))). All times in this exhibit are shown in this time zone.")
        let omitted = content.totalInRange - content.selected.count
        var count = "\(content.selected.count) message\(content.selected.count == 1 ? "" : "s")"
        if omitted > 0 {
            count += " of \(content.totalInRange) in the date range (\(omitted) not selected for this exhibit)"
        } else {
            count += " (every message in the date range)"
        }
        row("Messages included", count)

        heading("Source and extraction")
        let x = content.extraction
        row("Source", x.sourceApp)
        row("How obtained", x.sourceDescription)
        row("Extracted", "\(stamp.string(from: x.copiedAt)) on \(x.computerName), macOS \(x.macOSVersion)")
        row("Tool", "\(x.appVersion). Message text is reproduced exactly as stored; nothing was edited or summarized.")
        for f in x.files {
            let t = NSMutableAttributedString()
            t.add("\(f.name)", size: 9.5, weight: .semibold)
            t.add("  \(Self.bytes(f.byteCount))", size: 9.5, color: Style.muted)
            if let mod = f.modified { t.add(", last modified \(stamp.string(from: mod))", size: 9.5, color: Style.muted) }
            t.add("\nSHA-256 ", size: 8.5, color: Style.muted)
            t.add(f.sha256, size: 8.5, mono: true)
            layout.addText(t, spacingAfter: 6)
        }

        if let check = content.kakaoCheck {
            buildKakaoCheckSummary(check)
        }

        heading("How to read this exhibit")
        var notes = [
            "Messages appear oldest first and are numbered in order (#1, #2, ...).",
            "Each message shows its date and time, sender, and service (iMessage, SMS or RCS).",
            "Reactions such as \u{201C}Loved\u{201D} or \u{201C}Liked\u{201D} are listed under the message they react to, with who reacted and when.",
            "Messages edited after sending are marked, with earlier versions shown when the database still has them. Messages the sender unsent are marked as unsent.",
            "Photos are shown inline. Other attachments are listed by file name. An attachment marked \u{201C}not on this Mac\u{201D} existed in the conversation but its file was not downloaded to this computer.",
        ]
        if content.conversation.source == .whatsApp {
            notes.append("WhatsApp reactions, replies and edit history are not shown in this version of SaveChat. Messages marked \u{201C}[Forwarded]\u{201D} were forwarded from another chat.")
        }
        if content.conversation.source == .kakaoTalk {
            notes.append("This conversation comes from a file exported with KakaoTalk's Export chat feature. KakaoTalk records times to the minute, so seconds show as :00. Photos and files appear as KakaoTalk's placeholder text (for example \u{201C}Photo\u{201D} or \u{201C}사진\u{201D}).")
        }
        for n in notes {
            layout.addText(Style.text("\u{2022}  \(n)", size: 9.5), spacingAfter: 3)
        }

        if !options.preparedBy.isEmpty {
            layout.space(24)
            layout.addText(Style.text("Prepared by: \(options.preparedBy)", size: 10.5), keepTogether: 80, spacingAfter: 22)
            layout.addText(Style.text("Signature: ________________________________     Date: ______________", size: 10.5))
        }
    }

    // MARK: - KakaoTalk backup check

    private func buildKakaoCheckSummary(_ c: KakaoVerification) {
        heading("Checked against the iPhone backup")
        let backupWhen = c.backupDate.map { stamp.string(from: $0) } ?? "unknown date"
        row("Backup", "Finder backup of \(c.backupDevice) (iOS \(c.iOSVersion)), made \(backupWhen). Checked \(stamp.string(from: c.checkedAt)).")
        row("Result", "\(c.matched) of \(c.checkable) messages in the export match a message in KakaoTalk's own database in the backup.")
        row("Detail", """
            Exact text: \(c.count(.exactText))
            Time, sender and text length: \(c.count(.lengthConsistent))
            Time and sender (photos, emoticons, files): \(c.count(.mediaMatched))
            Text differs: \(c.count(.textDiffers))
            Not found in backup: \(c.count(.notFound))
            In the backup but missing from the export: \(c.missingFromExport.count)
            """)
        if c.hourShift != 0 {
            row("Time zone", "The export's times line up with the backup when shifted by \(c.hourShift) hour(s), so the export was saved in a different time zone.")
        }
        row("Method", "KakaoTalk on iPhone stores each message's time, sender and type unencrypted, and encrypts the text of most messages. Each export line was matched to a message from the same sender at the same minute. Where the backup holds the text unencrypted, it was compared exactly. Where it is encrypted, the text length was compared, since the encryption reveals the length to within 16 bytes. A length match means the text was not shortened or lengthened by more than a few characters; it does not prove every word.")
        for f in c.files {
            let t = NSMutableAttributedString()
            t.add(f.name, size: 9.5, weight: .semibold)
            t.add("  \(Self.bytes(f.byteCount))", size: 9.5, color: Style.muted)
            t.add("\nSHA-256 ", size: 8.5, color: Style.muted)
            t.add(f.sha256, size: 8.5, mono: true)
            layout.addText(t, spacingAfter: 6)
        }
    }

    private func buildMissingAppendix(_ c: KakaoVerification) {
        layout.newPage()
        layout.addText(Style.text("Messages in the iPhone backup that are not in the export", size: 14, weight: .bold), spacingAfter: 4)
        layout.addText(Style.text("These \(c.missingFromExport.count) messages are in KakaoTalk's database for this conversation, within the export's time span, but no line of the export matched them. Text is shown only where the backup stores it unencrypted.", size: 9.5, color: Style.muted), spacingAfter: 8)
        for m in c.missingFromExport {
            let t = NSMutableAttributedString()
            t.add(stamp.string(from: m.date), size: 9, color: Style.muted)
            t.add("   \(m.sender)", size: 10, weight: .semibold)
            if let text = m.text, m.type == 1 || m.type == 26 {
                t.add("\n\(text)", size: 10.5)
            } else if m.type == 1 || m.type == 26 {
                t.add("\n[Text encrypted in the backup]", size: 9.5, color: Style.muted, italic: true)
            } else {
                t.add("\n[Non-text message, KakaoTalk type \(m.type)]", size: 9.5, color: Style.muted, italic: true)
            }
            layout.addText(t, keepTogether: 80, spacingAfter: 6)
        }
    }

    // MARK: - Transcript

    private func buildTranscript() {
        var lastDay: String?
        for (i, m) in content.selected.enumerated() {
            let day = dayFormat.string(from: m.date)
            if day != lastDay {
                layout.space(8)
                layout.addText(Style.text(day, size: 10, weight: .bold, color: Style.muted), keepTogether: 80)
                layout.addRule(spacing: 3)
                lastDay = day
            }
            addMessage(m, number: i + 1)
        }
        if content.selected.isEmpty {
            layout.addText(Style.text("No messages were selected.", size: 11, italic: true))
        }
        if let check = content.kakaoCheck, !check.missingFromExport.isEmpty {
            buildMissingAppendix(check)
        }
        layout.space(14)
        layout.addText(Style.text("End of \(options.exhibitLabel.isEmpty ? "transcript" : options.exhibitLabel). \(content.selected.count) messages.", size: 9.5, color: Style.muted, italic: true, alignment: .center))
    }

    private func addMessage(_ m: Message, number: Int) {
        let indent: CGFloat = 14
        let block = NSMutableAttributedString()
        block.add("#\(number)  ", size: 8.5, color: Style.muted, mono: true)
        block.add(stamp.string(from: m.date), size: 9, color: Style.muted)
        block.add("   \(name(for: m))", size: 10, weight: .semibold, color: m.isFromMe ? Style.me : Style.them)
        if !m.service.isEmpty { block.add("  \u{00B7} \(m.service)", size: 8.5, color: Style.muted) }

        if let reply = m.replyToID, let original = content.allMessagesByID[reply] {
            let snippet = (original.text ?? original.attachments.first?.displayName ?? "").prefix(90)
            block.add("\n\u{21B3} In reply to \(name(for: original)), \(stamp.string(from: original.date)): \u{201C}\(snippet)\u{201D}", size: 8.5, color: Style.muted, italic: true)
        }

        if let event = m.systemEvent {
            block.add("\n\(name(for: m)) \(event)", size: 10.5, color: Style.muted, italic: true)
        }
        if let unsent = m.unsentDate {
            block.add("\n[Unsent by the sender at \(stamp.string(from: unsent)). The content is no longer available.]", size: 10, color: Style.warn, italic: true)
        }
        if m.decodeFailed && m.text == nil {
            block.add("\n[This message's text is stored in a format SaveChat could not read.]", size: 10, color: Style.warn, italic: true)
        }
        if let text = m.text {
            block.add("\n\(text)", size: 11)
        }
        if let edited = m.editedDate {
            block.add("\n(Edited \(stamp.string(from: edited)))", size: 8.5, color: Style.muted, italic: true)
        }
        if let status = content.kakaoCheck?.statuses[m.id], status != .notChecked {
            let mark = status.isMatch ? "\u{2713}" : "\u{26A0}\u{FE0E}"
            block.add("\n\(mark) \(status.label)", size: 8, color: status.isMatch ? Style.verified : Style.warn)
        }
        layout.addText(block, keepTogether: 170, spacingAfter: 2)

        // Earlier versions of an edited message.
        if m.editHistory.count > 1 {
            let h = NSMutableAttributedString()
            h.add("Versions of this message:", size: 8.5, weight: .semibold, color: Style.muted)
            for v in m.editHistory {
                let when = v.date.map { stamp.string(from: $0) } ?? "unknown time"
                h.add("\n\(when): \u{201C}\(v.text)\u{201D}", size: 8.5, color: Style.muted)
            }
            layout.addText(h, indent: indent, spacingAfter: 3)
        }

        for a in m.attachments {
            addAttachment(a, indent: indent)
        }

        if !m.reactions.isEmpty {
            let r = NSMutableAttributedString()
            for (i, reaction) in m.reactions.enumerated() {
                if i > 0 { r.add("\n", size: 8.5) }
                let who = reaction.isFromMe ? ownerLabel : person(reaction.senderHandle)
                r.add("\(reaction.symbol)  \(reaction.label) by \(who), \(stamp.string(from: reaction.date))", size: 8.5, color: Style.muted)
            }
            layout.addText(r, indent: indent, spacingAfter: 3)
        }
        layout.space(7)
    }

    private func addAttachment(_ a: Attachment, indent: CGFloat) {
        let size = a.byteCount > 0 ? ", \(Self.bytes(a.byteCount))" : ""
        if a.isImage, a.exists, options.includeImages, let path = a.path, let img = Self.loadImage(path) {
            layout.addImage(img, maxWidth: 260, maxHeight: 300, indent: indent, spacingAfter: 2)
            layout.addText(Style.text("Photo: \(a.displayName)\(size)", size: 8, color: Style.muted), indent: indent, spacingAfter: 4)
        } else {
            let status = a.exists ? "" : " (not on this Mac)"
            let kind = a.mimeType.map { ", \($0)" } ?? ""
            layout.addText(Style.text("\u{1F4CE} Attachment: \(a.displayName)\(kind)\(size)\(status)", size: 9, color: a.exists ? Style.muted : Style.warn),
                           indent: indent, spacingAfter: 4)
        }
    }

    /// Loads a downscaled, correctly rotated copy of a photo (HEIC, JPEG, PNG, GIF).
    static func loadImage(_ path: String) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1400,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }

    // MARK: - Output

    private func write(to url: URL) throws {
        var box = CGRect(origin: .zero, size: PageLayout.pageSize)
        let info: [CFString: Any] = [
            kCGPDFContextTitle: options.exhibitLabel.isEmpty ? "Messages: \(content.title)" : "\(options.exhibitLabel): \(content.title)",
            kCGPDFContextCreator: content.extraction.appVersion,
        ]
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, info as CFDictionary) else {
            throw SQLiteError(message: "Could not create a PDF at \(url.path)")
        }
        let total = layout.pages.count
        for i in 0..<total {
            ctx.beginPDFPage(nil)
            drawChrome(page: i, of: total, in: ctx)
            layout.draw(page: i, in: ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    /// Header (case caption, exhibit label) and footer (page X of Y, Bates number) on every page.
    private func drawChrome(page: Int, of total: Int, in ctx: CGContext) {
        let left = layout.marginLeft
        let right = PageLayout.pageSize.width - layout.marginRight
        let gray = CGColor(gray: 0.7, alpha: 1)

        if !options.caseCaption.isEmpty {
            PageLayout.drawLine(Style.text(options.caseCaption, size: 8.5, color: Style.muted), in: ctx, x: left, baseline: 44)
        }
        if options.exhibitLabel.isEmpty {
            PageLayout.drawLine(Style.text("Messages: \(content.title)", size: 8.5, color: Style.muted), in: ctx, x: right, baseline: 44, alignRight: true)
        } else {
            PageLayout.drawLine(Style.text(options.exhibitLabel, size: 10, weight: .bold), in: ctx, x: right, baseline: 44, alignRight: true)
        }
        ctx.setStrokeColor(gray)
        ctx.setLineWidth(0.5)
        ctx.move(to: CGPoint(x: left, y: PageLayout.pageSize.height - 52))
        ctx.addLine(to: CGPoint(x: right, y: PageLayout.pageSize.height - 52))
        ctx.move(to: CGPoint(x: left, y: 52))
        ctx.addLine(to: CGPoint(x: right, y: 52))
        ctx.strokePath()

        let footerBaseline = PageLayout.pageSize.height - 38
        PageLayout.drawLine(Style.text(content.extraction.appVersion, size: 8, color: Style.muted), in: ctx, x: left, baseline: footerBaseline)
        PageLayout.drawLine(Style.text("Page \(page + 1) of \(total)", size: 9), in: ctx, x: PageLayout.pageSize.width / 2, baseline: footerBaseline, center: true)
        if !options.batesPrefix.isEmpty {
            let n = options.batesPrefix + String(format: "%06d", options.batesStart + page)
            PageLayout.drawLine(Style.text(n, size: 9, weight: .semibold, mono: true), in: ctx, x: right, baseline: footerBaseline, alignRight: true)
        }
    }
}
