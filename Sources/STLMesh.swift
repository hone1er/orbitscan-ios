// SPDX-License-Identifier: MPL-2.0
import Foundation
import simd

/// A 3D model read from an STL file: three corners per triangle, in millimetres with Z up.
struct STLMesh {
    enum Failure: LocalizedError {
        case notAModel

        var errorDescription: String? { "This file is not a 3D model the app can show." }
    }

    let corners: [SIMD3<Float>]
    /// One per corner. Every corner of a triangle has the same one, so flat faces look flat.
    let normals: [SIMD3<Float>]
    let low: SIMD3<Float>
    let high: SIMD3<Float>

    var triangleCount: Int { corners.count / 3 }
    var center: SIMD3<Float> { (low + high) / 2 }
    var radius: Float { max(simd_length(high - low) / 2, 0.001) }

    private static let headerSize = 84
    private static let triangleSize = 50

    init(data: Data) throws {
        var corners: [SIMD3<Float>] = []
        let claimed = data.count >= Self.headerSize
            ? Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self).littleEndian })
            : 0
        // The length decides: some binary files also start with the word "solid".
        if claimed > 0, data.count == Self.headerSize + claimed * Self.triangleSize {
            corners.reserveCapacity(claimed * 3)
            data.withUnsafeBytes { bytes in
                for triangle in 0..<claimed {
                    let start = Self.headerSize + triangle * Self.triangleSize + 12
                    for corner in 0..<3 {
                        let at = start + corner * 12
                        corners.append(SIMD3(
                            Self.float(bytes, at), Self.float(bytes, at + 4), Self.float(bytes, at + 8)
                        ))
                    }
                }
            }
        } else if data.prefix(5) == Data("solid".utf8), let text = String(data: data, encoding: .utf8) {
            for line in text.split(whereSeparator: \.isNewline) {
                let words = line.split(separator: " ", omittingEmptySubsequences: true)
                guard words.count == 4, words[0].trimmingCharacters(in: .whitespaces) == "vertex",
                      let x = Float(words[1]), let y = Float(words[2]), let z = Float(words[3].trimmingCharacters(in: .whitespaces))
                else { continue }
                corners.append(SIMD3(x, y, z))
            }
        }
        guard corners.count >= 3, corners.count % 3 == 0,
              corners.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.z.isFinite }) else { throw Failure.notAModel }

        var normals: [SIMD3<Float>] = []
        normals.reserveCapacity(corners.count)
        var low = corners[0], high = corners[0]
        for start in stride(from: 0, to: corners.count, by: 3) {
            let (a, b, c) = (corners[start], corners[start + 1], corners[start + 2])
            let cross = simd_cross(b - a, c - a)
            let length = simd_length(cross)
            let normal = length > 0 ? cross / length : SIMD3<Float>(0, 0, 1)
            normals.append(contentsOf: [normal, normal, normal])
            low = simd_min(low, simd_min(a, simd_min(b, c)))
            high = simd_max(high, simd_max(a, simd_max(b, c)))
        }
        self.corners = corners
        self.normals = normals
        self.low = low
        self.high = high
    }

    private static func float(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Float {
        Float(bitPattern: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian)
    }
}
