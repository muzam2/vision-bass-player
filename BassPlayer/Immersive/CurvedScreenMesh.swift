#if os(visionOS)
import RealityKit
import simd

enum ScreenMesh {
    /// Flat screen facing +Z, optionally cropped along V (e.g. to trim letterbox bars for 2.39:1).
    static func flat(
        width: Float,
        height: Float,
        flipV: Bool = false,
        uvCropY: (min: Float, max: Float) = (0, 1),
        uvCropX: (min: Float, max: Float) = (0, 1)
    ) -> MeshResource {
        make(width: width, height: height, curvature: 0, flipV: flipV, segments: 2, uvCropY: uvCropY, uvCropX: uvCropX)
    }

    /// Cylindrically curved screen facing +Z, optionally cropped along U/V.
    static func curved(
        width: Float,
        height: Float,
        curvature: Float,
        flipV: Bool = false,
        segments: Int = 48,
        uvCropY: (min: Float, max: Float) = (0, 1),
        uvCropX: (min: Float, max: Float) = (0, 1)
    ) -> MeshResource {
        make(width: width, height: height, curvature: curvature, flipV: flipV, segments: segments, uvCropY: uvCropY, uvCropX: uvCropX)
    }

    /// A flat or cylindrically curved screen facing +Z (towards the viewer), centred at the origin.
    /// `curvature` 0 = flat; 1 = strongly curved (radius ≈ width). Aspect is width:height.
    /// `uvCropY` / `uvCropX` restrict the sampled texture range (default 0…1 = uncropped).
    static func make(
        width: Float,
        height: Float,
        curvature: Float,
        flipV: Bool = false,
        segments: Int = 48,
        uvCropY: (min: Float, max: Float) = (0, 1),
        uvCropX: (min: Float, max: Float) = (0, 1)
    ) -> MeshResource {
        let c = max(0, min(1, curvature))
        let vMin = max(0, min(1, uvCropY.min))
        let vMax = max(vMin, min(1, uvCropY.max))
        let uMin = max(0, min(1, uvCropX.min))
        let uMax = max(uMin, min(1, uvCropX.max))
        let cropped = vMin > 0.0001 || vMax < 0.9999 || uMin > 0.0001 || uMax < 0.9999
        if c < 0.01 && !flipV && !cropped {
            return .generatePlane(width: width, height: height)
        }
        let flat = c < 0.01
        // Arc of a cylinder with vertical axis. Radius shrinks as curvature grows.
        let radius = flat ? 1e6 : width / (0.25 + 2.0 * c)
        let arc = width / radius                       // total angle subtended
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []

        for i in 0...segments {
            let t = Float(i) / Float(segments)
            let a = (t - 0.5) * arc                    // −arc/2 … +arc/2
            let x = radius * sin(a)
            let z = radius * (1 - cos(a))              // edges bow towards the viewer (+Z)
            let u = uMin + t * (uMax - uMin)
            for j in 0...1 {
                let y = (Float(j) - 0.5) * height
                positions.append([x, y, z])
                normals.append([-sin(a), 0, cos(a)])   // towards the viewer
                let rawV = j == 0 ? vMin : vMax
                let v = flipV ? 1 - rawV : rawV
                uvs.append([u, v])
            }
        }
        for i in 0..<segments {
            let base = UInt32(i * 2)
            // Counter-clockwise as seen from the viewer (+Z) so the front face is not culled.
            indices += [base, base + 2, base + 1, base + 1, base + 2, base + 3]
        }
        var d = MeshDescriptor(name: "curvedScreen")
        d.positions = MeshBuffer(positions)
        d.normals = MeshBuffer(normals)
        d.textureCoordinates = MeshBuffer(uvs)
        d.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [d])) ?? .generatePlane(width: width, height: height)
    }
}
#endif

#if os(visionOS)
extension ScreenMesh {
    /// Equirectangular VR mesh seen from inside: a full sphere (360°) or the front hemisphere
    /// (180°). `u` runs left→right across the longitude span, `v` bottom→top. Faces point inward.
    static func makeVR(radius: Float, fullSphere: Bool, flipV: Bool = false, segments: Int = 96, rings: Int = 48) -> MeshResource {
        var positions: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        var uvs: [SIMD2<Float>] = []
        var indices: [UInt32] = []
        let lonSpan: Float = fullSphere ? 2 * .pi : .pi
        for r in 0...rings {
            let v = Float(r) / Float(rings)                 // 0 bottom … 1 top
            let lat = (v - 0.5) * .pi                       // −π/2 … +π/2
            for c in 0...segments {
                let u = Float(c) / Float(segments)
                // Longitude: centre of the span looks down −Z (straight ahead).
                let lon = (u - 0.5) * lonSpan
                let x = radius * cos(lat) * sin(lon)
                let y = radius * sin(lat)
                let z = -radius * cos(lat) * cos(lon)
                positions.append([x, y, z])
                normals.append(-simd_normalize(SIMD3<Float>(x, y, z)))
                uvs.append([u, flipV ? 1 - v : v])
            }
        }
        let stride = UInt32(segments + 1)
        for r in 0..<rings {
            for c in 0..<segments {
                let a = UInt32(r) * stride + UInt32(c)
                let b = a + 1
                let d = a + stride
                let e = d + 1
                // Inward-facing winding (viewer is inside the sphere).
                indices += [a, b, d, b, e, d]
            }
        }
        var desc = MeshDescriptor(name: fullSphere ? "vr360" : "vr180")
        desc.positions = MeshBuffer(positions)
        desc.normals = MeshBuffer(normals)
        desc.textureCoordinates = MeshBuffer(uvs)
        desc.primitives = .triangles(indices)
        return (try? MeshResource.generate(from: [desc])) ?? .generateSphere(radius: radius)
    }
}
#endif
