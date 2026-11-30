import AppKit

// 原生矢量绘制：参考图的紫蓝渐变云朵 + 白色终端提示符。
// drawingHandler 按屏幕倍率渲染，在 Retina 菜单栏上也保持清晰。
enum MenuBarArtwork {
    // Clawd 像素蟹（保留彩色，不做模板染色）。放在这里而不是 App 入口，是因为菜单栏标签
    // 现在由 MenuBarCountdown 合成，而入口文件不参与库编译（测试只编译库源文件）。
    static let clawd: NSImage? = {
        guard let url = Bundle.main.url(forResource: "clawd", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        let height: CGFloat = 13
        let ratio = image.size.height > 0 ? image.size.width / image.size.height : 1.6
        image.size = NSSize(width: height * ratio, height: height)   // 保持宽高比，不压扁
        image.isTemplate = false
        return image
    }()

    static let codex: NSImage = {
        if let url = Bundle.main.url(forResource: "codex", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = NSSize(width: 19.8, height: 19.8)
            image.isTemplate = false
            return image
        }
        return drawnCodex
    }()

    // 参考图的 12×10 色块，从左上角逐行排列，nil 表示透明。
    private static let antigravityPixels: [[UInt32?]] = [
        [     nil,      nil,      nil,      nil,      nil, 0xFF7700, 0xFF5115,      nil,      nil,      nil,      nil,      nil],
        [     nil,      nil,      nil,      nil, 0xDBA100, 0xFF7600, 0xFF5116, 0xFF2E21,      nil,      nil,      nil,      nil],
        [     nil,      nil,      nil, 0x84BC1A, 0xA7A813, 0xE88317, 0xFF590F, 0xFF4416, 0xFF2929,      nil,      nil,      nil],
        [     nil,      nil,      nil, 0x61C028, 0x50AC40, 0xCB802F, 0xFF592A, 0xED4439, 0xEF2643,      nil,      nil,      nil],
        [     nil,      nil, 0x54BC2D, 0x45BD3B, 0x319E7A, 0x3B80A8, 0x735CA5, 0x6157BD, 0x90419C, 0x943F89,      nil,      nil],
        [     nil,      nil, 0x59C130, 0x18B168, 0x0086DE,      nil,      nil, 0x2B67E6, 0x5D55CB, 0x8449AB,      nil,      nil],
        [     nil,      nil, 0x29BE63, 0x00A39C,      nil,      nil,      nil,      nil, 0x2A69EE, 0x575AD7,      nil,      nil],
        [     nil, 0x3CC17E, 0x30B0CF, 0x009AD9,      nil,      nil,      nil,      nil, 0x0E73FF, 0x2A69F6, 0x4E60E2,      nil],
        [     nil, 0x38C18F, 0x35A8FB,      nil,      nil,      nil,      nil,      nil,      nil, 0x0070FF, 0x266AFB,      nil],
        [0x39ACF7, 0x35A8FB,      nil,      nil,      nil,      nil,      nil,      nil,      nil,      nil, 0x056CFF, 0x126EFF]
    ]

    static let antigravity = NSImage(size: NSSize(width: 23.4, height: 18.2), flipped: true) { rect in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.saveGState()
        defer { context.restoreGState() }

        // 保留参考图的色块比例和四周留白。
        context.scaleBy(x: rect.width / 234, y: rect.height / 182)
        context.setShouldAntialias(false)
        for (row, colors) in antigravityPixels.enumerated() {
            for (column, color) in colors.enumerated() {
                guard let color else { continue }
                NSColor(srgbRed: CGFloat(color >> 16) / 255,
                        green: CGFloat((color >> 8) & 0xFF) / 255,
                        blue: CGFloat(color & 0xFF) / 255, alpha: 1).setFill()
                NSRect(x: 30 + column * 14, y: 28 + row * 13, width: 14, height: 13).fill()
            }
        }
        return true
    }

    private static let drawnCodex = NSImage(size: NSSize(width: 19.8, height: 19.8), flipped: true) { rect in
        guard let context = NSGraphicsContext.current?.cgContext else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: rect.width / 100, y: rect.height / 100)

        let cloud = NSBezierPath()
        cloud.move(to: NSPoint(x: 22, y: 23))
        cloud.curve(to: NSPoint(x: 61, y: 13), controlPoint1: NSPoint(x: 27, y: 4), controlPoint2: NSPoint(x: 49, y: 0))
        cloud.curve(to: NSPoint(x: 89, y: 42), controlPoint1: NSPoint(x: 81, y: 7), controlPoint2: NSPoint(x: 95, y: 25))
        cloud.curve(to: NSPoint(x: 79, y: 81), controlPoint1: NSPoint(x: 102, y: 56), controlPoint2: NSPoint(x: 96, y: 77))
        cloud.curve(to: NSPoint(x: 40, y: 92), controlPoint1: NSPoint(x: 73, y: 100), controlPoint2: NSPoint(x: 53, y: 103))
        cloud.curve(to: NSPoint(x: 12, y: 64), controlPoint1: NSPoint(x: 18, y: 98), controlPoint2: NSPoint(x: 7, y: 81))
        cloud.curve(to: NSPoint(x: 22, y: 23), controlPoint1: NSPoint(x: -1, y: 49), controlPoint2: NSPoint(x: 7, y: 27))
        cloud.close()
        NSGradient(starting: NSColor(calibratedRed: 0.70, green: 0.62, blue: 1, alpha: 1),
                   ending: NSColor(calibratedRed: 0.26, green: 0.23, blue: 1, alpha: 1))?
            .draw(in: cloud, angle: 90)

        NSColor.white.setStroke()
        let terminal = NSBezierPath()
        terminal.lineWidth = 6.5
        terminal.lineCapStyle = .round
        terminal.lineJoinStyle = .round
        terminal.move(to: NSPoint(x: 29, y: 39))
        terminal.line(to: NSPoint(x: 37, y: 52))
        terminal.line(to: NSPoint(x: 29, y: 65))
        terminal.move(to: NSPoint(x: 53, y: 65))
        terminal.line(to: NSPoint(x: 71, y: 65))
        terminal.stroke()
        return true
    }
}
