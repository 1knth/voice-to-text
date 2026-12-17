import AppKit
import QuartzCore
import WhisperCore
import WhisperCapture

private final class IndicatorPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class FrameTicker: NSObject {
    private let tick: () -> Void
    private var stopLink: (() -> Void)?

    init(view: NSView, tick: @escaping () -> Void) {
        self.tick = tick
        super.init()
        if #available(macOS 14, *) {
            let link = view.displayLink(target: self, selector: #selector(fire))
            link.add(to: .main, forMode: .common)
            stopLink = { link.invalidate() }
        } else {
            let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in self?.fire() }
            RunLoop.main.add(timer, forMode: .common)
            stopLink = { timer.invalidate() }
        }
    }

    @objc private func fire() { tick() }
    func invalidate() { stopLink?(); stopLink = nil }
}

enum HUDVisualState: String {
    case listening
    case refining
    case finished
}

private final class HUDCanvasView: NSView {
    override var isOpaque: Bool { false }
    override var isFlipped: Bool { true }

    var theme: HUDTheme = .liquidPill
    var visualState: HUDVisualState = .listening
    var level: CGFloat = 0.015
    var phaseTime: CFTimeInterval = 0
    var liveText: String = ""
    var morphWidth: CGFloat = 168
    var morphHeight: CGFloat = 40
    var barLevels: [CGFloat] = Array(repeating: 0.015, count: 5)

    private var isDarkAppearance: Bool {
        effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) != .aqua
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)

        switch theme {
        case .liquidPill:
            drawLiquidPill(in: ctx)
        case .silkNotch:
            drawSilkNotch(in: ctx)
        case .whisperBar:
            drawWhisperBar(in: ctx)
        }
    }

    private func drawLiquidPill(in ctx: CGContext) {
        let w = max(40, min(168, morphWidth))
        let h: CGFloat = 40
        let rect = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        let radius = h / 2
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 8), blur: 20, color: NSColor(white: 0, alpha: 0.45).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.05, green: 0.055, blue: 0.07, alpha: 0.96).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let bgColors = [
            NSColor(calibratedRed: 0.082, green: 0.086, blue: 0.102, alpha: 0.96).cgColor,
            NSColor(calibratedRed: 0.039, green: 0.043, blue: 0.055, alpha: 0.98).cgColor
        ] as CFArray
        if let bgGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
            ctx.drawLinearGradient(bgGrad, start: CGPoint(x: rect.midX, y: rect.minY),
                                   end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }

        switch visualState {
        case .listening:
            drawMercuryWaves(in: ctx, rect: rect)
        case .refining:
            drawLunarRing(in: ctx, center: CGPoint(x: rect.midX, y: rect.midY), radius: 11,
                          lineWidth: 1.85, darkInk: false, includeEcho: true)
        case .finished:
            drawHorizonBreath(in: ctx, rect: rect)
        }

        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                           cornerWidth: radius - 0.5, cornerHeight: radius - 0.5, transform: nil))
        ctx.setStrokeColor(NSColor(white: 1, alpha: 0.13).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawMercuryWaves(in ctx: CGContext, rect: CGRect) {
        let midY = rect.midY
        let pad: CGFloat = 15
        let span = max(1, rect.width - pad * 2)
        let energy = min(1, max(0.32, 0.34 + level * 1.35))
        let t = CGFloat(phaseTime)

        let auraColors = [
            NSColor(calibratedRed: 0.89, green: 0.91, blue: 0.96, alpha: 0.14 * energy).cgColor,
            NSColor(calibratedRed: 0.73, green: 0.78, blue: 0.88, alpha: 0.05 * energy).cgColor,
            NSColor.clear.cgColor
        ] as CFArray
        if let aura = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: auraColors, locations: [0, 0.55, 1]) {
            ctx.drawRadialGradient(aura, startCenter: CGPoint(x: rect.midX, y: midY), startRadius: 0,
                                   endCenter: CGPoint(x: rect.midX, y: midY), endRadius: rect.width * 0.44, options: [])
        }

        let fold = CGMutablePath()
        let steps = Int(span / 1.5)
        for i in 0...steps {
            let nx = CGFloat(i) / CGFloat(max(1, steps))
            let x = rect.minX + pad + nx * span
            let env = pow(sin(nx * .pi), 1.9)
            let y = midY + (sin(nx * 7.6 + t * 2.9) * 10.6 + sin(nx * 13.4 - t * 2.0) * 2.6) * env * energy
            if i == 0 { fold.move(to: CGPoint(x: x, y: y)) }
            else { fold.addLine(to: CGPoint(x: x, y: y)) }
        }
        for i in stride(from: steps, through: 0, by: -1) {
            let nx = CGFloat(i) / CGFloat(max(1, steps))
            let x = rect.minX + pad + nx * span
            let env = pow(sin(nx * .pi), 1.9)
            let y = midY - sin(nx * 6.8 - t * 2.3 + 0.9) * 8.4 * env * energy
            fold.addLine(to: CGPoint(x: x, y: y))
        }
        fold.closeSubpath()

        ctx.saveGState()
        ctx.addPath(fold)
        ctx.clip()
        let foldColors = [
            NSColor(white: 1, alpha: 0).cgColor,
            NSColor(calibratedRed: 0.82, green: 0.86, blue: 0.94, alpha: 0.13).cgColor,
            NSColor(white: 1, alpha: 0.21).cgColor,
            NSColor(calibratedRed: 0.82, green: 0.86, blue: 0.94, alpha: 0.13).cgColor,
            NSColor(white: 1, alpha: 0).cgColor
        ] as CFArray
        if let foldGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: foldColors,
                                     locations: [0, 0.28, 0.5, 0.72, 1]) {
            ctx.drawLinearGradient(foldGrad, start: CGPoint(x: rect.minX + pad, y: midY),
                                   end: CGPoint(x: rect.maxX - pad, y: midY), options: [])
        }
        ctx.restoreGState()

        drawHorizontalFadeStroke(in: ctx, minX: rect.minX + pad, maxX: rect.maxX - pad, y: midY,
                                 lineWidth: 0.85, peak: NSColor(white: 1, alpha: 0.16))

        let strands: [(amp: CGFloat, freq: CGFloat, speed: CGFloat, phase: CGFloat, width: CGFloat, color: NSColor, glow: Bool)] = [
            (9.0, 6.4, -2.2, 1.4, 2.0, NSColor(calibratedRed: 0.76, green: 0.82, blue: 0.93, alpha: 0.36), false),
            (7.4, 9.8, 2.4, 2.5, 1.25, NSColor(calibratedRed: 0.91, green: 0.93, blue: 0.96, alpha: 0.44), false),
            (10.8, 7.6, 2.9, 0.0, 1.65, NSColor(white: 1, alpha: 0.96), true)
        ]

        for strand in strands {
            let wave = CGMutablePath()
            for i in 0...steps {
                let nx = CGFloat(i) / CGFloat(max(1, steps))
                let x = rect.minX + pad + nx * span
                let env = pow(sin(nx * .pi), 1.9)
                let y = midY + (sin(nx * strand.freq + t * strand.speed + strand.phase) * strand.amp
                    + sin(nx * strand.freq * 1.75 - t * 2.0) * (strand.amp * 0.24)) * env * energy
                if i == 0 { wave.move(to: CGPoint(x: x, y: y)) }
                else { wave.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.saveGState()
            if strand.glow {
                ctx.setShadow(offset: .zero, blur: 7, color: NSColor(calibratedRed: 0.9, green: 0.93, blue: 1, alpha: 0.55).cgColor)
            }
            ctx.addPath(wave)
            ctx.setLineWidth(strand.width)
            ctx.setLineCap(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            let colors = [
                NSColor(white: 1, alpha: 0).cgColor,
                strand.color.cgColor,
                strand.color.cgColor,
                NSColor(white: 1, alpha: 0).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.18, 0.82, 1]) {
                ctx.drawLinearGradient(grad, start: CGPoint(x: rect.minX + pad, y: midY),
                                       end: CGPoint(x: rect.maxX - pad, y: midY), options: [])
            }
            ctx.restoreGState()
        }
    }

    private func drawHorizonBreath(in ctx: CGContext, rect: CGRect) {
        let midY = rect.midY
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 9, color: NSColor(white: 1, alpha: 0.65).cgColor)
        drawHorizontalFadeStroke(in: ctx, minX: rect.minX + 16, maxX: rect.maxX - 16, y: midY,
                                 lineWidth: 1.8, peak: NSColor(white: 1, alpha: 0.98))
        ctx.restoreGState()

        let glowColors = [
            NSColor(white: 1, alpha: 0.40).cgColor,
            NSColor(white: 1, alpha: 0).cgColor
        ] as CFArray
        if let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: glowColors, locations: [0, 1]) {
            ctx.drawRadialGradient(glow, startCenter: CGPoint(x: rect.midX, y: midY), startRadius: 0,
                                   endCenter: CGPoint(x: rect.midX, y: midY), endRadius: 16, options: [])
        }
    }

    private func drawSilkNotch(in ctx: CGContext) {
        let w = morphWidth
        let h = morphHeight
        let rt: CGFloat = h > 42 ? 12 : 10
        let rb: CGFloat = h > 42 ? 20 : 11
        let leftX = (bounds.width - w) / 2
        let path = notchPath(leftX: leftX, width: w, height: h, rt: rt, rb: rb)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: 10), blur: 22, color: NSColor(white: 0, alpha: 0.55).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(NSColor(calibratedRed: 0.02, green: 0.02, blue: 0.025, alpha: 1).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        let rim = notchRimPath(leftX: leftX, width: w, height: h, rt: rt, rb: rb)
        ctx.saveGState()
        ctx.addPath(rim)
        ctx.setLineWidth(1)
        ctx.replacePathWithStrokedPath()
        ctx.clip()
        let rimColors = [
            NSColor(white: 1, alpha: 0.02).cgColor,
            NSColor(white: 1, alpha: 0.07).cgColor,
            NSColor(white: 1, alpha: 0.14).cgColor
        ] as CFArray
        if let rimGrad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: rimColors, locations: [0, 0.65, 1]) {
            ctx.drawLinearGradient(rimGrad, start: CGPoint(x: bounds.midX, y: 0),
                                   end: CGPoint(x: bounds.midX, y: h), options: [])
        }
        ctx.restoreGState()

        let shoulderY: CGFloat = 16
        if visualState != .finished {
            let dotAlpha: CGFloat = visualState == .refining ? 0.42 : 0.96
            let dotRect = CGRect(x: leftX + 18, y: shoulderY - 3.5, width: 7, height: 7)
            ctx.saveGState()
            if visualState == .listening {
                ctx.setShadow(offset: .zero, blur: 6, color: NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.94, alpha: 0.45).cgColor)
            }
            ctx.setFillColor(NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.94, alpha: dotAlpha).cgColor)
            ctx.fillEllipse(in: dotRect)
            ctx.restoreGState()

            let eqWidth: CGFloat = 22
            let eqOriginX = leftX + w - 18 - eqWidth
            drawMicroEQ(in: ctx, originX: eqOriginX, centerY: shoulderY, count: 5,
                        barWidth: 2.2, gap: 2.75, maxHalfHeight: 7.5,
                        color: NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.94,
                                       alpha: visualState == .refining ? 0.38 : 0.92),
                        soft: visualState == .refining)
        }

        if h > 44 && !liveText.isEmpty {
            let textRect = CGRect(x: leftX + 20, y: 33, width: w - 40, height: 22)
            drawFadingWords(liveText, in: ctx, rect: textRect, fontSize: 13,
                            centered: true, darkSurface: true,
                            shimmer: visualState == .refining,
                            settled: visualState == .finished)
        }

        if visualState == .refining || visualState == .finished {
            drawHorizontalFadeStroke(in: ctx, minX: leftX + 28, maxX: leftX + w - 28, y: h - 0.8,
                                     lineWidth: 1.2, peak: NSColor(white: 1, alpha: 0.85))
        }
    }

    private func drawWhisperBar(in ctx: CGContext) {
        let dark = isDarkAppearance
        let w = max(68, min(380, morphWidth))
        let h: CGFloat = 40
        let rect = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
        let radius = h / 2
        let path = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)

        ctx.saveGState()
        let shadowAlpha: CGFloat = dark ? 0.44 : 0.14
        ctx.setShadow(offset: CGSize(width: 0, height: 8), blur: 20, color: NSColor(white: 0, alpha: shadowAlpha).cgColor)
        ctx.addPath(path)
        ctx.setFillColor(dark
            ? NSColor(calibratedRed: 0.06, green: 0.065, blue: 0.08, alpha: 0.94).cgColor
            : NSColor(calibratedRed: 0.98, green: 0.985, blue: 0.995, alpha: 0.94).cgColor)
        ctx.fillPath()
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(path)
        ctx.clip()

        let bgColors = (dark
            ? [NSColor(calibratedRed: 0.09, green: 0.094, blue: 0.11, alpha: 0.94).cgColor,
               NSColor(calibratedRed: 0.05, green: 0.055, blue: 0.07, alpha: 0.96).cgColor]
            : [NSColor(calibratedRed: 1, green: 1, blue: 1, alpha: 0.92).cgColor,
               NSColor(calibratedRed: 0.96, green: 0.97, blue: 0.98, alpha: 0.95).cgColor]) as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: bgColors, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: rect.midX, y: rect.minY),
                                   end: CGPoint(x: rect.midX, y: rect.maxY), options: [])
        }

        let ink = dark
            ? NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.94, alpha: 0.88)
            : NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: 0.82)

        let hasText = !liveText.isEmpty
        if !hasText {
            switch visualState {
            case .listening:
                drawMicroEQ(in: ctx, originX: rect.midX - 11, centerY: rect.midY, count: 5,
                            barWidth: 2.2, gap: 2.75, maxHalfHeight: 7.5, color: ink, soft: false)
            case .refining:
                drawLunarRing(in: ctx, center: CGPoint(x: rect.midX, y: rect.midY), radius: 7.5,
                              lineWidth: 1.6, darkInk: !dark, includeEcho: false)
            case .finished:
                drawHorizontalFadeStroke(in: ctx, minX: rect.minX + 16, maxX: rect.maxX - 16, y: rect.midY,
                                         lineWidth: 1.6, peak: ink)
            }
        } else {
            let leadingPad: CGFloat
            switch visualState {
            case .listening:
                drawMicroEQ(in: ctx, originX: rect.minX + 16, centerY: rect.midY, count: 3,
                            barWidth: 2.2, gap: 3.0, maxHalfHeight: 6.5, color: ink, soft: false)
                leadingPad = 38
            case .refining:
                drawLunarRing(in: ctx, center: CGPoint(x: rect.minX + 23, y: rect.midY), radius: 6.2,
                              lineWidth: 1.5, darkInk: !dark, includeEcho: false)
                leadingPad = 40
            case .finished:
                leadingPad = 18
            }
            let textRect = CGRect(x: rect.minX + leadingPad, y: rect.minY + 10.5,
                                  width: max(20, rect.width - leadingPad - 18), height: 20)
            drawFadingWords(liveText, in: ctx, rect: textRect, fontSize: 13.5,
                            centered: visualState == .finished, darkSurface: dark,
                            shimmer: visualState == .refining,
                            settled: visualState == .finished)
        }

        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                           cornerWidth: radius - 0.5, cornerHeight: radius - 0.5, transform: nil))
        ctx.setStrokeColor(dark ? NSColor(white: 1, alpha: 0.12).cgColor : NSColor(white: 0, alpha: 0.08).cgColor)
        ctx.setLineWidth(1)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawMicroEQ(in ctx: CGContext, originX: CGFloat, centerY: CGFloat, count: Int,
                             barWidth: CGFloat, gap: CGFloat, maxHalfHeight: CGFloat,
                             color: NSColor, soft: Bool) {
        let envelopes: [CGFloat] = count == 5 ? [0.40, 0.76, 1.0, 0.76, 0.40] : [0.64, 1.0, 0.64]
        let t = CGFloat(phaseTime)
        ctx.setFillColor(color.cgColor)
        for i in 0..<count {
            let sample = barLevels[min(i, barLevels.count - 1)]
            let wave: CGFloat = soft
                ? 0.24 + 0.10 * sin(t * 2.4 + CGFloat(i) * 0.9)
                : min(1, 0.28 + sample * 1.35 + 0.14 * (0.5 + 0.5 * sin(t * 4.5 + CGFloat(i) * 1.1)))
            let halfH = max(1.3, maxHalfHeight * envelopes[i] * wave)
            let x = originX + CGFloat(i) * (barWidth + gap)
            let barRect = CGRect(x: x, y: centerY - halfH, width: barWidth, height: halfH * 2)
            ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
            ctx.fillPath()
        }
    }

    private func drawLunarRing(in ctx: CGContext, center: CGPoint, radius: CGFloat,
                               lineWidth: CGFloat, darkInk: Bool, includeEcho: Bool) {
        let t = CGFloat(phaseTime)
        ctx.saveGState()
        ctx.setLineCap(.round)

        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.setStrokeColor(darkInk ? NSColor(white: 0.09, alpha: 0.12).cgColor : NSColor(white: 1, alpha: 0.14).cgColor)
        ctx.setLineWidth(lineWidth - 0.2)
        ctx.strokePath()

        let start = t * 2.9
        ctx.addArc(center: center, radius: radius, startAngle: start, endAngle: start + .pi * 0.85, clockwise: false)
        ctx.setStrokeColor(darkInk ? NSColor(white: 0.09, alpha: 0.86).cgColor : NSColor(white: 1, alpha: 0.94).cgColor)
        ctx.setLineWidth(lineWidth)
        ctx.strokePath()

        if includeEcho {
            ctx.addArc(center: center, radius: radius, startAngle: start + .pi, endAngle: start + .pi * 1.45, clockwise: false)
            ctx.setStrokeColor(NSColor(calibratedRed: 0.82, green: 0.86, blue: 0.95, alpha: 0.36).cgColor)
            ctx.setLineWidth(max(1.2, lineWidth - 0.45))
            ctx.strokePath()
        }
        ctx.restoreGState()
    }

    private func drawHorizontalFadeStroke(in ctx: CGContext, minX: CGFloat, maxX: CGFloat, y: CGFloat,
                                          lineWidth: CGFloat, peak: NSColor) {
        let rect = CGRect(x: minX, y: y - lineWidth / 2, width: max(1, maxX - minX), height: lineWidth)
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: lineWidth / 2, cornerHeight: lineWidth / 2, transform: nil))
        ctx.clip()
        let colors = [
            peak.withAlphaComponent(0).cgColor,
            peak.withAlphaComponent(peak.alphaComponent * 0.6).cgColor,
            peak.cgColor,
            peak.withAlphaComponent(peak.alphaComponent * 0.6).cgColor,
            peak.withAlphaComponent(0).cgColor
        ] as CFArray
        if let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.25, 0.5, 0.75, 1]) {
            ctx.drawLinearGradient(grad, start: CGPoint(x: minX, y: y), end: CGPoint(x: maxX, y: y), options: [])
        }
        ctx.restoreGState()
    }

    private func drawFadingWords(_ text: String, in ctx: CGContext, rect: CGRect, fontSize: CGFloat,
                                 centered: Bool, darkSurface: Bool, shimmer: Bool, settled: Bool) {
        let baseAlpha: CGFloat = settled ? 1.0 : shimmer ? 0.62 : 0.92
        let textColor = darkSurface
            ? NSColor(calibratedRed: 0.96, green: 0.95, blue: 0.94, alpha: baseAlpha)
            : NSColor(calibratedRed: 0.09, green: 0.10, blue: 0.12, alpha: baseAlpha)
        let font = NSFont.systemFont(ofSize: fontSize, weight: .regular)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: textColor,
            .kern: -0.2
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let measured = attributed.size()
        let overflows = measured.width > rect.width - 4

        let drawX: CGFloat
        if overflows {
            drawX = rect.maxX - measured.width - 4
        } else if centered {
            drawX = rect.minX + (rect.width - measured.width) / 2
        } else {
            drawX = rect.minX
        }
        let drawY = rect.minY + (rect.height - measured.height) / 2

        ctx.saveGState()
        ctx.clip(to: rect)
        ctx.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
        attributed.draw(at: NSPoint(x: drawX, y: drawY))

        if overflows || !settled {
            ctx.setBlendMode(.destinationIn)
            let fadeColors: [CGColor]
            let locations: [CGFloat]
            if overflows {
                fadeColors = [
                    NSColor(white: 1, alpha: 0).cgColor,
                    NSColor(white: 1, alpha: 1).cgColor,
                    NSColor(white: 1, alpha: 1).cgColor,
                    NSColor(white: 1, alpha: 0.85).cgColor
                ]
                locations = [0, 0.14, 0.92, 1]
            } else {
                fadeColors = [
                    NSColor(white: 1, alpha: 1).cgColor,
                    NSColor(white: 1, alpha: 1).cgColor,
                    NSColor(white: 1, alpha: 0.6).cgColor
                ]
                locations = [0, 0.90, 1]
            }
            if let mask = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: fadeColors as CFArray, locations: locations) {
                ctx.drawLinearGradient(mask, start: CGPoint(x: rect.minX, y: rect.midY),
                                       end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
            }
        }
        ctx.endTransparencyLayer()
        ctx.restoreGState()
    }

    private func notchPath(leftX: CGFloat, width w: CGFloat, height h: CGFloat, rt: CGFloat, rb: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let x0 = leftX - rt
        let xl = leftX
        let xr = leftX + w
        let x1 = leftX + w + rt
        p.move(to: CGPoint(x: x0, y: 0))
        p.addCurve(to: CGPoint(x: xl, y: rt),
                   control1: CGPoint(x: x0 + rt * 0.62, y: 0),
                   control2: CGPoint(x: xl, y: rt * 0.38))
        p.addLine(to: CGPoint(x: xl, y: h - rb))
        p.addCurve(to: CGPoint(x: xl + rb, y: h),
                   control1: CGPoint(x: xl, y: h - rb * 0.36),
                   control2: CGPoint(x: xl + rb * 0.36, y: h))
        p.addLine(to: CGPoint(x: xr - rb, y: h))
        p.addCurve(to: CGPoint(x: xr, y: h - rb),
                   control1: CGPoint(x: xr - rb * 0.36, y: h),
                   control2: CGPoint(x: xr, y: h - rb * 0.36))
        p.addLine(to: CGPoint(x: xr, y: rt))
        p.addCurve(to: CGPoint(x: x1, y: 0),
                   control1: CGPoint(x: xr, y: rt * 0.38),
                   control2: CGPoint(x: xr + rt * 0.38, y: 0))
        p.closeSubpath()
        return p
    }

    private func notchRimPath(leftX: CGFloat, width w: CGFloat, height h: CGFloat, rt: CGFloat, rb: CGFloat) -> CGPath {
        let p = CGMutablePath()
        let xl = leftX + 0.5
        let xr = leftX + w - 0.5
        let yb = h - 0.5
        p.move(to: CGPoint(x: xl, y: rt))
        p.addLine(to: CGPoint(x: xl, y: h - rb))
        p.addCurve(to: CGPoint(x: leftX + rb, y: yb),
                   control1: CGPoint(x: xl, y: h - rb * 0.36),
                   control2: CGPoint(x: leftX + rb * 0.36, y: yb))
        p.addLine(to: CGPoint(x: leftX + w - rb, y: yb))
        p.addCurve(to: CGPoint(x: xr, y: h - rb),
                   control1: CGPoint(x: leftX + w - rb * 0.36, y: yb),
                   control2: CGPoint(x: xr, y: h - rb * 0.36))
        p.addLine(to: CGPoint(x: xr, y: rt))
        return p
    }
}

final class RecordingHUD {
    private let panel: IndicatorPanel
    private let canvas = HUDCanvasView(frame: .zero)
    private var theme: HUDTheme = .liquidPill
    private var screenID: CGDirectDisplayID?
    private var visibility = HUDVisibility()
    private var displayedLevel: CGFloat = 0.015
    private var ticker: FrameTicker?
    private var previousFrameTime: CFTimeInterval = 0
    private var history: [(time: CFTimeInterval, level: CGFloat)] = []
    private var completionWork: DispatchWorkItem?
    private var targetWidth: CGFloat = 168
    private var targetHeight: CGFloat = 40
    private static let rippleDelay: CFTimeInterval = 0.055

    init() {
        let initialSize = Self.panelSize(for: .liquidPill)
        panel = IndicatorPanel(contentRect: NSRect(origin: .zero, size: initialSize),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.animationBehavior = .none
        panel.alphaValue = 0
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        canvas.frame = NSRect(origin: .zero, size: initialSize)
        canvas.autoresizingMask = [.width, .height]
        canvas.wantsLayer = true
        canvas.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = canvas
    }

    func setTheme(_ newTheme: HUDTheme) {
        guard theme != newTheme else { return }
        theme = newTheme
        canvas.theme = newTheme
        applyPanelGeometry(for: newTheme)
        snapTargetDimensions()
        position()
        canvas.needsDisplay = true
    }

    func begin(on screen: NSScreen?, theme: HUDTheme) {
        completionWork?.cancel()
        completionWork = nil
        setTheme(theme)
        screenID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
        position()
    }

    func updateLiveText(_ text: String) {
        guard canvas.liveText != text else { return }
        canvas.liveText = text
        updateTargetDimensions()
        if !panel.isVisible || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            canvas.morphWidth = targetWidth
            canvas.morphHeight = targetHeight
        }
        canvas.needsDisplay = true
    }

    func show(_ phase: Phase, enabled: Bool, theme: HUDTheme) {
        setTheme(theme)
        guard enabled, phase != .idle else {
            if completionWork == nil { hide() }
            return
        }
        completionWork?.cancel()
        completionWork = nil

        if phase == .starting {
            canvas.liveText = ""
            displayedLevel = 0.015
            history.removeAll()
        }

        let nextState: HUDVisualState = (phase == .starting || phase == .recording) ? .listening : .refining
        canvas.visualState = nextState
        applyPanelGeometry(for: self.theme)
        updateTargetDimensions()
        if !panel.isVisible {
            canvas.morphWidth = targetWidth
            canvas.morphHeight = targetHeight
        }
        position()
        startDisplayUpdates()

        if let generation = visibility.request(visible: true) {
            if !panel.isVisible { panel.alphaValue = 0 }
            panel.orderFrontRegardless()
            fade(to: 1, duration: 0.16, generation: generation)
        }
        canvas.needsDisplay = true
    }

    func complete(transcript: String, enabled: Bool, theme: HUDTheme) {
        guard enabled else { hide(); return }
        setTheme(theme)
        completionWork?.cancel()
        canvas.visualState = .finished
        if theme.showsLiveWords {
            canvas.liveText = transcript
        }
        updateTargetDimensions()
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            canvas.morphWidth = targetWidth
            canvas.morphHeight = targetHeight
        }
        startDisplayUpdates()
        canvas.needsDisplay = true

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.completionWork = nil
            self.hide()
        }
        completionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.44, execute: work)
    }

    func position() {
        let screen = NSScreen.screens.first {
            ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == screenID
        } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let size = panel.frame.size
        let origin: NSPoint
        if theme == .silkNotch {
            origin = NSPoint(x: (screen.frame.midX - size.width / 2).rounded(),
                             y: (screen.frame.maxY - size.height).rounded())
        } else {
            let frame = screen.visibleFrame
            origin = NSPoint(x: (frame.midX - size.width / 2).rounded(),
                             y: (frame.minY + 14).rounded())
        }
        guard panel.frame.origin != origin else { return }
        panel.setFrameOrigin(origin)
    }

    func hide(immediately: Bool = false) {
        completionWork?.cancel()
        completionWork = nil
        if immediately {
            stopDisplayUpdates()
            _ = visibility.request(visible: false)
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                panel.animator().alphaValue = 0
            }
            panel.orderOut(nil)
            canvas.liveText = ""
            return
        }
        guard let generation = visibility.request(visible: false) else { return }
        fade(to: 0, duration: 0.20, generation: generation)
    }

    private func applyPanelGeometry(for theme: HUDTheme) {
        let size = Self.panelSize(for: theme)
        if panel.frame.size != size {
            panel.setContentSize(size)
            canvas.frame = NSRect(origin: .zero, size: size)
        }
        panel.level = theme == .silkNotch
            ? NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
            : .floating
    }

    private static func panelSize(for theme: HUDTheme) -> NSSize {
        switch theme {
        case .liquidPill: return NSSize(width: 212, height: 76)
        case .silkNotch: return NSSize(width: 380, height: 96)
        case .whisperBar: return NSSize(width: 424, height: 76)
        }
    }

    private func updateTargetDimensions() {
        switch theme {
        case .liquidPill:
            targetHeight = 40
            switch canvas.visualState {
            case .listening: targetWidth = 168
            case .refining: targetWidth = 40
            case .finished: targetWidth = 96
            }
        case .silkNotch:
            let hasWords = !canvas.liveText.isEmpty
            switch canvas.visualState {
            case .listening, .refining:
                targetWidth = hasWords ? 314 : 276
                targetHeight = hasWords ? 62 : 33
            case .finished:
                targetWidth = hasWords ? 314 : 230
                targetHeight = hasWords ? 62 : 33
            }
        case .whisperBar:
            targetHeight = 40
            if canvas.liveText.isEmpty {
                targetWidth = canvas.visualState == .refining ? 40 : 88
            } else {
                let font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
                let textWidth = (canvas.liveText as NSString).size(withAttributes: [.font: font, .kern: -0.2]).width
                let chrome: CGFloat = canvas.visualState == .finished ? 40 : 62
                targetWidth = min(380, max(128, ceil(textWidth + chrome)))
            }
        }
    }

    private func snapTargetDimensions() {
        updateTargetDimensions()
        canvas.morphWidth = targetWidth
        canvas.morphHeight = targetHeight
    }

    private func startDisplayUpdates() {
        guard ticker == nil else { return }
        previousFrameTime = 0
        ticker = FrameTicker(view: canvas) { [weak self] in self?.stepFrame() }
    }

    private func stopDisplayUpdates() {
        ticker?.invalidate()
        ticker = nil
        previousFrameTime = 0
    }

    private func stepFrame() {
        guard panel.isVisible else { stopDisplayUpdates(); return }
        let now = CACurrentMediaTime()
        let delta = previousFrameTime == 0 ? 1.0 / 60.0 : min(0.05, now - previousFrameTime)
        previousFrameTime = now

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduceMotion {
            canvas.phaseTime += delta
        }

        if canvas.visualState == .listening {
            let raw = CGFloat(whisper_level_load())
            displayedLevel = CGFloat(whisper_level_step(Double(displayedLevel), Double(raw), delta))
        } else {
            displayedLevel = CGFloat(whisper_level_step(Double(displayedLevel), 0.015, delta))
        }
        canvas.level = displayedLevel

        history.append((now, displayedLevel))
        let horizon = now - Self.rippleDelay * 4
        if let stale = history.firstIndex(where: { $0.time >= horizon }), stale > 1 {
            history.removeFirst(stale - 1)
        }
        for i in 0..<5 {
            let delayed = now - Self.rippleDelay * CFTimeInterval(abs(i - 2))
            let sample = history.last(where: { $0.time <= delayed })?.level ?? history.first?.level ?? displayedLevel
            canvas.barLevels[i] = sample
        }

        if reduceMotion {
            canvas.morphWidth = targetWidth
            canvas.morphHeight = targetHeight
        } else {
            let factor = CGFloat(1 - exp(-14.0 * delta))
            canvas.morphWidth += (targetWidth - canvas.morphWidth) * factor
            canvas.morphHeight += (targetHeight - canvas.morphHeight) * factor
        }

        canvas.needsDisplay = true
    }

    private func fade(to alpha: CGFloat, duration: TimeInterval, generation: UInt64) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : duration
            context.timingFunction = CAMediaTimingFunction(name: alpha == 1 ? .easeOut : .easeIn)
            panel.animator().alphaValue = alpha
        } completionHandler: { [weak self] in
            guard let self, self.visibility.shouldHide(completedGeneration: generation) else { return }
            self.stopDisplayUpdates()
            self.panel.orderOut(nil)
            self.canvas.liveText = ""
        }
    }

    func renderPreview(to url: URL, theme: HUDTheme = .liquidPill,
                       state: HUDVisualState = .listening) throws {
        setTheme(theme)
        canvas.visualState = state
        canvas.level = state == .listening ? 0.65 : 0.02
        canvas.phaseTime = 1.42
        canvas.barLevels = [0.42, 0.68, 0.85, 0.68, 0.42]
        canvas.liveText = theme.showsLiveWords ? "making it feel quiet, effortless, and native" : ""
        snapTargetDimensions()

        let size = Self.panelSize(for: theme)
        canvas.frame = NSRect(origin: .zero, size: size)
        let scale = 2
        let pixelW = Int(size.width) * scale
        let pixelH = Int(size.height) * scale
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelW, pixelsHigh: pixelH,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                            isPlanar: false, colorSpaceName: .deviceRGB,
                                            bytesPerRow: 0, bitsPerPixel: 0) else {
            throw AppFailure("HUD preview unavailable.")
        }
        bitmap.size = size
        NSGraphicsContext.saveGraphicsState()
        guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
            NSGraphicsContext.restoreGraphicsState()
            throw AppFailure("HUD graphics context unavailable.")
        }
        NSGraphicsContext.current = context
        canvas.displayIgnoringOpacity(canvas.bounds, in: context)
        NSGraphicsContext.restoreGraphicsState()

        let corners = [(0, pixelH - 1), (pixelW - 1, pixelH - 1)]
        for (x, y) in corners {
            guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent < 0.02 else {
                throw AppFailure("HUD preview has opaque corner pixels.")
            }
        }
        let probeY = theme == .silkNotch ? Int(20 * scale) : pixelH / 2
        guard let center = bitmap.colorAt(x: pixelW / 2, y: probeY), center.alphaComponent > 0.5 else {
            throw AppFailure("HUD preview body is missing.")
        }
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw AppFailure("HUD preview encoding failed.")
        }
        try png.write(to: url)
    }
}
