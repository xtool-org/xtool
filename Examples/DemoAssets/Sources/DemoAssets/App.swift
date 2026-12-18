import ExampleSupport
import SwiftUI
import UIKit

@main struct DemoApp: App {
    var body: some Scene {
        WindowGroup {
            Text("Hello, world!")
                .task {
                    checkAssets()
                    Example.pass()
                }
        }
    }
}

/// Looks up assets from the compiled Assets.car through UIKit, the way an
/// app normally would.
@MainActor private func checkAssets() {
    let bundle = #bundle
    guard bundle.url(forResource: "Assets", withExtension: "car") != nil else {
        fatalError("Missing Assets.car in \(bundle.bundlePath)")
    }

    // Each scale of Dot is a different solid colour, so this also checks
    // that CoreUI picks the variant matching the display scale.
    for (scale, expected) in [(1.0, RGBA(255, 0, 0, 255)), (2.0, RGBA(0, 255, 0, 255)), (3.0, RGBA(0, 0, 255, 255))] {
        let traits = UITraitCollection(displayScale: scale)
        guard let dot = UIImage(named: "Dot", in: bundle, compatibleWith: traits) else {
            fatalError("Missing image Dot at \(scale)x")
        }
        guard dot.size == CGSize(width: 8, height: 8), dot.scale == scale else {
            fatalError("Dot at \(scale)x has size \(dot.size), scale \(dot.scale)")
        }
        let pixel = firstPixel(of: dot)
        guard pixel == expected else {
            fatalError("Dot at \(scale)x has colour \(pixel), expected \(expected)")
        }
    }

    guard let star = UIImage(named: "Icons/Star", in: bundle, compatibleWith: nil) else {
        fatalError("Missing namespaced image Icons/Star")
    }
    guard firstPixel(of: star) == RGBA(255, 255, 0, 255) else {
        fatalError("Icons/Star has colour \(firstPixel(of: star))")
    }

    guard let brand = UIColor(named: "Brand", in: bundle, compatibleWith: nil) else {
        fatalError("Missing color Brand")
    }
    checkColor(brand, style: .light, expected: (1, 0.5, 0))
    checkColor(brand, style: .dark, expected: (0, 0.5, 1))

    print("Assets look good")
}

private struct RGBA: Equatable, CustomStringConvertible {
    var r, g, b, a: UInt8
    init(_ r: UInt8, _ g: UInt8, _ b: UInt8, _ a: UInt8) {
        (self.r, self.g, self.b, self.a) = (r, g, b, a)
    }
    var description: String { "(\(r), \(g), \(b), \(a))" }
}

private func firstPixel(of image: UIImage) -> RGBA {
    guard let cgImage = image.cgImage else { fatalError("Image has no CGImage") }
    var bytes = [UInt8](repeating: 0, count: 4)
    let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
        guard let context = CGContext(
            data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return true
    }
    guard drawn else { fatalError("Could not create a bitmap context") }
    return RGBA(bytes[0], bytes[1], bytes[2], bytes[3])
}

private func checkColor(_ color: UIColor, style: UIUserInterfaceStyle, expected: (CGFloat, CGFloat, CGFloat)) {
    let resolved = color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
    var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
    guard resolved.getRed(&r, green: &g, blue: &b, alpha: &a) else {
        fatalError("Brand (\(style.rawValue)) isn't an RGB colour: \(resolved)")
    }
    let close = abs(r - expected.0) < 0.01 && abs(g - expected.1) < 0.01 && abs(b - expected.2) < 0.01 && abs(a - 1) < 0.01
    guard close else {
        fatalError("Brand (\(style.rawValue)) is (\(r), \(g), \(b), \(a)), expected \(expected)")
    }
}
