import Foundation
import ARKit
import RealityKit
import Metal
import simd

enum MeshViewMode: Int, CaseIterable, Identifiable {
    case wireframe = 0
    case xrayGlow = 2
    case minimal = 3

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .wireframe: return "Wireframe"
        case .xrayGlow: return "X-Ray Glow"
        case .minimal: return "Minimal"
        }
    }

    var chipTitle: String {
        switch self {
        case .wireframe: return "View: Wire"
        case .xrayGlow: return "View: X-Ray"
        case .minimal: return "View: Minimal"
        }
    }

    func next() -> MeshViewMode {
        let all = MeshViewMode.allCases
        guard let idx = all.firstIndex(of: self), !all.isEmpty else { return .wireframe }
        return all[(idx + 1) % all.count]
    }

    /// Maps persisted values, including the retired Solid Shaded mode (raw 1).
    static func fromPersisted(_ raw: Int) -> MeshViewMode {
        if raw == 1 { return .xrayGlow }
        return MeshViewMode(rawValue: raw) ?? .wireframe
    }
}

enum BLEFilterMode: Int, CaseIterable, Identifiable {
    case all = 0
    case apple = 1
    case roomPulse = 2

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .apple: return "Apple"
        case .roomPulse: return "RoomPulse"
        }
    }

    var chipTitle: String { "Filter: \(title)" }

    func next() -> BLEFilterMode {
        BLEFilterMode(rawValue: (rawValue + 1) % BLEFilterMode.allCases.count) ?? .all
    }
}

enum LiDARMeshGeometry {
    static func triangleMesh(from geometry: ARMeshGeometry) -> MeshResource? {
        let positions = vertexPositions(geometry.vertices)
        guard !positions.isEmpty else { return nil }
        let indices = faceIndices(geometry.faces)
        guard indices.count >= 3 else { return nil }

        var descriptor = MeshDescriptor(name: "rp-lidar-solid")
        descriptor.positions = MeshBuffers.Positions(positions)
        if geometry.normals.count == positions.count {
            descriptor.normals = MeshBuffers.Normals(vertexPositions(geometry.normals))
        }
        descriptor.primitives = .triangles(indices)
        return try? MeshResource.generate(from: [descriptor])
    }

    static func wireframeMesh(from geometry: ARMeshGeometry) -> MeshResource? {
        let positions = vertexPositions(geometry.vertices)
        guard !positions.isEmpty else { return nil }
        let indices = faceIndices(geometry.faces)
        guard indices.count >= 3 else { return nil }

        var edges = Set<UInt64>()
        var i = 0
        while i + 2 < indices.count {
            addEdge(&edges, indices[i], indices[i + 1])
            addEdge(&edges, indices[i + 1], indices[i + 2])
            addEdge(&edges, indices[i + 2], indices[i])
            i += 3
        }

        var wirePositions: [SIMD3<Float>] = []
        var wireIndices: [UInt32] = []
        wirePositions.reserveCapacity(edges.count * 4)
        wireIndices.reserveCapacity(edges.count * 6)

        let halfWidth: Float = 0.0035
        for key in edges {
            let aIndex = Int(key >> 32)
            let bIndex = Int(key & 0xffff_ffff)
            guard aIndex < positions.count, bIndex < positions.count else { continue }
            let a = positions[aIndex]
            let b = positions[bIndex]
            var dir = b - a
            let len = simd_length(dir)
            guard len > 0.0008 else { continue }
            dir /= len
            var up = SIMD3<Float>(0, 1, 0)
            if abs(simd_dot(dir, up)) > 0.92 { up = SIMD3<Float>(1, 0, 0) }
            let side = simd_normalize(simd_cross(dir, up)) * halfWidth
            let base = UInt32(wirePositions.count)
            wirePositions.append(a + side)
            wirePositions.append(a - side)
            wirePositions.append(b + side)
            wirePositions.append(b - side)
            wireIndices.append(contentsOf: [base, base + 1, base + 2, base + 1, base + 3, base + 2])
            if wirePositions.count > 48_000 { break }
        }

        guard wireIndices.count >= 3 else { return nil }
        var descriptor = MeshDescriptor(name: "rp-lidar-wire")
        descriptor.positions = MeshBuffers.Positions(wirePositions)
        descriptor.primitives = .triangles(wireIndices)
        return try? MeshResource.generate(from: [descriptor])
    }

    private static func addEdge(_ edges: inout Set<UInt64>, _ a: UInt32, _ b: UInt32) {
        let lo = min(a, b)
        let hi = max(a, b)
        edges.insert((UInt64(lo) << 32) | UInt64(hi))
    }

    /// Sampled world-space vertices from a reconstructed mesh chunk, used as a static room baseline.
    static func sampledWorldPositions(from anchor: ARMeshAnchor, step: Int = 6) -> [SIMD3<Float>] {
        let source = anchor.geometry.vertices
        guard source.count > 0 else { return [] }
        let strideN = max(step, 1)
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(max(source.count / strideN, 1))
        let base = source.buffer.contents()
        let transform = anchor.transform
        var i = 0
        while i < source.count {
            let ptr = base.advanced(by: source.offset + source.stride * i)
            let x = ptr.loadUnaligned(fromByteOffset: 0, as: Float.self)
            let y = ptr.loadUnaligned(fromByteOffset: 4, as: Float.self)
            let z = ptr.loadUnaligned(fromByteOffset: 8, as: Float.self)
            if x.isFinite, y.isFinite, z.isFinite {
                let world = transform * SIMD4<Float>(x, y, z, 1)
                if world.x.isFinite, world.y.isFinite, world.z.isFinite {
                    out.append(SIMD3<Float>(world.x, world.y, world.z))
                }
            }
            i += strideN
        }
        return out
    }

    private static func vertexPositions(_ source: ARGeometrySource) -> [SIMD3<Float>] {
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(source.count)
        let base = source.buffer.contents()
        for i in 0..<source.count {
            let ptr = base.advanced(by: source.offset + source.stride * i)
            let x = ptr.loadUnaligned(fromByteOffset: 0, as: Float.self)
            let y = ptr.loadUnaligned(fromByteOffset: 4, as: Float.self)
            let z = ptr.loadUnaligned(fromByteOffset: 8, as: Float.self)
            out.append(SIMD3<Float>(x, y, z))
        }
        return out
    }

    private static func faceIndices(_ faces: ARGeometryElement) -> [UInt32] {
        let count = faces.count * faces.indexCountPerPrimitive
        var out: [UInt32] = []
        out.reserveCapacity(count)
        let base = faces.buffer.contents()
        if faces.bytesPerIndex == 4 {
            for i in 0..<count {
                out.append(base.advanced(by: i * 4).loadUnaligned(as: UInt32.self))
            }
        } else {
            for i in 0..<count {
                out.append(UInt32(base.advanced(by: i * 2).loadUnaligned(as: UInt16.self)))
            }
        }
        return out
    }
}
