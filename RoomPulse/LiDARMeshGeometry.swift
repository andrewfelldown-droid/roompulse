import Foundation
import UIKit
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

/// One RealityKit mesh part plus the vivid color that part should render with.
struct LiDARColoredMeshPart {
    let color: UIColor
    let mesh: MeshResource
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

    /// Solid LiDAR triangles split into classification / rainbow color buckets.
    static func rainbowSolidParts(from geometry: ARMeshGeometry) -> [LiDARColoredMeshPart] {
        let positions = vertexPositions(geometry.vertices)
        guard !positions.isEmpty else { return [] }
        let indices = faceIndices(geometry.faces)
        guard indices.count >= 3 else { return [] }
        let classes = faceClassifications(geometry)
        let vertexNormals = geometry.normals.count == positions.count ? vertexPositions(geometry.normals) : []

        var buckets: [MeshColorKey: (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32])] = [:]
        var face = 0
        var i = 0
        while i + 2 < indices.count {
            let ia = Int(indices[i])
            let ib = Int(indices[i + 1])
            let ic = Int(indices[i + 2])
            i += 3
            guard ia < positions.count, ib < positions.count, ic < positions.count else {
                face += 1
                continue
            }
            let a = positions[ia]
            let b = positions[ib]
            let c = positions[ic]
            let normal = faceNormal(a, b, c, vertexNormals: vertexNormals, ia: ia, ib: ib, ic: ic)
            let classification = classification(at: face, in: classes)
            let key = colorKey(classification: classification, normal: normal)
            var bucket = buckets[key] ?? (positions: [], normals: [], indices: [])
            let base = UInt32(bucket.positions.count)
            bucket.positions.append(contentsOf: [a, b, c])
            bucket.normals.append(contentsOf: [normal, normal, normal])
            bucket.indices.append(contentsOf: [base, base + 1, base + 2])
            buckets[key] = bucket
            face += 1
        }

        return meshParts(from: buckets, namePrefix: "rp-lidar-solid")
    }

    /// Wireframe LiDAR triangles split into classification / rainbow color buckets.
    static func rainbowWireframeParts(from geometry: ARMeshGeometry) -> [LiDARColoredMeshPart] {
        let positions = vertexPositions(geometry.vertices)
        guard !positions.isEmpty else { return [] }
        let indices = faceIndices(geometry.faces)
        guard indices.count >= 3 else { return [] }
        let classes = faceClassifications(geometry)
        let vertexNormals = geometry.normals.count == positions.count ? vertexPositions(geometry.normals) : []

        var edgeKeys: [UInt64: MeshColorKey] = [:]
        var face = 0
        var i = 0
        while i + 2 < indices.count {
            let ia = indices[i]
            let ib = indices[i + 1]
            let ic = indices[i + 2]
            i += 3
            let a = Int(ia)
            let b = Int(ib)
            let c = Int(ic)
            guard a < positions.count, b < positions.count, c < positions.count else {
                face += 1
                continue
            }
            let normal = faceNormal(positions[a], positions[b], positions[c], vertexNormals: vertexNormals, ia: a, ib: b, ic: c)
            let classification = classification(at: face, in: classes)
            let key = colorKey(classification: classification, normal: normal)
            assignEdge(&edgeKeys, ia, ib, key)
            assignEdge(&edgeKeys, ib, ic, key)
            assignEdge(&edgeKeys, ic, ia, key)
            face += 1
        }

        var buckets: [MeshColorKey: (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32])] = [:]
        let halfWidth: Float = 0.0035
        var emittedVertices = 0
        for (edge, key) in edgeKeys {
            let aIndex = Int(edge >> 32)
            let bIndex = Int(edge & 0xffff_ffff)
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
            var bucket = buckets[key] ?? (positions: [], normals: [], indices: [])
            let base = UInt32(bucket.positions.count)
            let cross = simd_cross(dir, side)
            let n = simd_length(cross) > 1e-5 ? simd_normalize(cross) : SIMD3<Float>(0, 1, 0)
            bucket.positions.append(a + side)
            bucket.positions.append(a - side)
            bucket.positions.append(b + side)
            bucket.positions.append(b - side)
            bucket.normals.append(contentsOf: [n, n, n, n])
            bucket.indices.append(contentsOf: [base, base + 1, base + 2, base + 1, base + 3, base + 2])
            buckets[key] = bucket
            emittedVertices += 4
            if emittedVertices > 48_000 { break }
        }

        return meshParts(from: buckets, namePrefix: "rp-lidar-wire")
    }

    static func color(for key: MeshColorKey) -> UIColor {
        switch key {
        case .classified(let raw):
            switch ARMeshClassification(rawValue: raw) ?? .none {
            case .wall: return UIColor(red: 0.12, green: 0.52, blue: 1.00, alpha: 1)
            case .floor: return UIColor(red: 0.18, green: 1.00, blue: 0.32, alpha: 1)
            case .ceiling: return UIColor(red: 0.22, green: 0.88, blue: 1.00, alpha: 1)
            case .table: return UIColor(red: 1.00, green: 0.92, blue: 0.12, alpha: 1)
            case .seat: return UIColor(red: 1.00, green: 0.52, blue: 0.08, alpha: 1)
            case .window: return UIColor(red: 0.96, green: 0.22, blue: 1.00, alpha: 1)
            case .door: return UIColor(red: 1.00, green: 0.18, blue: 0.28, alpha: 1)
            case .none: return UIColor(red: 0.95, green: 0.95, blue: 0.98, alpha: 1)
            @unknown default: return UIColor(red: 0.95, green: 0.95, blue: 0.98, alpha: 1)
            }
        case .rainbow(let bucket):
            let hue = CGFloat(bucket) / 12.0
            return UIColor(hue: hue, saturation: 0.96, brightness: 1.0, alpha: 1)
        }
    }

    private static func addEdge(_ edges: inout Set<UInt64>, _ a: UInt32, _ b: UInt32) {
        let lo = min(a, b)
        let hi = max(a, b)
        edges.insert((UInt64(lo) << 32) | UInt64(hi))
    }

    private static func assignEdge(_ edges: inout [UInt64: MeshColorKey], _ a: UInt32, _ b: UInt32, _ key: MeshColorKey) {
        let lo = min(a, b)
        let hi = max(a, b)
        let packed = (UInt64(lo) << 32) | UInt64(hi)
        if let existing = edges[packed] {
            edges[packed] = preferredKey(existing, key)
        } else {
            edges[packed] = key
        }
    }

    private static func preferredKey(_ lhs: MeshColorKey, _ rhs: MeshColorKey) -> MeshColorKey {
        switch (lhs, rhs) {
        case (.classified, .rainbow): return lhs
        case (.rainbow, .classified): return rhs
        default: return lhs
        }
    }

    private static func meshParts(
        from buckets: [MeshColorKey: (positions: [SIMD3<Float>], normals: [SIMD3<Float>], indices: [UInt32])],
        namePrefix: String
    ) -> [LiDARColoredMeshPart] {
        var parts: [LiDARColoredMeshPart] = []
        parts.reserveCapacity(buckets.count)
        let ordered = buckets.keys.sorted { lhs, rhs in
            lhs.sortIndex < rhs.sortIndex
        }
        for key in ordered {
            guard let bucket = buckets[key], bucket.indices.count >= 3, !bucket.positions.isEmpty else { continue }
            var descriptor = MeshDescriptor(name: "\(namePrefix)-\(key.sortIndex)")
            descriptor.positions = MeshBuffers.Positions(bucket.positions)
            if bucket.normals.count == bucket.positions.count {
                descriptor.normals = MeshBuffers.Normals(bucket.normals)
            }
            descriptor.primitives = .triangles(bucket.indices)
            if let mesh = try? MeshResource.generate(from: [descriptor]) {
                parts.append(LiDARColoredMeshPart(color: color(for: key), mesh: mesh))
            }
        }
        return parts
    }

    private static func faceClassifications(_ geometry: ARMeshGeometry) -> [UInt8] {
        guard let source = geometry.classification, source.count > 0 else { return [] }
        var out = [UInt8](repeating: 0, count: source.count)
        let base = source.buffer.contents()
        for i in 0..<source.count {
            let ptr = base.advanced(by: source.offset + source.stride * i)
            out[i] = ptr.loadUnaligned(as: UInt8.self)
        }
        return out
    }

    private static func classification(at face: Int, in classes: [UInt8]) -> ARMeshClassification {
        guard face >= 0, face < classes.count else { return .none }
        return ARMeshClassification(rawValue: Int(classes[face])) ?? .none
    }

    private static func colorKey(classification: ARMeshClassification, normal: SIMD3<Float>) -> MeshColorKey {
        if classification != .none {
            return .classified(classification.rawValue)
        }
        return .rainbow(rainbowBucket(for: normal))
    }

    private static func rainbowBucket(for normal: SIMD3<Float>) -> Int {
        let n = simd_length(normal) > 1e-4 ? simd_normalize(normal) : SIMD3<Float>(0, 1, 0)
        if n.y > 0.72 { return 4 }          // floor-like: lime
        if n.y < -0.72 { return 7 }         // ceiling-like: cyan/blue
        var yaw = atan2(n.x, n.z)
        if !yaw.isFinite { yaw = 0 }
        let wrapped = yaw < 0 ? yaw + 2 * Float.pi : yaw
        let bucket = Int((wrapped / (2 * Float.pi)) * 12) % 12
        return min(max(bucket, 0), 11)
    }

    private static func faceNormal(
        _ a: SIMD3<Float>,
        _ b: SIMD3<Float>,
        _ c: SIMD3<Float>,
        vertexNormals: [SIMD3<Float>],
        ia: Int,
        ib: Int,
        ic: Int
    ) -> SIMD3<Float> {
        if ia < vertexNormals.count, ib < vertexNormals.count, ic < vertexNormals.count {
            let avg = vertexNormals[ia] + vertexNormals[ib] + vertexNormals[ic]
            if simd_length(avg) > 1e-4 { return simd_normalize(avg) }
        }
        let n = simd_cross(b - a, c - a)
        if simd_length(n) > 1e-5 { return simd_normalize(n) }
        return SIMD3<Float>(0, 1, 0)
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

enum MeshColorKey: Hashable {
    case classified(Int)
    case rainbow(Int)

    var sortIndex: Int {
        switch self {
        case .classified(let raw): return raw
        case .rainbow(let bucket): return 16 + bucket
        }
    }
}
