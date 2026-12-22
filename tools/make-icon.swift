// Genera Resources/AppIcon.icns: escudo con check sobre degradado azul. Uso: swift tools/make-icon.swift
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    defer { NSGraphicsContext.restoreGraphicsState() }

    // Cuerpo del icono: 80 % del lienzo, esquinas continuas como en macOS.
    let body = NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8)
    let path = NSBezierPath(roundedRect: body, xRadius: s * 0.18, yRadius: s * 0.18)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.012)
    shadow.shadowBlurRadius = s * 0.03
    shadow.set()
    NSColor.black.setFill()
    path.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGraphicsContext.saveGraphicsState()
    path.addClip()
    NSGradient(colors: [NSColor(red: 0.30, green: 0.62, blue: 1.00, alpha: 1),
                        NSColor(red: 0.10, green: 0.28, blue: 0.82, alpha: 1)])!
        .draw(in: body, angle: -90)
    // Brillo suave arriba
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Escudo con check, dibujado con trazos propios (la licencia de SF Symbols no permite usarlos en iconos).
    func pt(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: s * x, y: s * y) }
    let shield = NSBezierPath()
    shield.move(to: pt(0.50, 0.765))
    shield.curve(to: pt(0.722, 0.678), controlPoint1: pt(0.565, 0.722), controlPoint2: pt(0.645, 0.690))
    shield.line(to: pt(0.722, 0.515))
    shield.curve(to: pt(0.50, 0.225), controlPoint1: pt(0.722, 0.375), controlPoint2: pt(0.630, 0.280))
    shield.curve(to: pt(0.278, 0.515), controlPoint1: pt(0.370, 0.280), controlPoint2: pt(0.278, 0.375))
    shield.line(to: pt(0.278, 0.678))
    shield.curve(to: pt(0.50, 0.765), controlPoint1: pt(0.355, 0.690), controlPoint2: pt(0.435, 0.722))
    shield.close()
    NSGraphicsContext.saveGraphicsState()
    let sh = NSShadow()
    sh.shadowColor = NSColor.black.withAlphaComponent(0.25)
    sh.shadowOffset = NSSize(width: 0, height: -s * 0.01)
    sh.shadowBlurRadius = s * 0.02
    sh.set()
    NSColor.white.setFill()
    shield.fill()
    NSGraphicsContext.restoreGraphicsState()

    let check = NSBezierPath()
    check.move(to: pt(0.390, 0.505))
    check.line(to: pt(0.468, 0.427))
    check.line(to: pt(0.618, 0.590))
    check.lineWidth = s * 0.055
    check.lineCapStyle = .round
    check.lineJoinStyle = .round
    NSColor(red: 0.10, green: 0.28, blue: 0.82, alpha: 1).setStroke()
    check.stroke()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: "Resources/AppIcon.iconset")
try? fm.removeItem(at: set)
try fm.createDirectory(at: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: set.appendingPathComponent("icon_\(base)x\(base).png"))
    try render(base * 2).write(to: set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print("iconset listo")
