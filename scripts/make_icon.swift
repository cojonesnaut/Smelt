// Renders Smelt's Liquid Glass app icon: a molten drop falling onto a PDF and an image file.
//   swift make_icon.swift <out-dir>
// Writes <out-dir>/icon.png (flattened 1024² icon for the .icns) and
// <out-dir>/AppIcon.icon (Icon Composer bundle: separate layers + icon.json, compiled by Xcode's actool).
import AppKit
import CoreImage

let S: CGFloat = 1024
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
let space = CGColorSpace(name: CGColorSpace.displayP3)!

func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: space, components: [CGFloat((hex >> 16) & 0xFF) / 255, CGFloat((hex >> 8) & 0xFF) / 255,
                                            CGFloat(hex & 0xFF) / 255, a])!
}
func white(_ a: CGFloat) -> CGColor { CGColor(colorSpace: space, components: [1, 1, 1, a])! }

func newContext() -> CGContext {
    CGContext(data: nil, width: Int(S), height: Int(S), bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
}

func writePNG(_ image: CGImage, _ url: URL) {
    let rep = NSBitmapImageRep(cgImage: image)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

// MARK: Shapes

/// macOS icon shape: 824² rounded square (radius 185.4) centered in the 1024² canvas.
/// macOS checks icons against this outline and boxes anything that doesn't match inside a plate.
func squircle() -> CGPath {
    CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 185.4, cornerHeight: 185.4, transform: nil)
}

/// A polygon with every corner rounded by `radius`.
func roundedPolygon(_ points: [CGPoint], radius: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let n = points.count
    path.move(to: CGPoint(x: (points[n - 1].x + points[0].x) / 2, y: (points[n - 1].y + points[0].y) / 2))
    for i in 0..<n {
        path.addArc(tangent1End: points[i], tangent2End: points[(i + 1) % n], radius: radius)
    }
    path.closeSubpath()
    return path
}

/// A falling drop: round at the bottom, pointed at the top.
func drop(center c: CGPoint, radius r: CGFloat, height h: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let tip = CGPoint(x: c.x, y: c.y + h)
    path.move(to: tip)
    path.addCurve(to: CGPoint(x: c.x - r, y: c.y),
                  control1: CGPoint(x: c.x - r * 0.18, y: c.y + h * 0.62),
                  control2: CGPoint(x: c.x - r, y: c.y + r * 0.95))
    path.addArc(center: c, radius: r, startAngle: .pi, endAngle: 2 * .pi, clockwise: false)
    path.addCurve(to: tip,
                  control1: CGPoint(x: c.x + r, y: c.y + r * 0.95),
                  control2: CGPoint(x: c.x + r * 0.18, y: c.y + h * 0.62))
    path.closeSubpath()
    return path
}

// MARK: Layers (each drawn on its own transparent canvas)

/// Places page-local points (origin at the page centre) on the canvas.
func placed(_ points: [CGPoint], center: CGPoint, angle: CGFloat) -> [CGPoint] {
    let t = CGAffineTransform(translationX: center.x, y: center.y).rotated(by: angle * .pi / 180)
    return points.map { $0.applying(t) }
}

/// A file: a page with its top-right corner folded over.
struct File {
    let center: CGPoint
    let size: CGSize
    let angle: CGFloat
    let fold: CGFloat

    var outline: CGPath {
        let w = size.width / 2, h = size.height / 2
        return roundedPolygon(placed([CGPoint(x: -w, y: -h), CGPoint(x: w, y: -h), CGPoint(x: w, y: h - fold),
                                      CGPoint(x: w - fold, y: h), CGPoint(x: -w, y: h)], center: center, angle: angle),
                              radius: 34)
    }

    /// The folded-over corner.
    var dogEar: CGPath {
        let w = size.width / 2, h = size.height / 2
        return roundedPolygon(placed([CGPoint(x: w - fold, y: h - 4), CGPoint(x: w - fold, y: h - fold),
                                      CGPoint(x: w - 4, y: h - fold)], center: center, angle: angle), radius: 12)
    }

    func local(_ points: [CGPoint]) -> [CGPoint] { placed(points, center: center, angle: angle) }
}

/// The image file, behind and to the left, and the PDF in front.
let imageFile = File(center: CGPoint(x: 372, y: 452), size: CGSize(width: 318, height: 396), angle: 10, fold: 84)
let pdfFile = File(center: CGPoint(x: 598, y: 388), size: CGSize(width: 340, height: 424), angle: -7, fold: 90)

/// Text lines on the PDF.
func pdfLines() -> CGPath {
    let path = CGMutablePath()
    let w = pdfFile.size.width / 2
    let rows: [(y: CGFloat, width: CGFloat)] = [(96, 150), (40, 252), (-16, 220), (-72, 252), (-128, 160)]
    for row in rows {
        let r = pdfFile.local([CGPoint(x: -w + 44, y: row.y), CGPoint(x: -w + 44 + row.width, y: row.y),
                               CGPoint(x: -w + 44 + row.width, y: row.y + 26), CGPoint(x: -w + 44, y: row.y + 26)])
        path.addPath(roundedPolygon(r, radius: 13))
    }
    return path
}

/// Mountains on the image file.
func imageMountains() -> CGPath {
    roundedPolygon(imageFile.local([CGPoint(x: -128, y: -150), CGPoint(x: -58, y: -24), CGPoint(x: -18, y: -78),
                                    CGPoint(x: 22, y: -40), CGPoint(x: 84, y: -150)]), radius: 14)
}

/// The sun on the image file.
func imageSun() -> CGPath {
    let c = imageFile.local([CGPoint(x: -76, y: 66)])[0]
    return CGPath(ellipseIn: CGRect(x: c.x - 36, y: c.y - 36, width: 72, height: 72), transform: nil)
}

/// The molten drop falling onto the files.
let bigDrop = drop(center: CGPoint(x: 580, y: 714), radius: 74, height: 176)

// MARK: Background

func drawBackground(_ ctx: CGContext) {
    ctx.saveGState()
    ctx.addPath(squircle())
    ctx.clip()
    let base = CGGradient(colorsSpace: space, colors: [rgb(0xA4A7AF), rgb(0x63666E), rgb(0x34363C)] as CFArray,
                          locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(base, start: CGPoint(x: 300, y: 924), end: CGPoint(x: 724, y: 100),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    // Soft light behind the files so the glass has something to refract.
    let glow = CGGradient(colorsSpace: space, colors: [rgb(0xE6E7EA, 0.45), rgb(0xE6E7EA, 0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: 520, y: 600), startRadius: 0,
                           endCenter: CGPoint(x: 520, y: 600), endRadius: 440, options: [])
    ctx.restoreGState()
}

// MARK: Glass

let ci = CIContext(options: [.workingColorSpace: space])

func blurred(_ image: CGImage, radius: CGFloat) -> CGImage {
    let input = CIImage(cgImage: image).clampedToExtent()
    let out = input.applyingGaussianBlur(sigma: radius).cropped(to: CGRect(x: 0, y: 0, width: S, height: S))
    return ci.createCGImage(out, from: out.extent, format: .RGBA8, colorSpace: space)!
}

/// Specular rim: bright edge top-left fading to a faint edge bottom-right.
func drawRim(_ ctx: CGContext, _ shape: CGPath, width: CGFloat = 7) {
    let box = shape.boundingBoxOfPath
    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.addPath(shape)
    ctx.setLineWidth(width)
    ctx.replacePathWithStrokedPath()
    ctx.clip()
    let rim = CGGradient(colorsSpace: space, colors: [white(0.95), white(0.25), white(0.6)] as CFArray, locations: [0, 0.6, 1])!
    ctx.drawLinearGradient(rim, start: CGPoint(x: box.minX, y: box.maxY), end: CGPoint(x: box.maxX, y: box.minY), options: [])
    ctx.restoreGState()
}

/// Frosted glass: blurred backdrop, milky fill, specular rim, soft shadow.
func drawGlass(_ ctx: CGContext, shape: CGPath, tint: CGFloat = 0.22, shadow: CGFloat = 0.32) {
    let backdrop = blurred(ctx.makeImage()!, radius: 22)
    let box = shape.boundingBoxOfPath

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: rgb(0x16171A, shadow))
    ctx.addPath(shape)
    ctx.setFillColor(white(0.01))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    ctx.draw(backdrop, in: CGRect(x: 0, y: 0, width: S, height: S))
    let body = CGGradient(colorsSpace: space, colors: [white(tint + 0.2), white(tint)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(body, start: CGPoint(x: box.midX, y: box.maxY), end: CGPoint(x: box.midX, y: box.minY), options: [])
    let sheen = CGGradient(colorsSpace: space, colors: [white(0.35), white(0)] as CFArray, locations: [0, 1])!
    let sheenCenter = CGPoint(x: box.minX + box.width * 0.2, y: box.maxY - box.height * 0.1)
    ctx.drawRadialGradient(sheen, startCenter: sheenCenter, startRadius: 0, endCenter: sheenCenter,
                           endRadius: max(box.width, box.height) * 0.7, options: [])
    ctx.restoreGState()
    drawRim(ctx, shape)
}

/// Molten metal: hot yellow at the top shading to deep orange, with a glassy highlight and rim.
func drawMolten(_ ctx: CGContext, _ shape: CGPath, glow: CGFloat = 0.6) {
    let box = shape.boundingBoxOfPath
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -6), blur: 44, color: rgb(0xFF7A1A, glow))
    ctx.addPath(shape)
    ctx.setFillColor(rgb(0xFF8A2A))
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shape)
    ctx.clip()
    let body = CGGradient(colorsSpace: space, colors: [rgb(0xFFD873), rgb(0xFF9630), rgb(0xD94E1C)] as CFArray,
                          locations: [0, 0.5, 1])!
    // Wide shapes (the pool) shade top to bottom; the drop shades along its diagonal.
    let wide = box.width > box.height * 2
    ctx.drawLinearGradient(body, start: wide ? CGPoint(x: box.midX, y: box.maxY) : CGPoint(x: box.minX + box.width * 0.3, y: box.maxY),
                           end: wide ? CGPoint(x: box.midX, y: box.minY) : CGPoint(x: box.maxX - box.width * 0.2, y: box.minY),
                           options: [])
    // Glow from inside, near the bottom of the shape.
    let inner = CGGradient(colorsSpace: space, colors: [rgb(0xFFE9A0, 0.75), rgb(0xFFE9A0, 0)] as CFArray, locations: [0, 1])!
    let innerCenter = CGPoint(x: box.midX, y: box.minY + min(box.width, box.height) * 0.38)
    ctx.drawRadialGradient(inner, startCenter: innerCenter, startRadius: 0, endCenter: innerCenter,
                           endRadius: min(box.width, box.height) * 0.42, options: [])
    // Specular highlight, upper left.
    let sheen = CGGradient(colorsSpace: space, colors: [white(0.85), white(0)] as CFArray, locations: [0, 1])!
    let sheenCenter = CGPoint(x: box.minX + box.width * 0.33, y: box.maxY - box.height * 0.45)
    ctx.drawRadialGradient(sheen, startCenter: sheenCenter, startRadius: 0, endCenter: sheenCenter,
                           endRadius: min(box.width, box.height) * 0.2, options: [])
    ctx.restoreGState()
    drawRim(ctx, shape, width: 5)
}

// MARK: Flattened icon

func fill(_ ctx: CGContext, _ path: CGPath, _ color: CGColor) {
    ctx.addPath(path)
    ctx.setFillColor(color)
    ctx.fillPath()
}


let flat = newContext()
drawBackground(flat)
drawGlass(flat, shape: imageFile.outline, tint: 0.16, shadow: 0.22)
fill(flat, imageFile.dogEar, white(0.5))
fill(flat, imageMountains(), white(0.7))
drawMolten(flat, imageSun(), glow: 0.3)
drawGlass(flat, shape: pdfFile.outline, tint: 0.26)
fill(flat, pdfFile.dogEar, white(0.6))
fill(flat, pdfLines(), white(0.92))
drawMolten(flat, bigDrop)
// Hairline edge on the icon body, as on system icons.
flat.saveGState()
flat.addPath(squircle())
flat.clip()
flat.addPath(squircle())
flat.setLineWidth(5)
flat.setStrokeColor(white(0.28))
flat.strokePath()
flat.restoreGState()

try! FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
writePNG(flat.makeImage()!, outDir.appendingPathComponent("icon.png"))

// MARK: Icon Composer bundle (the system renders the glass itself from these flat layers)

let bundle = outDir.appendingPathComponent("AppIcon.icon")
let assets = bundle.appendingPathComponent("Assets")
try? FileManager.default.removeItem(at: bundle)
try! FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)

func layer(_ name: String, _ draw: (CGContext) -> Void) {
    let ctx = newContext()
    draw(ctx)
    writePNG(ctx.makeImage()!, assets.appendingPathComponent(name))
}
/// Molten layers carry their own hot-to-cool gradient; the system adds the glass on top.
func fillMolten(_ ctx: CGContext, _ path: CGPath) {
    let box = path.boundingBoxOfPath
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let g = CGGradient(colorsSpace: space, colors: [rgb(0xFFC65C), rgb(0xFF8A2A), rgb(0xE85A1E)] as CFArray,
                       locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(g, start: CGPoint(x: box.midX, y: box.maxY), end: CGPoint(x: box.midX, y: box.minY), options: [])
    ctx.restoreGState()
}
layer("image-file.png") { fill($0, imageFile.outline, white(1)) }
layer("image-glyphs.png") {
    fill($0, imageFile.dogEar, white(0.55))
    fill($0, imageMountains(), rgb(0x8A8A8A))
}
layer("sun.png") { fillMolten($0, imageSun()) }
layer("pdf-file.png") { fill($0, pdfFile.outline, white(1)) }
layer("pdf-glyphs.png") {
    fill($0, pdfFile.dogEar, white(0.55))
    fill($0, pdfLines(), rgb(0x8A8A8A))
}
layer("drop.png") { fillMolten($0, bigDrop) }

let json = """
{
  "fill" : {
    "linear-gradient" : [
      "display-p3:0.64314,0.65490,0.68627,1.00000",
      "display-p3:0.20392,0.21176,0.23529,1.00000"
    ]
  },
  "groups" : [
    {
      "layers" : [
        { "image-name" : "drop.png", "name" : "drop", "glass" : true }
      ],
      "shadow" : { "kind" : "layer-color", "opacity" : 0.6 },
      "translucency" : { "enabled" : true, "value" : 0.2 }
    },
    {
      "layers" : [
        { "image-name" : "pdf-glyphs.png", "name" : "pdf-glyphs", "glass" : false },
        { "image-name" : "pdf-file.png", "name" : "pdf-file", "glass" : true }
      ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.5 },
      "translucency" : { "enabled" : true, "value" : 0.4 }
    },
    {
      "layers" : [
        { "image-name" : "sun.png", "name" : "sun", "glass" : false },
        { "image-name" : "image-glyphs.png", "name" : "image-glyphs", "glass" : false },
        { "image-name" : "image-file.png", "name" : "image-file", "glass" : true, "opacity" : 0.75 }
      ],
      "shadow" : { "kind" : "neutral", "opacity" : 0.4 },
      "translucency" : { "enabled" : true, "value" : 0.55 }
    }
  ],
  "supported-platforms" : {
    "squares" : [ "macOS" ]
  }
}
"""
try! json.write(to: bundle.appendingPathComponent("icon.json"), atomically: true, encoding: .utf8)
