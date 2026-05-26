import AppKit

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                              bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                              isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let gc = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = gc
    let ctx = gc.cgContext
    let cs = CGColorSpaceCreateDeviceRGB()
    let S = CGFloat(px)
    ctx.clear(CGRect(x: 0, y: 0, width: S, height: S))

    // Body (rounded, metallic dark gradient) — the classic player shell.
    let m = S * 0.075
    let rect = CGRect(x: m, y: m, width: S - 2*m, height: S - 2*m)
    let radius = rect.width * 0.22
    let body = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
    ctx.saveGState(); ctx.addPath(body); ctx.clip()
    let bodyGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.24, green: 0.27, blue: 0.34, alpha: 1),
        CGColor(red: 0.07, green: 0.08, blue: 0.11, alpha: 1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bodyGrad, start: CGPoint(x: 0, y: rect.maxY), end: CGPoint(x: 0, y: rect.minY), options: [])
    // top sheen
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.06))
    ctx.fill(CGRect(x: rect.minX, y: rect.maxY - rect.height*0.12, width: rect.width, height: rect.height*0.12))
    ctx.restoreGState()

    // Titlebar accent strip (Winamp blue-grey) with an orange power dot.
    let tbH = rect.height * 0.16
    let tb = CGRect(x: rect.minX, y: rect.maxY - tbH, width: rect.width, height: tbH)
    ctx.saveGState(); ctx.addPath(body); ctx.clip()
    let tbGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.30, green: 0.36, blue: 0.50, alpha: 1),
        CGColor(red: 0.14, green: 0.17, blue: 0.26, alpha: 1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(tbGrad, start: CGPoint(x: 0, y: tb.maxY), end: CGPoint(x: 0, y: tb.minY), options: [])
    ctx.setFillColor(CGColor(red: 0.95, green: 0.55, blue: 0.15, alpha: 1))
    let dotD = tbH * 0.34
    ctx.fillEllipse(in: CGRect(x: tb.maxX - dotD*2, y: tb.midY - dotD/2, width: dotD, height: dotD))
    ctx.restoreGState()

    // Screen (black) holding the spectrum analyzer.
    let pad = rect.width * 0.13
    let screen = CGRect(x: rect.minX + pad, y: rect.minY + pad,
                        width: rect.width - 2*pad, height: rect.height - tbH - pad*1.4)
    let scrR = screen.width * 0.05
    let scr = CGPath(roundedRect: screen, cornerWidth: scrR, cornerHeight: scrR, transform: nil)
    ctx.saveGState(); ctx.addPath(scr); ctx.clip()
    ctx.setFillColor(CGColor(red: 0.02, green: 0.04, blue: 0.03, alpha: 1)); ctx.fill(screen)

    let heights: [CGFloat] = [0.35, 0.62, 0.42, 0.9, 0.68, 1.0, 0.5, 0.78, 0.45, 0.6]
    let bars = heights.count
    let slot = screen.width / CGFloat(bars)
    let bw = slot * 0.62
    let maxH = screen.height * 0.86
    let barGrad = CGGradient(colorsSpace: cs, colors: [
        CGColor(red: 0.10, green: 1.0, blue: 0.30, alpha: 1),
        CGColor(red: 1.0, green: 0.92, blue: 0.10, alpha: 1),
        CGColor(red: 1.0, green: 0.25, blue: 0.10, alpha: 1)] as CFArray, locations: [0, 0.6, 1])!
    for i in 0..<bars {
        let h = heights[i] * maxH
        let bx = screen.minX + CGFloat(i)*slot + (slot - bw)/2
        let br = CGRect(x: bx, y: screen.minY + screen.height*0.06, width: bw, height: h)
        ctx.saveGState(); ctx.addRect(br); ctx.clip()
        ctx.drawLinearGradient(barGrad, start: CGPoint(x: 0, y: screen.minY),
                               end: CGPoint(x: 0, y: screen.minY + maxH), options: [])
        ctx.restoreGState()
        ctx.setFillColor(CGColor(gray: 0.95, alpha: 0.9))
        ctx.fill(CGRect(x: bx, y: br.maxY + screen.height*0.03, width: bw, height: max(1, screen.height*0.025)))
    }
    ctx.restoreGState()
    // screen inner border
    ctx.addPath(scr); ctx.setStrokeColor(CGColor(gray: 0, alpha: 0.6)); ctx.setLineWidth(max(1, S*0.004)); ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let setDir = "Winamp.iconset"
try? FileManager.default.createDirectory(atPath: setDir, withIntermediateDirectories: true)
let specs: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in specs {
    try! render(px).write(to: URL(fileURLWithPath: "\(setDir)/\(name).png"))
}
print("wrote \(setDir)")
