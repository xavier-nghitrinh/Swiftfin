//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//

import SwiftUI
import UIKit

/// Picks two bright colors from a song's thumbnail, used to tint the waveform.
@MainActor
final class MyTubeThumbnailPalette: ObservableObject {

    static let fallback: [Color] = [Color(red: 1.0, green: 0.25, blue: 0.3), Color(red: 1.0, green: 0.6, blue: 0.3)]

    @Published
    private(set) var colors: [Color] = MyTubeThumbnailPalette.fallback

    private var cache: [String: [Color]] = [:]

    func load(imagePath: String?) async {
        guard let imagePath, !imagePath.isEmpty else {
            colors = Self.fallback
            return
        }

        if let cached = cache[imagePath] {
            colors = cached
            return
        }

        colors = Self.fallback

        guard let image = await Self.image(for: imagePath),
              !Task.isCancelled,
              let palette = Self.palette(from: image) else { return }

        if cache.count >= 50 { cache.removeAll() }
        cache[imagePath] = palette
        colors = palette
    }

    private static func image(for path: String) async -> UIImage? {
        if path.hasPrefix("data:image/"), let comma = path.firstIndex(of: ",") {
            let encoded = String(path[path.index(after: comma)...])
            return Data(base64Encoded: encoded, options: .ignoreUnknownCharacters).flatMap { UIImage(data: $0) }
        }

        guard let url = MyTubeClient.shared.resolve(path),
              let (data, _) = try? await URLSession.shared.data(from: url) else { return nil }
        return UIImage(data: data)
    }

    /// Averages the image with the colorful pixels counting most, then lifts it so it glows on a dark screen.
    private static func palette(from image: UIImage) -> [Color]? {
        guard let cgImage = image.cgImage else { return nil }

        let size = 16
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: size,
                height: size,
                bitsPerComponent: 8,
                bytesPerRow: size * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }

            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))
            return true
        }
        guard drawn else { return nil }

        var red = 0.0
        var green = 0.0
        var blue = 0.0
        var total = 0.0

        for index in 0 ..< size * size {
            let r = Double(pixels[index * 4]) / 255
            let g = Double(pixels[index * 4 + 1]) / 255
            let b = Double(pixels[index * 4 + 2]) / 255
            let brightest = max(r, g, b)
            let saturation = brightest == 0 ? 0 : (brightest - min(r, g, b)) / brightest
            let weight = saturation * saturation * brightest + 0.01

            red += r * weight
            green += g * weight
            blue += b * weight
            total += weight
        }

        guard total > 0 else { return nil }

        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        UIColor(red: red / total, green: green / total, blue: blue / total, alpha: 1)
            .getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: nil)

        let vivid = min(max(saturation, 0.55), 1)
        let first = UIColor(hue: hue, saturation: vivid, brightness: 0.85, alpha: 1)
        let second = UIColor(hue: (hue + 0.08).truncatingRemainder(dividingBy: 1), saturation: vivid * 0.8, brightness: 1, alpha: 1)

        return [Color(first), Color(second)]
    }
}
