import UIKit

/// Draws a pre-rendered attributed string with the SAME string-drawing
/// engine (and wrap width) used to measure it off-main, so text never
/// truncates or reflows differently from the precomputed layout.
///
/// Its backing store is the size of its bounds, so a view is never given
/// more than one segment of a tall body (see `TextChunker`).
final class AttributedTextView: UIView {
    var attributedText: NSAttributedString? {
        didSet {
            guard attributedText !== oldValue else { return }
            // A re-render with identical content (e.g. earlier segments of a
            // streaming reply) must not redraw.
            if let new = attributedText, let old = oldValue, new.isEqual(to: old) { return }
            setNeedsDisplay()
        }
    }

    var drawWidth: CGFloat = 0 {
        didSet {
            if drawWidth != oldValue { setNeedsDisplay() }
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        backgroundColor = .clear
        contentMode = .redraw
        isUserInteractionEnabled = false
        isAccessibilityElement = true
        accessibilityTraits = .staticText
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ rect: CGRect) {
        guard let attributedText, attributedText.length > 0 else { return }
        let width = drawWidth > 0 ? drawWidth : bounds.width
        attributedText.draw(with: CGRect(x: 0, y: 0, width: width, height: bounds.height + 64),
                            options: [.usesLineFragmentOrigin, .usesFontLeading],
                            context: nil)
    }
}

/// Small controls get a 44pt minimum hit target (HIG) without changing
/// their visual size.
final class HitExpandedButton: UIButton {
    /// Explicit hit outsets (positive = larger). nil = expand symmetrically
    /// to 44×44. Used when two small buttons sit side by side so their
    /// expanded areas never overlap (the one on top would steal taps).
    var hitOutsets: UIEdgeInsets?

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
        if let o = hitOutsets {
            return bounds.inset(by: UIEdgeInsets(top: -o.top, left: -o.left,
                                                 bottom: -o.bottom, right: -o.right)).contains(point)
        }
        let dx = max(0, (44 - bounds.width) / 2)
        let dy = max(0, (44 - bounds.height) / 2)
        return bounds.insetBy(dx: -dx, dy: -dy).contains(point)
    }
}

/// One transcript row. Plain UIKit, manual frames from the precomputed
/// `RowLayout`; no gestures besides real buttons (the context menu is
/// provided by the table delegate), so scrolling always starts instantly.
///
/// Tall bodies (`layout.chunks` non-empty) are drawn by a small pool of
/// segment views materialized only near the visible viewport — memory stays
/// bounded however tall the row is (an expanded 5,000-line paste).
final class TranscriptCell: UITableViewCell {
    static let reuseId = "TranscriptCell"
    /// Segments within this distance of the viewport keep their content.
    static let segmentMargin: CGFloat = 400

    private let bubble = UIView()
    private let textView = AttributedTextView()
    /// Accessibility element covering a segmented body (plain view: no
    /// drawing, no backing store).
    private let segmentedAccessibility = UIView()
    private let headerIcon = UIImageView()
    private let headerLabel = UILabel()
    private let actionButton = HitExpandedButton(type: .system)
    private let steerButton = HitExpandedButton(type: .system)
    private let footerButton = HitExpandedButton(type: .system)

    private var layout = RowLayout()
    private(set) var kind: TranscriptItem.Kind = .assistant
    private var bubbleColor: UIColor = .clear
    private var bubbleCorner: CGFloat = 0
    private var fullBody: NSAttributedString?
    private var segments: [NSAttributedString] = []
    private var activeSegmentViews: [Int: AttributedTextView] = [:]
    private var freeSegmentViews: [AttributedTextView] = []

    // MARK: Image attachments
    /// One image view per visible thumbnail (created on demand, reused).
    private var imageViews: [UIImageView] = []
    /// Image metadata for the current row (user rows only).
    private var imageRefs: [MessageImageRef] = []
    /// entryId of the current row's images (nil = none / not fetchable).
    private var imageEntryId: String?
    /// Shared loader (set per configure); nil → skip image loading.
    private weak var imageLoader: MessageImageLoader?
    /// Token bumped on every configure/reuse; an async thumbnail load checks
    /// it before assigning, so a recycled cell never shows another row's image.
    private var imageToken = 0

    var onAction: (() -> Void)?
    var onSteer: (() -> Void)?
    /// Tapped an attached image: (entryId, image index).
    var onImageTap: ((String, Int) -> Void)?
    var onToggleExpand: (() -> Void)?

    /// Row body is drawn as stacked segments.
    var isSegmented: Bool { !segments.isEmpty }

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        backgroundColor = .clear
        contentView.backgroundColor = .clear
        selectionStyle = .none
        // Inverted transcript: the table is flipped, each row flips back.
        contentView.transform = CGAffineTransform(scaleX: 1, y: -1)

        bubble.isUserInteractionEnabled = false
        bubble.layer.cornerCurve = .continuous
        contentView.addSubview(bubble)
        contentView.addSubview(textView)

        segmentedAccessibility.isUserInteractionEnabled = false
        segmentedAccessibility.isAccessibilityElement = true
        segmentedAccessibility.accessibilityTraits = .staticText
        segmentedAccessibility.isHidden = true
        contentView.addSubview(segmentedAccessibility)

        headerIcon.contentMode = .scaleAspectFit
        headerIcon.isAccessibilityElement = false
        headerLabel.isAccessibilityElement = false
        contentView.addSubview(headerIcon)
        contentView.addSubview(headerLabel)

        // Both chip buttons share one symbol config + the circle-filled style so
        // they read as a uniform pair (same optical size, baseline, shape).
        let chipSymbol = UIImage.SymbolConfiguration(pointSize: TranscriptMetrics.headerButton,
                                                     weight: .regular, scale: .medium)
        actionButton.setImage(UIImage(systemName: "xmark.circle.fill", withConfiguration: chipSymbol), for: .normal)
        actionButton.contentMode = .center
        actionButton.imageView?.contentMode = .scaleAspectFit
        actionButton.addTarget(self, action: #selector(actionTapped), for: .touchUpInside)
        contentView.addSubview(actionButton)

        steerButton.setImage(UIImage(systemName: "bolt.circle.fill", withConfiguration: chipSymbol), for: .normal)
        steerButton.contentMode = .center
        steerButton.imageView?.contentMode = .scaleAspectFit
        steerButton.addTarget(self, action: #selector(steerTapped), for: .touchUpInside)
        contentView.addSubview(steerButton)

        footerButton.contentHorizontalAlignment = .leading
        footerButton.addTarget(self, action: #selector(footerTapped), for: .touchUpInside)
        contentView.addSubview(footerButton)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onAction = nil
        onSteer = nil
        onImageTap = nil
        onToggleExpand = nil
        // Free segment backing stores right away (the next row may be short).
        recycleAllSegments()
        // Invalidate any in-flight thumbnail loads and clear the images.
        imageToken &+= 1
        imageRefs = []
        imageEntryId = nil
        imageLoader = nil
        for view in imageViews {
            view.image = nil
            view.isHidden = true
        }
    }

    func configure(item: TranscriptItem, render: RowRender, style: TranscriptStyle, expanded: Bool,
                   imageLoader: MessageImageLoader? = nil) {
        kind = item.kind
        layout = render.layout
        fullBody = render.body
        segments = render.layout.chunks.count == render.segments.count ? render.segments : []

        let accessibilityText: String
        switch item.kind {
        case .user:
            bubbleColor = style.userBubble
            bubbleCorner = TranscriptMetrics.userCorner
            accessibilityText = "You: " + item.text
        case .assistant:
            bubbleColor = .clear
            bubbleCorner = 0
            accessibilityText = "Assistant: " + item.text
        case .error:
            bubbleColor = style.errorBackground
            bubbleCorner = TranscriptMetrics.errorCorner
            accessibilityText = "Error: " + item.text
        case .queued:
            bubbleColor = style.chipBackground
            bubbleCorner = TranscriptMetrics.userCorner
            accessibilityText = "Queued message, \(item.statusText ?? "queued"): " + item.text
        case .offline:
            bubbleColor = style.offlineBackground
            bubbleCorner = TranscriptMetrics.userCorner
            accessibilityText = "Unsent message, waiting for connection: " + item.text
        case .qa:
            bubbleColor = style.secondaryBackground
            bubbleCorner = TranscriptMetrics.errorCorner
            accessibilityText = item.qa?.cancelled == true
                ? "Question declined"
                : "Question answered. " + item.text
        case .thinking:
            bubbleColor = .clear
            bubbleCorner = 0
            accessibilityText = "Thinking. " + item.text
        case .toolCall:
            bubbleColor = .clear
            bubbleCorner = 0
            accessibilityText = "Tool call \(item.toolName ?? "tool"). " + item.text
        case .question:
            // Hosted by `QuestionCell`; never configured here.
            bubbleColor = .clear
            bubbleCorner = 0
            accessibilityText = "Agent question. " + item.text
        }
        bubble.backgroundColor = bubbleColor
        bubble.layer.cornerRadius = bubbleCorner
        bubble.isHidden = render.layout.bubble == .zero

        if segments.isEmpty {
            recycleAllSegments()
            textView.isHidden = false
            textView.attributedText = render.body
            textView.drawWidth = render.layout.drawWidth
            textView.accessibilityLabel = accessibilityText
            segmentedAccessibility.isHidden = true
        } else {
            textView.isHidden = true
            textView.attributedText = nil
            segmentedAccessibility.isHidden = false
            segmentedAccessibility.accessibilityLabel = accessibilityText
            // Re-point already materialized segments at the new slices
            // (identical slices don't redraw); `layoutSubviews` fixes the set.
            for (index, view) in activeSegmentViews {
                if index < segments.count {
                    view.attributedText = segments[index]
                    view.drawWidth = layout.drawWidth
                } else {
                    activeSegmentViews[index] = nil
                    recycle(view)
                }
            }
        }

        let isChip = item.kind == .queued || item.kind == .offline
        let hasHeader = isChip || item.kind == .qa
        // Chips carry no status icon — the bubble colour already signals pending
        // (amber) vs offline; only the action buttons remain. Q&A keeps its icon.
        headerIcon.isHidden = !hasHeader || isChip
        // Chips show only the action buttons; the status text label is
        // dropped (Q&A rows still use the label).
        headerLabel.isHidden = !hasHeader || isChip
        actionButton.isHidden = !(isChip && item.cancellable)
        steerButton.isHidden = !(item.kind == .queued && item.canSteer)
        if isChip {
            let tint = item.kind == .queued ? style.chipTint : style.secondaryText
            // Match the action-button symbol config so the status icon and the ✕
            // read as one uniform, aligned pair.
            let cfg = UIImage.SymbolConfiguration(pointSize: TranscriptMetrics.headerButton,
                                                  weight: .regular, scale: .medium)
            headerIcon.image = UIImage(systemName: item.kind == .queued ? "clock.arrow.circlepath" : "wifi.slash",
                                       withConfiguration: cfg)
            headerIcon.tintColor = tint
            headerLabel.text = nil
            actionButton.tintColor = style.secondaryText
            actionButton.accessibilityLabel = item.kind == .queued
                ? "Cancel pending message" : "Discard unsent message"
            steerButton.tintColor = style.accent
            steerButton.accessibilityLabel = "Send now"
            steerButton.accessibilityHint = "Interrupts the agent and sends this message immediately"
        } else if item.kind == .qa {
            let tint = item.qa?.cancelled == true ? style.secondaryText : style.accent
            headerIcon.image = UIImage(systemName: "questionmark.circle")
            headerIcon.tintColor = tint
            headerLabel.text = item.statusText
            headerLabel.font = style.headerFont
            headerLabel.textColor = tint
        }

        if let title = render.footerTitle {
            footerButton.isHidden = false
            let image = UIImage(systemName: expanded ? "chevron.up" : "chevron.down",
                                withConfiguration: UIImage.SymbolConfiguration(font: style.footerFont))
            footerButton.setImage(image, for: .normal)
            footerButton.setTitle(" " + title, for: .normal)
            footerButton.titleLabel?.font = style.footerFont
            footerButton.tintColor = style.secondaryText
            footerButton.accessibilityLabel = title
        } else {
            footerButton.isHidden = true
        }

        configureImages(item: item, style: style, loader: imageLoader)
        setNeedsLayout()
    }

    // MARK: Image attachments

    private func configureImages(item: TranscriptItem, style: TranscriptStyle,
                                 loader: MessageImageLoader?) {
        // New content: invalidate any in-flight loads from the previous row.
        imageToken &+= 1
        let count = min(item.images.count, layout.imageThumbs.count)
        // Only user rows with a fetchable entryId carry images (the layout
        // already dropped the rest), but guard defensively.
        if item.kind == .user, let entryId = item.entryId, count > 0, let loader {
            imageRefs = Array(item.images.prefix(count))
            imageEntryId = entryId
            imageLoader = loader
        } else {
            imageRefs = []
            imageEntryId = nil
            imageLoader = nil
        }

        // Grow the pool to the number of thumbnails; hide the surplus.
        while imageViews.count < imageRefs.count {
            let view = UIImageView()
            view.contentMode = .scaleAspectFit
            view.clipsToBounds = true
            view.layer.cornerRadius = TranscriptMetrics.imageThumbCorner
            view.layer.cornerCurve = .continuous
            view.isAccessibilityElement = true
            view.accessibilityTraits = [.image, .button]
            view.accessibilityLabel = "Attached image"
            view.isUserInteractionEnabled = true
            view.tag = imageViews.count // index among this row's images
            view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(imageTapped(_:))))
            contentView.addSubview(view)
            imageViews.append(view)
        }
        for (i, view) in imageViews.enumerated() {
            if i < imageRefs.count {
                view.isHidden = false
                // Placeholder until the bytes load.
                view.image = nil
                view.backgroundColor = style.secondaryBackground
            } else {
                view.isHidden = true
                view.image = nil
            }
        }

        loadThumbnails()
    }

    private func loadThumbnails() {
        guard let loader = imageLoader, let entryId = imageEntryId else { return }
        let token = imageToken
        for (i, ref) in imageRefs.enumerated() {
            guard i < imageViews.count else { break }
            let view = imageViews[i]
            // Fast path: already cached → assign synchronously, no flicker.
            if let cached = loader.cachedImage(entryId: entryId, index: ref.index) {
                view.image = cached
                view.backgroundColor = .clear
                continue
            }
            let index = ref.index
            Task { @MainActor [weak self, weak loader, weak view] in
                guard let loader else { return }
                let image = await loader.image(entryId: entryId, index: index)
                guard let self, let view, let image else { return }
                // Reuse guard: the cell must still be showing THIS row's image.
                guard self.imageToken == token, self.imageEntryId == entryId else { return }
                view.image = image
                view.backgroundColor = .clear
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let l = layout
        bubble.frame = l.bubble
        // Hidden draw views get a zero frame: no backing store at all.
        textView.frame = textView.isHidden ? .zero : l.text
        segmentedAccessibility.frame = segmentedAccessibility.isHidden ? .zero : l.text
        // Lay out the header whenever it has any content (icon, buttons or the
        // Q&A label) — not just when the icon is shown, else a chip whose icon
        // is hidden would never position its ✕ / send-now buttons.
        if !headerIcon.isHidden || !actionButton.isHidden || !steerButton.isHidden || !headerLabel.isHidden {
            let h = l.header
            let m = TranscriptMetrics.self
            if !headerIcon.isHidden {
                // Size the status icon like the action buttons so the chip's icon
                // and ✕ line up as a uniform pair; QA rows keep the smaller icon.
                let iconSize = kind == .qa ? m.headerIcon : m.headerButton
                headerIcon.frame = CGRect(x: h.minX, y: h.midY - iconSize / 2,
                                          width: iconSize, height: iconSize)
            }
            // Right-align the action buttons (✕ at the far edge, then "send
            // now" to its left); the label fills the gap up to the leftmost one.
            var rightEdge = h.maxX
            if !actionButton.isHidden {
                actionButton.frame = CGRect(x: rightEdge - m.headerButton, y: h.midY - m.headerButton / 2,
                                            width: m.headerButton, height: m.headerButton)
                rightEdge = actionButton.frame.minX - 5
            }
            if !steerButton.isHidden {
                steerButton.frame = CGRect(x: rightEdge - m.headerButton, y: h.midY - m.headerButton / 2,
                                           width: m.headerButton, height: m.headerButton)
                rightEdge = steerButton.frame.minX - 5
            }
            // Side by side, the 44pt targets would overlap by ~17pt and the
            // send-now button (above ✕ in z-order) would capture taps on the
            // left part of ✕ — interrupting the agent instead of cancelling.
            // Split the 5pt gap between them instead.
            let pair = !actionButton.isHidden && !steerButton.isHidden
            let v = max(0, (44 - m.headerButton) / 2)
            actionButton.hitOutsets = pair ? UIEdgeInsets(top: v, left: 2.5, bottom: v, right: v) : nil
            steerButton.hitOutsets = pair ? UIEdgeInsets(top: v, left: v, bottom: v, right: 2.5) : nil
            let labelX = headerIcon.isHidden ? h.minX : headerIcon.frame.maxX + 5
            headerLabel.frame = CGRect(x: labelX, y: h.minY,
                                       width: max(0, rightEdge - labelX), height: h.height)
        }
        if !footerButton.isHidden {
            footerButton.frame = l.footer
        }
        for (i, view) in imageViews.enumerated() where !view.isHidden {
            if i < l.imageThumbs.count {
                view.frame = l.imageThumbs[i]
            } else {
                view.isHidden = true
            }
        }
        updateVisibleSegments()
    }

    // MARK: Segments (tall bodies)

    /// Materialize the segments near the table's viewport, release the rest.
    /// Called on layout and by the table on scroll / willDisplay.
    func updateVisibleSegments() {
        let chunks = layout.chunks
        guard !segments.isEmpty, chunks.count == segments.count else {
            recycleAllSegments()
            return
        }
        // Not in a table yet: keep what we have until the next layout pass.
        guard let scrollView = enclosingScrollView() else { return }
        // Both the table and contentView are flipped; `convert` applies both.
        let visible = contentView.convert(scrollView.bounds, from: scrollView)
        let minY = visible.minY - Self.segmentMargin
        let maxY = visible.maxY + Self.segmentMargin
        var wanted: [Int] = []
        for (index, chunk) in chunks.enumerated() where chunk.frame.maxY >= minY && chunk.frame.minY <= maxY {
            wanted.append(index)
        }
        let wantedSet = Set(wanted)
        for (index, view) in activeSegmentViews where !wantedSet.contains(index) {
            activeSegmentViews[index] = nil
            recycle(view)
        }
        for index in wanted {
            let view = activeSegmentViews[index] ?? dequeueSegmentView()
            activeSegmentViews[index] = view
            if view.frame != chunks[index].frame { view.frame = chunks[index].frame }
            view.drawWidth = layout.drawWidth
            view.attributedText = segments[index]
            view.isHidden = false
        }
    }

    private func enclosingScrollView() -> UIScrollView? {
        var view = superview
        while let current = view {
            if let scrollView = current as? UIScrollView { return scrollView }
            view = current.superview
        }
        return nil
    }

    private func dequeueSegmentView() -> AttributedTextView {
        if let view = freeSegmentViews.popLast() { return view }
        let view = AttributedTextView()
        view.isAccessibilityElement = false
        contentView.insertSubview(view, aboveSubview: textView)
        return view
    }

    private func recycle(_ view: AttributedTextView) {
        view.attributedText = nil
        view.isHidden = true
        view.frame = .zero
        view.layer.contents = nil
        freeSegmentViews.append(view)
    }

    private func recycleAllSegments() {
        guard !activeSegmentViews.isEmpty else { return }
        for view in activeSegmentViews.values { recycle(view) }
        activeSegmentViews.removeAll()
    }

    // MARK: Context-menu preview

    /// Frame (contentView coordinates) used for the context-menu preview —
    /// capped to the first `previewMaxTextHeight` of the body.
    var previewFrame: CGRect {
        var frame = layout.bubble != .zero ? layout.bubble : layout.text.insetBy(dx: -6, dy: -4)
        let excess = layout.text.height - TranscriptMetrics.previewMaxTextHeight
        if excess > 0 { frame.size.height -= excess }
        return frame
    }

    /// A fresh, UN-transformed copy of the row's bubble for the context-menu
    /// preview (snapshots of the flipped contentView would render upside
    /// down). Never taller than `previewFrame`, whatever the row height.
    func makePreviewView() -> UIView {
        let frame = previewFrame
        let container = UIView(frame: CGRect(origin: .zero, size: frame.size))
        container.backgroundColor = bubbleColor == .clear ? (superview?.backgroundColor ?? .systemBackground) : bubbleColor
        container.layer.cornerRadius = max(bubbleCorner, 10)
        container.layer.cornerCurve = .continuous
        container.clipsToBounds = true
        let copy = AttributedTextView(frame: CGRect(x: layout.text.minX - frame.minX,
                                                    y: layout.text.minY - frame.minY,
                                                    width: layout.text.width,
                                                    height: min(layout.text.height, TranscriptMetrics.previewMaxTextHeight)))
        copy.drawWidth = layout.drawWidth
        copy.attributedText = segments.first ?? fullBody
        container.addSubview(copy)
        if kind == .qa, !headerIcon.isHidden {
            let icon = UIImageView(image: headerIcon.image)
            icon.tintColor = headerIcon.tintColor
            icon.contentMode = .scaleAspectFit
            icon.frame = headerIcon.frame.offsetBy(dx: -frame.minX, dy: -frame.minY)
            let label = UILabel(frame: headerLabel.frame.offsetBy(dx: -frame.minX, dy: -frame.minY))
            label.text = headerLabel.text
            label.font = headerLabel.font
            label.textColor = headerLabel.textColor
            container.addSubview(icon)
            container.addSubview(label)
        }
        return container
    }

    var previewCornerRadius: CGFloat { max(bubbleCorner, 10) }

    @objc private func actionTapped() { onAction?() }
    @objc private func steerTapped() { onSteer?() }
    @objc private func imageTapped(_ g: UITapGestureRecognizer) {
        guard let entryId = imageEntryId, let idx = g.view?.tag, idx < imageRefs.count else { return }
        onImageTap?(entryId, imageRefs[idx].index)
    }
    @objc private func footerTapped() { onToggleExpand?() }
}
