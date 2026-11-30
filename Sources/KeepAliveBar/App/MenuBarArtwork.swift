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

    // Antigravity：像素风拱形“Λ”（与 Clawd 像素蟹同一风格），12×10 网格，按位置着彩虹色：
    // 外侧左腿 浅蓝→绿→黄，顶部橙，右腿 红→紫→蓝；贴着内侧的像素偏蓝紫，形成立体感。
    // 每行列出着色的列；前四行是实心的拱顶，之后两腿逐步外扩。
    static let antigravityPixels: [(row: Int, cols: [Int])] = [
        (0, [5, 6]),
        (1, [4, 5, 6, 7]),
        (2, [3, 4, 5, 6, 7, 8]),
        (3, [3, 4, 5, 6, 7, 8]),
        (4, [2, 3, 4, 7, 8, 9]),
        (5, [2, 3, 8, 9]),
        (6, [1, 2, 3, 8, 9, 10]),
        (7, [1, 2, 9, 10]),
        (8, [0, 1, 2, 9, 10, 11]),
        (9, [0, 1, 10, 11])
    ]

    static func antigravityPixelColor(row: Int, col: Int) -> NSColor {
        let v = CGFloat(row) / 9                 // 0 顶 → 1 底
        let left = col <= 5
        var hue: CGFloat
        if row <= 1 {
            hue = col <= 5 ? 0.09 : 0.04         // 顶部：橙 / 橙红
        } else if left {
            hue = 0.14 + 0.44 * (v - 0.2) / 0.8  // 黄 → 绿 → 青 → 浅蓝
        } else {
            hue = 1.0 - 0.38 * (v - 0.2) / 0.8   // 红 → 紫 → 蓝
        }
        // 贴着拱内侧的像素（左腿最右一格、右腿最左一格、第 3 行中间两格）整体偏向蓝紫
        let cols = antigravityPixels[row].cols
        let isInner = row >= 3 && (left ? !cols.contains(col + 1) : !cols.contains(col - 1))
            || (row == 3 && (5...6).contains(col))
        if isInner {
            hue = left ? max(hue, 0.55) : min(hue, 0.74)
            if row == 3 { hue = col <= 5 ? 0.57 : 0.75 }
        }
        hue = hue.truncatingRemainder(dividingBy: 1)
        return NSColor(calibratedHue: hue, saturation: 0.78, brightness: 0.92, alpha: 1)
    }

    static let antigravity = NSImage(size: NSSize(width: 19.8, height: 19.8), flipped: true) { rect in
        let cell = rect.width / 12
        let top = (rect.height - cell * 10) / 2
        for (row, cols) in antigravityPixels {
            for col in cols {
                antigravityPixelColor(row: row, col: col).setFill()
                NSRect(x: CGFloat(col) * cell, y: top + CGFloat(row) * cell, width: cell, height: cell).fill()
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
