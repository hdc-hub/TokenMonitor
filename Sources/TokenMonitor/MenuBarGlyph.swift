import AppKit
import SwiftUI

/// 菜单栏模板符号。共享 App 图标的环形 Q 轮廓，按状态加辅助记号。
/// 使用 `isTemplate = true`，让系统在前景、选中、高对比度下自动着色。
@MainActor
enum MenuBarGlyph {
    private static var cache: [QuotaStatus: NSImage] = [:]

    static func image(for status: QuotaStatus, progress: Double? = nil) -> NSImage {
        if progress == nil, let cached = cache[status] { return cached }
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            NSColor.black.setStroke()
            NSColor.black.setFill()
            let center = NSPoint(x: rect.midX - 0.5, y: rect.midY + 0.5)
            let radius: CGFloat = 6.3
            let lineWidth: CGFloat = 1.9
            // Q 环：右下留缺口
            let path = NSBezierPath()
            path.appendArc(withCenter: center, radius: radius,
                           startAngle: 60, endAngle: 22, clockwise: false)
            path.lineWidth = lineWidth
            path.lineCapStyle = .round
            path.stroke()
            // Q 尾
            let tail = NSBezierPath()
            tail.move(to: NSPoint(x: center.x + 3.3, y: center.y - 3.3))
            tail.line(to: NSPoint(x: center.x + 7.1, y: center.y - 7.1))
            tail.lineWidth = lineWidth
            tail.lineCapStyle = .round
            tail.stroke()

            // 可选进度弧（用于极简进度环）
            if let progress {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius - 3.1,
                              startAngle: 90, endAngle: 90 - 360 * max(0, min(1, progress)),
                              clockwise: true)
                arc.lineWidth = 1.5
                arc.lineCapStyle = .round
                arc.stroke()
            }

            switch status {
            case .warning:
                // 低额：右下小圆点
                let dot = NSBezierPath(ovalIn: NSRect(x: rect.maxX - 4.6, y: 1.0, width: 3.2, height: 3.2))
                dot.fill()
            case .exhausted:
                // 耗尽：右上叉号
                drawCross(in: NSRect(x: rect.maxX - 5.4, y: rect.maxY - 5.6, width: 4.2, height: 4.2))
            case .error:
                // 错误：感叹号
                let bar = NSBezierPath(roundedRect: NSRect(x: rect.maxX - 4.2, y: rect.maxY - 7.0, width: 2.0, height: 4.2), xRadius: 1, yRadius: 1)
                bar.fill()
                let dot = NSBezierPath(ovalIn: NSRect(x: rect.maxX - 4.2, y: rect.maxY - 9.2, width: 2.0, height: 2.0))
                dot.fill()
            case .stale:
                // 过期：右下时钟指针
                let clock = NSBezierPath(ovalIn: NSRect(x: rect.maxX - 5.0, y: 0.6, width: 4.4, height: 4.4))
                clock.lineWidth = 1.1
                clock.stroke()
                let hand = NSBezierPath()
                hand.move(to: NSPoint(x: rect.maxX - 2.8, y: 2.8))
                hand.line(to: NSPoint(x: rect.maxX - 2.8, y: 4.0))
                hand.move(to: NSPoint(x: rect.maxX - 2.8, y: 2.8))
                hand.line(to: NSPoint(x: rect.maxX - 1.8, y: 2.8))
                hand.lineWidth = 0.9
                hand.stroke()
            case .unknown, .disabled:
                // 未知：环内短横
                let dash = NSBezierPath()
                dash.move(to: NSPoint(x: center.x - 2.2, y: center.y))
                dash.line(to: NSPoint(x: center.x + 2.2, y: center.y))
                dash.lineWidth = 1.6
                dash.lineCapStyle = .round
                dash.stroke()
            case .normal, .unavailable:
                break
            }
            return true
        }
        image.isTemplate = true
        if progress == nil { cache[status] = image }
        return image
    }

    private static func drawCross(in rect: NSRect) {
        let p = NSBezierPath()
        p.move(to: NSPoint(x: rect.minX, y: rect.minY))
        p.line(to: NSPoint(x: rect.maxX, y: rect.maxY))
        p.move(to: NSPoint(x: rect.minX, y: rect.maxY))
        p.line(to: NSPoint(x: rect.maxX, y: rect.minY))
        p.lineWidth = 1.6
        p.lineCapStyle = .round
        p.stroke()
    }
}
