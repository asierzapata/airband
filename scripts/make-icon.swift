#!/usr/bin/env swift
// Regenerates Resources/AppIcon.icon, the layered Icon Composer document that
// actool compiles into Assets.car (Liquid Glass) and the AppIcon.icns fallback.
//
// Usage: swift scripts/make-icon.swift [path/to/AppIcon.icon]
//
// Layers (back to front):
//   - Background: "Aurora Glass", a full-bleed 1024x1024 diagonal blend from royal indigo through
//     electric blue to seafoam aqua, eased with a smootherstep curve and blended in OKLab so it
//     never bands or goes muddy, plus a faint deterministic grain. No squircle, rim or shadow is
//     baked in: macOS applies its own mask, rim lighting and shadow.
//   - Foreground glass group: the Airband waveform as a vector SVG (~53% of the icon), white,
//     with glass, specular, translucency and a neutral shadow so the system renders it as Liquid Glass.
//
// Dark appearance swaps in a deeper aurora and keeps the glyph white. ictool only honors the dark
// background when the layer uses image-name-specializations with a default entry, not image-name.
//
// Output is deterministic: running it twice produces byte-identical files.
import AppKit

let iconDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icon"
let assetsDir = "\(iconDir)/Assets"
try FileManager.default.createDirectory(atPath: assetsDir, withIntermediateDirectories: true)

let canvas = 1024

// MARK: - Color math (sRGB <-> OKLab)

struct RGB { var r, g, b: Double }

func srgbToLinear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func linearToSrgb(_ c: Double) -> Double {
    let v = max(0, min(1, c))
    return v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055
}

func toOKLab(_ c: RGB) -> (Double, Double, Double) {
    let r = srgbToLinear(c.r), g = srgbToLinear(c.g), b = srgbToLinear(c.b)
    let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
    let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
    let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
    return (
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s
    )
}

func fromOKLab(_ L: Double, _ a: Double, _ b: Double) -> RGB {
    let l = pow(L + 0.3963377774 * a + 0.2158037573 * b, 3)
    let m = pow(L - 0.1055613458 * a - 0.0638541728 * b, 3)
    let s = pow(L - 0.0894841775 * a - 1.2914855480 * b, 3)
    return RGB(
        r: linearToSrgb(4.0767416621 * l - 3.3077118913 * m + 0.2309699292 * s),
        g: linearToSrgb(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        b: linearToSrgb(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s)
    )
}

/// Smootherstep: zero first and second derivative at both ends, so stops blend without visible seams.
func ease(_ t: Double) -> Double {
    let x = max(0, min(1, t))
    return x * x * x * (x * (x * 6 - 15) + 10)
}

struct Stop { let at: Double; let color: RGB }

func sample(_ stops: [Stop], _ t: Double) -> (Double, Double, Double) {
    let x = max(stops.first!.at, min(stops.last!.at, t))
    for i in 0..<(stops.count - 1) where x <= stops[i + 1].at {
        let a = stops[i], b = stops[i + 1]
        let local = ease((x - a.at) / (b.at - a.at))
        let la = toOKLab(a.color), lb = toOKLab(b.color)
        return (la.0 + (lb.0 - la.0) * local, la.1 + (lb.1 - la.1) * local, la.2 + (lb.2 - la.2) * local)
    }
    return toOKLab(stops.last!.color)
}

/// Deterministic hash -> [0, 1).
func hash(_ x: Int, _ y: Int, _ seed: UInt64) -> Double {
    var h = UInt64(bitPattern: Int64(x &* 73_856_093 ^ y &* 19_349_663)) ^ seed
    h = (h ^ (h >> 33)) &* 0xff51afd7ed558ccd
    h = (h ^ (h >> 33)) &* 0xc4ceb9fe1a85ec53
    h ^= h >> 33
    return Double(h >> 11) / Double(1 << 53)
}

// MARK: - Aurora Glass background

struct AuroraStyle {
    let name: String
    let stops: [Stop]
    /// Brightness lift behind the glyph (OKLab L units).
    let centerLift: Double
    let grain: Double
}

let lightAurora = AuroraStyle(
    name: "aurora.png",
    stops: [
        Stop(at: 0.00, color: RGB(r: 0.16, g: 0.10, b: 0.46)), // deep royal indigo
        Stop(at: 0.22, color: RGB(r: 0.23, g: 0.17, b: 0.70)), // indigo-violet
        Stop(at: 0.52, color: RGB(r: 0.10, g: 0.43, b: 0.97)), // luminous electric blue
        Stop(at: 0.80, color: RGB(r: 0.07, g: 0.70, b: 0.86)), // cyan
        Stop(at: 1.00, color: RGB(r: 0.20, g: 0.89, b: 0.76))  // seafoam aqua
    ],
    centerLift: 0.035,
    grain: 0.006
)

let darkAurora = AuroraStyle(
    name: "aurora-dark.png",
    stops: [
        Stop(at: 0.00, color: RGB(r: 0.07, g: 0.05, b: 0.22)),
        Stop(at: 0.24, color: RGB(r: 0.12, g: 0.08, b: 0.38)),
        Stop(at: 0.54, color: RGB(r: 0.05, g: 0.22, b: 0.58)),
        Stop(at: 0.82, color: RGB(r: 0.03, g: 0.38, b: 0.50)),
        Stop(at: 1.00, color: RGB(r: 0.08, g: 0.52, b: 0.46))
    ],
    centerLift: 0.025,
    grain: 0.006
)

func renderAurora(_ style: AuroraStyle) throws {
    let n = canvas
    var bytes = [UInt8](repeating: 0, count: n * n * 4)
    for y in 0..<n {
        // y = 0 is the top row of the PNG.
        let v = (Double(y) + 0.5) / Double(n)
        for x in 0..<n {
            let u = (Double(x) + 0.5) / Double(n)
            // Diagonal from top-left to bottom-right, with a gentle low-frequency warp so it reads as
            // a soft mesh instead of a flat ramp. Amplitudes are small enough to never fold back.
            var t = (u * 0.58 + v * 0.42)
            t += 0.045 * sin(u * .pi * 1.3 + v * .pi * 0.7)
            t += 0.030 * sin(v * .pi * 1.9 - u * .pi * 0.6 + 0.8)
            t = (t - 0.02) / 0.98

            var (L, a, b) = sample(style.stops, t)

            // Soft, wide luminance lift just above center so the glass glyph has light to refract.
            let dx = u - 0.5, dy = v - 0.44
            let r2 = (dx * dx + dy * dy) / (0.42 * 0.42)
            L += style.centerLift * exp(-r2 * 1.6)
            // Ease the far corners down slightly so no corner hotspots.
            let cx = u - 0.5, cy = v - 0.5
            L -= 0.018 * ease(min(1, (cx * cx + cy * cy) / 0.5))

            // Triangular-distributed grain also acts as dither against 8-bit banding.
            let noise = (hash(x, y, 0xA1B2) + hash(x, y, 0x5EED) - 1.0) * style.grain
            L += noise

            let rgb = fromOKLab(L, a, b)
            let i = (y * n + x) * 4
            bytes[i] = UInt8(max(0, min(255, (rgb.r * 255).rounded())))
            bytes[i + 1] = UInt8(max(0, min(255, (rgb.g * 255).rounded())))
            bytes[i + 2] = UInt8(max(0, min(255, (rgb.b * 255).rounded())))
            bytes[i + 3] = 255
        }
    }

    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: n, pixelsHigh: n,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: n * 4, bitsPerPixel: 32
    )!
    bytes.withUnsafeBufferPointer { src in
        rep.bitmapData!.update(from: src.baseAddress!, count: src.count)
    }
    let srgbRep = rep.retagging(with: .sRGB)!
    let png = srgbRep.representation(using: .png, properties: [:])!
    try png.write(to: URL(fileURLWithPath: "\(assetsDir)/\(style.name)"))
}

// MARK: - Waveform glyph

/// Seven rounded bars, ~53% of the icon wide and tall, centered.
func waveformSVG() -> String {
    let heights: [Double] = [0.36, 0.64, 1.0, 0.74, 0.90, 0.56, 0.32]
    let extent = 0.53 * Double(canvas)
    let gapRatio = 0.5
    let barWidth = extent / (Double(heights.count) + gapRatio * Double(heights.count - 1))
    let gap = barWidth * gapRatio
    let originX = (Double(canvas) - extent) / 2
    let midY = Double(canvas) / 2

    var rects: [String] = []
    for (i, h) in heights.enumerated() {
        let height = max(barWidth, extent * h)
        let x = originX + Double(i) * (barWidth + gap)
        let y = midY - height / 2
        rects.append(String(
            format: "  <rect x=\"%.2f\" y=\"%.2f\" width=\"%.2f\" height=\"%.2f\" rx=\"%.2f\"/>",
            x, y, barWidth, height, barWidth / 2
        ))
    }
    return """
    <svg xmlns="http://www.w3.org/2000/svg" width="\(canvas)" height="\(canvas)" viewBox="0 0 \(canvas) \(canvas)">
    <g fill="#FFFFFF">
    \(rects.joined(separator: "\n"))
    </g>
    </svg>

    """
}

// MARK: - icon.json

let iconJSON = """
{
  "fill" : {
    "solid" : "srgb:0.10000,0.20000,0.62000,1.00000"
  },
  "groups" : [
    {
      "layers" : [
        {
          "fill-specializations" : [
            {
              "value" : {
                "solid" : "srgb:1.00000,1.00000,1.00000,1.00000"
              }
            },
            {
              "appearance" : "dark",
              "value" : {
                "solid" : "srgb:1.00000,1.00000,1.00000,1.00000"
              }
            }
          ],
          "glass" : true,
          "image-name" : "waveform.svg",
          "name" : "Waveform",
          "position" : {
            "scale" : 1,
            "translation-in-points" : [0, 0]
          }
        }
      ],
      "name" : "Glyph",
      "shadow" : {
        "kind" : "neutral",
        "opacity" : 0.5
      },
      "specular" : true,
      "translucency" : {
        "enabled" : true,
        "value" : 0.35
      }
    },
    {
      "layers" : [
        {
          "glass" : false,
          "image-name-specializations" : [
            {
              "value" : "aurora.png"
            },
            {
              "appearance" : "dark",
              "value" : "aurora-dark.png"
            }
          ],
          "name" : "Aurora",
          "position" : {
            "scale" : 1,
            "translation-in-points" : [0, 0]
          }
        }
      ],
      "name" : "Background",
      "shadow" : {
        "kind" : "none",
        "opacity" : 0
      },
      "translucency" : {
        "enabled" : false,
        "value" : 0
      }
    }
  ],
  "supported-platforms" : {
    "squares" : ["macOS"]
  }
}

"""

try renderAurora(lightAurora)
try renderAurora(darkAurora)
try waveformSVG().write(toFile: "\(assetsDir)/waveform.svg", atomically: true, encoding: .utf8)
try iconJSON.write(toFile: "\(iconDir)/icon.json", atomically: true, encoding: .utf8)
print("Wrote \(iconDir)")
