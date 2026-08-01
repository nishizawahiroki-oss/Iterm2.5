//
//  iTermActivePaneBorderView.swift
//  iTerm2SharedARC
//
//  Created by George Nachman on 2/8/26.
//

import Foundation
import AppKit

@objc(iTermActivePaneBorderView)
class iTermActivePaneBorderView: NSView {
    private let shapeLayer = CAShapeLayer()

    @objc var borderColor: NSColor = .systemBlue {
        didSet {
            updateBorder()
        }
    }

    @objc var borderWidth: CGFloat = 2.0 {
        didSet {
            updateBorder()
            updatePath()
        }
    }

    // Radius of the glow drawn around the stroke, in points. Zero draws a plain
    // stroke, which is the stock appearance.
    //
    // The glow is a layer shadow tinted with the border color, so it spreads
    // both inward and outward from the stroke. The outward half is clipped
    // wherever the pane meets the window edge, so the path is inset by the
    // glow radius to keep the whole halo inside the pane. That costs a few
    // points of inset in exchange for the glow reading evenly on all four
    // sides instead of being cut off at the window frame.
    @objc var glowRadius: CGFloat = 0.0 {
        didSet {
            updateBorder()
            updatePath()
        }
    }

    private var topLeftRadius: CGFloat = 0
    private var topRightRadius: CGFloat = 0
    private var bottomLeftRadius: CGFloat = 0
    private var bottomRightRadius: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        wantsLayer = true
        layer?.addSublayer(shapeLayer)
        shapeLayer.fillColor = nil
        shapeLayer.lineWidth = borderWidth
        updateBorder()
    }

    override func layout() {
        super.layout()
        shapeLayer.frame = bounds
        updatePath()
    }

    @objc func setCornerRadius(_ radius: CGFloat,
                               topLeft: Bool,
                               topRight: Bool,
                               bottomLeft: Bool,
                               bottomRight: Bool) {
        topLeftRadius = topLeft ? radius : 0
        topRightRadius = topRight ? radius : 0
        bottomLeftRadius = bottomLeft ? radius : 0
        bottomRightRadius = bottomRight ? radius : 0
        updatePath()
    }

    private func updateBorder() {
        shapeLayer.strokeColor = borderColor.cgColor
        shapeLayer.lineWidth = borderWidth
        if glowRadius > 0 {
            shapeLayer.shadowColor = borderColor.cgColor
            shapeLayer.shadowRadius = glowRadius
            shapeLayer.shadowOpacity = 1.0
            shapeLayer.shadowOffset = .zero
        } else {
            shapeLayer.shadowOpacity = 0
        }
    }

    private func updatePath() {
        // Inset by half the stroke so the stroke sits inside the bounds, plus
        // the glow radius so the halo is not clipped at the window edge.
        let inset = borderWidth / 2 + glowRadius
        let rect = bounds.insetBy(dx: inset, dy: inset)
        guard rect.width > 0 && rect.height > 0 else {
            shapeLayer.path = nil
            shapeLayer.shadowPath = nil
            return
        }

        let path = CGMutablePath()

        // Start at top-left, after the corner radius
        let topLeftCorner = CGPoint(x: rect.minX, y: rect.maxY)
        let topRightCorner = CGPoint(x: rect.maxX, y: rect.maxY)
        let bottomRightCorner = CGPoint(x: rect.maxX, y: rect.minY)
        let bottomLeftCorner = CGPoint(x: rect.minX, y: rect.minY)

        // Clamp radii to not exceed half the smaller dimension. The radii were
        // measured against the window's outside corner, so shrink them by the
        // glow inset to keep following the same curve.
        let maxRadius = min(rect.width, rect.height) / 2
        let tlRadius = min(max(0, topLeftRadius - glowRadius), maxRadius)
        let trRadius = min(max(0, topRightRadius - glowRadius), maxRadius)
        let brRadius = min(max(0, bottomRightRadius - glowRadius), maxRadius)
        let blRadius = min(max(0, bottomLeftRadius - glowRadius), maxRadius)

        // Move to start position (after top-left corner)
        path.move(to: CGPoint(x: rect.minX + tlRadius, y: rect.maxY))

        // Top edge to top-right corner
        path.addLine(to: CGPoint(x: rect.maxX - trRadius, y: rect.maxY))

        // Top-right corner
        if trRadius > 0 {
            path.addArc(tangent1End: topRightCorner,
                       tangent2End: CGPoint(x: rect.maxX, y: rect.maxY - trRadius),
                       radius: trRadius)
        } else {
            path.addLine(to: topRightCorner)
        }

        // Right edge to bottom-right corner
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + brRadius))

        // Bottom-right corner
        if brRadius > 0 {
            path.addArc(tangent1End: bottomRightCorner,
                       tangent2End: CGPoint(x: rect.maxX - brRadius, y: rect.minY),
                       radius: brRadius)
        } else {
            path.addLine(to: bottomRightCorner)
        }

        // Bottom edge to bottom-left corner
        path.addLine(to: CGPoint(x: rect.minX + blRadius, y: rect.minY))

        // Bottom-left corner
        if blRadius > 0 {
            path.addArc(tangent1End: bottomLeftCorner,
                       tangent2End: CGPoint(x: rect.minX, y: rect.minY + blRadius),
                       radius: blRadius)
        } else {
            path.addLine(to: bottomLeftCorner)
        }

        // Left edge to top-left corner
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - tlRadius))

        // Top-left corner
        if tlRadius > 0 {
            path.addArc(tangent1End: topLeftCorner,
                       tangent2End: CGPoint(x: rect.minX + tlRadius, y: rect.maxY),
                       radius: tlRadius)
        } else {
            path.addLine(to: topLeftCorner)
        }

        path.closeSubpath()
        shapeLayer.path = path
        // Core Animation treats shadowPath as a filled region, so handing it the
        // border outline casts a shadow from the whole enclosed rectangle and
        // washes the pane's interior with the border color. Expand the path into
        // the area the stroke actually covers — a thin ring — so only the line
        // glows.
        //
        // An explicit shadowPath is worth the trouble: without one Core
        // Animation derives the shadow from the layer's rendered alpha every
        // frame, which is expensive for a stroked, unfilled path.
        if glowRadius > 0 {
            shapeLayer.shadowPath = path.copy(strokingWithWidth: borderWidth,
                                              lineCap: .butt,
                                              lineJoin: .miter,
                                              miterLimit: 10)
        } else {
            shapeLayer.shadowPath = nil
        }
    }
}
