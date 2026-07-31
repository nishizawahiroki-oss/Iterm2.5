//
//  iTermDownloadProgressIndicator.swift
//  iTerm2SharedARC
//
//  Created by Claude on 8/1/26.
//

import AppKit

// A small chip that floats over the terminal content in the top-right corner
// while a file is downloading. It shows the file name, a progress bar, and a
// detail line with percent complete, transfer rate, and time remaining.
//
// This is the determinate sibling of iTermUploadIndicator. It is a view rather
// than something drawn by iTermIndicatorsHelper because that helper can only
// composite NSImages (it has a separate Metal path in iTermIndicatorRenderer),
// whereas a SessionView subview renders identically under both the legacy and
// Metal renderers.
//
// Manual frames only: SessionView and its overlays do not use auto layout.
@objc(iTermDownloadProgressIndicator)
class iTermDownloadProgressIndicator: NSView {
    private let filenameLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let bar = iTermDownloadProgressBar()

    // Names of the transfers that are still running, in the order they were
    // first seen. TransferrableFile has no identifier we can rely on here, so
    // the file name is the key; two simultaneous downloads of the same name
    // therefore count as one, which is an acceptable simplification.
    private var activeNames = [String]()

    private static let horizontalPadding = CGFloat(10)
    private static let verticalPadding = CGFloat(6)
    private static let columnSpacing = CGFloat(8)
    private static let rowSpacing = CGFloat(5)
    private static let barHeight = CGFloat(4)
    private static let minimumContentWidth = CGFloat(160)
    private static let maximumContentWidth = CGFloat(280)

    // Invoked when our size changes so the owner can re-anchor us. SessionView
    // sets this to re-run its frame math; a closure keeps this view from
    // needing to know about SessionView at all.
    @objc var layoutDidInvalidate: (() -> Void)?

    // False once every transfer we have been told about has finished. The owner
    // uses this to decide when to animate the chip away.
    @objc var hasActiveTransfers: Bool {
        return !activeNames.isEmpty
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)

        wantsLayer = true
        layer?.cornerRadius = 8
        layer?.borderWidth = 1

        configure(label: filenameLabel, size: 12, alignment: .left)
        filenameLabel.lineBreakMode = .byTruncatingMiddle

        configure(label: countLabel, size: 10, alignment: .center)
        countLabel.textColor = NSColor.secondaryLabelColor
        countLabel.isHidden = true

        configure(label: detailLabel, size: 11, alignment: .right)
        detailLabel.textColor = NSColor.secondaryLabelColor
        // The rate and ETA change every tick. A monospaced-digit font keeps the
        // numbers from jittering as their glyphs change width.
        detailLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)

        addSubview(bar)
        addSubview(filenameLabel)
        addSubview(countLabel)
        addSubview(detailLabel)

        layoutSubviews()
    }

    required init?(coder: NSCoder) {
        it_fatalError("init(coder:) has not been implemented")
    }

    private func configure(label: NSTextField, size: CGFloat, alignment: NSTextAlignment) {
        label.font = NSFont.systemFont(ofSize: size)
        label.textColor = NSColor.labelColor
        label.alignment = alignment
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
    }

    // MARK: - Appearance

    override var wantsUpdateLayer: Bool {
        return true
    }

    override func updateLayer() {
        // NSAppearance.current is our effective appearance here, so these
        // resolve correctly in both light and dark mode.
        guard let layer = layer else {
            return
        }
        layer.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.95).cgColor
        layer.borderColor = NSColor.separatorColor.cgColor
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        bar.needsDisplay = true
    }

    // MARK: - Content

    @objc(updateWithSnapshot:)
    func update(with snapshot: iTermDownloadProgressSnapshot) {
        DLog("Update download progress indicator with \(snapshot)")
        if snapshot.isTerminal {
            activeNames.removeAll { $0 == snapshot.name }
        } else if !activeNames.contains(snapshot.name) {
            activeNames.append(snapshot.name)
        }

        filenameLabel.stringValue = snapshot.name

        let others = activeNames.filter { $0 != snapshot.name }.count
        if others > 0 {
            countLabel.stringValue = "+\(others)"
            countLabel.isHidden = false
        } else {
            countLabel.stringValue = ""
            countLabel.isHidden = true
        }

        detailLabel.stringValue = detailString(for: snapshot)
        detailLabel.textColor = (snapshot.parsedState == .error) ? NSColor.systemRed : NSColor.secondaryLabelColor

        switch snapshot.parsedState {
        case .starting, .running:
            bar.isIndeterminate = snapshot.isIndeterminate
            bar.fraction = Double(snapshot.percent) / 100.0
            bar.isError = false
        case .done:
            bar.isIndeterminate = false
            bar.fraction = 1
            bar.isError = false
        case .error:
            bar.isIndeterminate = false
            bar.isError = true
        }

        layoutSubviews()
        layoutDidInvalidate?()
    }

    private func detailString(for snapshot: iTermDownloadProgressSnapshot) -> String {
        switch snapshot.parsedState {
        case .error:
            if let message = snapshot.errorMessage, !message.isEmpty {
                return message
            }
            return "Failed"
        case .done:
            return "Done"
        case .starting, .running:
            var parts = [String]()
            if !snapshot.isIndeterminate {
                parts.append("\(snapshot.percent)%")
            }
            if !snapshot.speed.isEmpty {
                parts.append(snapshot.speed)
            }
            if !snapshot.eta.isEmpty {
                parts.append(snapshot.eta)
            }
            if parts.isEmpty {
                return "Starting…"
            }
            // U+00B7 middle dot with hair spaces around it.
            return parts.joined(separator: " · ")
        }
    }

    // MARK: - Layout

    private func layoutSubviews() {
        filenameLabel.sizeToFit()
        countLabel.sizeToFit()
        detailLabel.sizeToFit()

        let detailWidth = ceil(detailLabel.frame.width)
        let countWidth: CGFloat = countLabel.isHidden ? 0 : ceil(countLabel.frame.width) + Self.columnSpacing
        let naturalContentWidth = ceil(filenameLabel.frame.width) + countWidth + Self.columnSpacing + detailWidth
        let contentWidth = min(max(naturalContentWidth, Self.minimumContentWidth), Self.maximumContentWidth)
        let filenameWidth = max(0, contentWidth - countWidth - Self.columnSpacing - detailWidth)
        let labelHeight = ceil(max(filenameLabel.frame.height,
                                   max(countLabel.frame.height, detailLabel.frame.height)))

        let totalWidth = contentWidth + Self.horizontalPadding * 2
        let totalHeight = Self.verticalPadding * 2 + labelHeight + Self.rowSpacing + Self.barHeight

        // Keep our top-right corner where it is while the width changes so the
        // chip doesn’t visibly drift when the detail text grows or shrinks.
        // SessionView re-anchors us afterwards through layoutDidInvalidate.
        let right = frame.maxX
        let top = frame.maxY
        frame = NSRect(x: right - totalWidth,
                       y: top - totalHeight,
                       width: totalWidth,
                       height: totalHeight)

        // Not flipped: y grows upward, so the bar (the lower row) is at the
        // bottom inset and the labels sit above it.
        bar.frame = NSRect(x: Self.horizontalPadding,
                           y: Self.verticalPadding,
                           width: contentWidth,
                           height: Self.barHeight)
        let labelY = Self.verticalPadding + Self.barHeight + Self.rowSpacing
        filenameLabel.frame = NSRect(x: Self.horizontalPadding,
                                     y: labelY,
                                     width: filenameWidth,
                                     height: labelHeight)
        if !countLabel.isHidden {
            countLabel.frame = NSRect(x: Self.horizontalPadding + filenameWidth + Self.columnSpacing,
                                      y: labelY,
                                      width: max(0, countWidth - Self.columnSpacing),
                                      height: labelHeight)
        }
        detailLabel.frame = NSRect(x: Self.horizontalPadding + contentWidth - detailWidth,
                                   y: labelY,
                                   width: detailWidth,
                                   height: labelHeight)
    }

    // MARK: - Animation

    // Slides the chip in from the right edge. The caller is responsible for
    // having inserted us into the hierarchy first: SessionView’s -addSubview:
    // is NS_UNAVAILABLE precisely so overlays go in below the find bar, so it
    // adds us with -addSubviewBelowFindView: and then calls this. The frame we
    // have on entry is treated as the destination.
    @objc(animateIn:)
    func animateIn(in superview: NSView) {
        guard self.superview === superview else {
            DLog("animateIn(in:) called with \(superview) but our superview is \(String(describing: self.superview))")
            return
        }
        let destination = frame
        var start = destination
        start.origin.x = superview.bounds.maxX
        frame = start
        alphaValue = 0

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().frame = destination
            self.animator().alphaValue = 1
        }
    }

    @objc func animateOut(completion: @escaping () -> Void) {
        let offscreenX = superview?.bounds.maxX ?? frame.maxX
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            var destination = self.frame
            destination.origin.x = offscreenX
            self.animator().frame = destination
            self.animator().alphaValue = 0
        } completionHandler: {
            self.removeFromSuperview()
            completion()
        }
    }
}

// A rounded progress bar that can also show an indeterminate sweep.
//
// iTermProgressIndicator would have been the obvious thing to reuse, but it is
// compiled into iTerm2Shared, which depends on iTerm2SharedARC — where this
// file and SessionView live. Using it here would invert that dependency, so the
// few lines of drawing are duplicated instead.
private class iTermDownloadProgressBar: NSView {
    var fraction: Double = 0 {
        didSet {
            if fraction != oldValue {
                needsDisplay = true
            }
        }
    }

    var isError = false {
        didSet {
            if isError != oldValue {
                needsDisplay = true
            }
        }
    }

    var isIndeterminate = false {
        didSet {
            if isIndeterminate != oldValue {
                needsDisplay = true
                updateAnimation()
            }
        }
    }

    // 0...1, position of the sweeping segment when indeterminate.
    private var phase = CGFloat(0)
    private var timer: Timer?

    override var isOpaque: Bool {
        return false
    }

    deinit {
        timer?.invalidate()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAnimation()
    }

    private func updateAnimation() {
        let shouldAnimate = isIndeterminate && window != nil
        if shouldAnimate {
            guard timer == nil else {
                return
            }
            let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                guard let self = self else {
                    return
                }
                self.phase += 1.0 / 45.0
                if self.phase > 1 {
                    self.phase -= 1
                }
                self.needsDisplay = true
            }
            // Common mode so the sweep keeps moving while a menu is up or the
            // window is being resized.
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        let track = NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius)
        NSColor.separatorColor.setFill()
        track.fill()

        NSGraphicsContext.saveGraphicsState()
        track.setClip()
        if isError {
            NSColor.systemRed.setFill()
            bounds.fill()
        } else if isIndeterminate {
            NSColor.controlAccentColor.setFill()
            let segmentWidth = max(16, bounds.width * 0.3)
            let travel = bounds.width + segmentWidth
            let x = phase * travel - segmentWidth
            NSRect(x: x, y: 0, width: segmentWidth, height: bounds.height).fill()
        } else {
            NSColor.controlAccentColor.setFill()
            let clamped = min(1.0, max(0.0, fraction))
            NSRect(x: 0, y: 0, width: bounds.width * CGFloat(clamped), height: bounds.height).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}
