import AppKit
let folder = CommandLine.arguments[1]
let symbol = NSImage(systemSymbolName: "display", accessibilityDescription: nil)!
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let n = size * scale
        let image = NSImage(size: NSSize(width: n, height: n), flipped: false) { rect in
            NSColor(calibratedWhite: 0.13, alpha: 1).setFill()
            NSBezierPath(roundedRect: rect.insetBy(dx: CGFloat(n)*0.06, dy: CGFloat(n)*0.06), xRadius: CGFloat(n)*0.2, yRadius: CGFloat(n)*0.2).fill()
            let configured = symbol.withSymbolConfiguration(.init(pointSize: CGFloat(n)*0.56, weight: .medium))!
            let tinted = NSImage(size: configured.size, flipped: false) { r in
                configured.draw(in: r)
                NSColor.white.setFill()
                r.fill(using: .sourceAtop)
                return true
            }
            let w = CGFloat(n)*0.65
            let h = w * tinted.size.height / tinted.size.width
            tinted.draw(in: NSRect(x: (CGFloat(n)-w)/2, y: (CGFloat(n)-h)/2, width: w, height: h))
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        let suffix = scale == 2 ? "@2x" : ""
        try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(folder)/icon_\(size)x\(size)\(suffix).png"))
    }
}
