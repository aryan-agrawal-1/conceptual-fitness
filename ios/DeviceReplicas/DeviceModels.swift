import Metal
import RealityKit
import SwiftUI
import UIKit

#if DEBUG
private struct MeshBuilder {
    private var positions: [SIMD3<Float>] = []
    private var normals: [SIMD3<Float>] = []
    private var uvs: [SIMD2<Float>] = []
    private var indices: [UInt32] = []

    var nextIndex: UInt32 { UInt32(positions.count) }

    mutating func addVertex(_ position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>) {
        positions.append(position)
        normals.append(normal)
        uvs.append(uv)
    }

    mutating func addTriangles(_ corners: UInt32...) {
        indices.append(contentsOf: corners)
    }

    var descriptor: MeshDescriptor {
        var descriptor = MeshDescriptor()
        descriptor.positions = MeshBuffers.Positions(positions)
        descriptor.normals = MeshBuffers.Normals(normals)
        descriptor.textureCoordinates = MeshBuffers.TextureCoordinates(uvs)
        descriptor.primitives = .triangles(indices)
        return descriptor
    }
}

enum MeshSweep {
    static func strip(path: [SIMD3<Float>], widthAxis: SIMD3<Float>, width: Float, thickness: Float) -> MeshDescriptor {
        let frames = sweepFrames(path: path, widthAxis: widthAxis)
        let lengths = arcLengths(path)
        let halfWidth = width / 2
        let halfThickness = thickness / 2
        var mesh = MeshBuilder()
        let faces: [(SIMD3<Float>, Float, Float, Float, Float)] = [
            (SIMD3(0, 1, 0), halfThickness, halfThickness, -halfWidth, halfWidth),
            (SIMD3(0, -1, 0), -halfThickness, -halfThickness, halfWidth, -halfWidth),
            (SIMD3(1, 0, 0), halfThickness, -halfThickness, halfWidth, halfWidth),
            (SIMD3(-1, 0, 0), -halfThickness, halfThickness, -halfWidth, -halfWidth),
        ]
        for face in faces {
            let base = mesh.nextIndex
            for (index, point) in path.enumerated() {
                let (normal, binormal) = frames[index]
                let faceNormal = normal * face.0.y + binormal * face.0.x
                let u = lengths[index] / max(width, 0.0001)
                mesh.addVertex(point + normal * face.1 + binormal * face.3, normal: faceNormal, uv: SIMD2(u, 0))
                mesh.addVertex(point + normal * face.2 + binormal * face.4, normal: faceNormal, uv: SIMD2(u, 1))
            }
            for step in 0..<(path.count - 1) {
                let a = base + UInt32(step * 2)
                mesh.addTriangles(a, a + 1, a + 2, a + 1, a + 3, a + 2)
            }
        }
        for (index, sign) in [(0, Float(-1)), (path.count - 1, Float(1))] {
            let (normal, binormal) = frames[index]
            let tangent = simd_normalize(simd_cross(normal, binormal)) * sign
            let base = mesh.nextIndex
            for corner in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                mesh.addVertex(
                    path[index] + normal * corner.1 * halfThickness + binormal * corner.0 * halfWidth,
                    normal: tangent, uv: SIMD2(0, 0)
                )
            }
            if sign > 0 {
                mesh.addTriangles(base, base + 2, base + 1, base, base + 3, base + 2)
            } else {
                mesh.addTriangles(base, base + 1, base + 2, base, base + 2, base + 3)
            }
        }
        return mesh.descriptor
    }

    static func roundedSlab(width: Float, height: Float, depth: Float, cornerRadius: Float, edgeRadius: Float, rings: Int = 10, cornerSteps: Int) -> MeshDescriptor {
        let edge = min(edgeRadius, depth / 2)
        let wall = depth / 2 - edge
        let inner = roundedRectOutline(width: width - edge * 2, height: height - edge * 2, radius: max(0.0001, cornerRadius - edge), steps: cornerSteps)
        var mesh = MeshBuilder()
        let outlineCount = inner.count
        let half = rings / 2
        let profile = (0...half).map { (-Float.pi / 2 + Float($0) / Float(half) * .pi / 2, -wall) }
            + (0...half).map { (Float($0) / Float(half) * .pi / 2, wall) }
        for (phi, lift) in profile {
            for point in inner {
                let normal = SIMD3(point.normal.x * cos(phi), point.normal.y * cos(phi), sin(phi))
                let position = SIMD3(point.position.x, point.position.y, lift) + normal * edge
                mesh.addVertex(position, normal: normal, uv: SIMD2(0.5 + position.x / width, 0.5 - position.y / height))
            }
        }
        for ring in 0..<(profile.count - 1) {
            for index in 0..<outlineCount {
                let next = (index + 1) % outlineCount
                let a = UInt32(ring * outlineCount + index)
                let b = UInt32(ring * outlineCount + next)
                let c = UInt32((ring + 1) * outlineCount + index)
                let d = UInt32((ring + 1) * outlineCount + next)
                mesh.addTriangles(a, b, c, b, d, c)
            }
        }
        for (z, sign) in [(depth / 2, Float(1)), (-depth / 2, Float(-1))] {
            let center = mesh.nextIndex
            mesh.addVertex(SIMD3(0, 0, z), normal: SIMD3(0, 0, sign), uv: SIMD2(0.5, 0.5))
            for point in inner {
                mesh.addVertex(
                    SIMD3(point.position.x, point.position.y, z), normal: SIMD3(0, 0, sign),
                    uv: SIMD2(0.5 + point.position.x / width, 0.5 - point.position.y / height)
                )
            }
            for index in 0..<UInt32(outlineCount) {
                let a = center + 1 + index
                let b = center + 1 + (index + 1) % UInt32(outlineCount)
                if sign > 0 {
                    mesh.addTriangles(center, a, b)
                } else {
                    mesh.addTriangles(center, b, a)
                }
            }
        }
        return mesh.descriptor
    }

    private static func roundedRectOutline(width: Float, height: Float, radius: Float, steps: Int) -> [(position: SIMD2<Float>, normal: SIMD2<Float>)] {
        let radius = min(radius, width / 2, height / 2)
        let corners: [(SIMD2<Float>, Float)] = [
            (SIMD2(width / 2 - radius, height / 2 - radius), 0),
            (SIMD2(-width / 2 + radius, height / 2 - radius), .pi / 2),
            (SIMD2(-width / 2 + radius, -height / 2 + radius), .pi),
            (SIMD2(width / 2 - radius, -height / 2 + radius), 3 * .pi / 2),
        ]
        var points: [(position: SIMD2<Float>, normal: SIMD2<Float>)] = []
        for (center, start) in corners {
            for step in 0...steps {
                let angle = start + Float(step) / Float(steps) * .pi / 2
                let normal = SIMD2(cos(angle), sin(angle))
                points.append((center + normal * radius, normal))
            }
        }
        return points
    }

    private static func sweepFrames(path: [SIMD3<Float>], widthAxis: SIMD3<Float>) -> [(SIMD3<Float>, SIMD3<Float>)] {
        path.indices.map { index in
            let tangent = simd_normalize(path[min(index + 1, path.count - 1)] - path[max(index - 1, 0)])
            let normal = simd_normalize(simd_cross(widthAxis, tangent))
            let binormal = simd_normalize(simd_cross(tangent, normal))
            return (normal, binormal)
        }
    }

    private static func arcLengths(_ path: [SIMD3<Float>]) -> [Float] {
        var lengths: [Float] = [0]
        for index in 1..<path.count {
            lengths.append(lengths[index - 1] + simd_distance(path[index], path[index - 1]))
        }
        return lengths
    }
}
#endif

struct DeviceReach: Component {
    var value: Float
}

struct PreparedDevices {
    var models: [DataSourceDevice: Entity] = [:]
    var lighting: Entity?
}

@MainActor
enum DeviceModels {
    private static var preparation: Task<PreparedDevices, Never>?
    private static let bakedName = "Devices"
    private static let lightingName = "lighting"

    @discardableResult
    static func prepare() -> Task<PreparedDevices, Never> {
        if let preparation { return preparation }
        let task = Task { @MainActor in
            var prepared = PreparedDevices()
            guard let url = Bundle.main.url(forResource: bakedName, withExtension: "reality"),
                  let baked = try? await Entity(contentsOf: url) else { return prepared }
            for device in DataSourceDevice.allCases {
                prepared.models[device] = baked.findEntity(named: device.rawValue)
            }
            prepared.lighting = baked.findEntity(named: lightingName)
            return prepared
        }
        preparation = task
        return task
    }

    static func stage() async -> Entity {
        let prepared = await prepare().value
        let stage = Entity()
        for (device, model) in prepared.models {
            let pivot = Entity()
            pivot.name = device.rawValue
            let copy = model.clone(recursive: true)
            let bounds = copy.visualBounds(relativeTo: nil)
            copy.position = -bounds.center
            pivot.components.set(DeviceReach(value: max(simd_length(bounds.extents) / 2, 0.01)))
            pivot.addChild(copy)
            stage.addChild(pivot)
        }
        stage.addChild(lighting(for: stage, light: prepared.lighting?.clone(recursive: true)))
        return stage
    }

    #if DEBUG
    static func bake() async {
        let root = Entity()
        for (device, model) in [(DataSourceDevice.appleWatch, await appleWatch()), (.fitbit, await fitbitAir())] {
            model.name = device.rawValue
            root.addChild(model)
        }
        let light = Entity()
        light.name = lightingName
        if let studio = studioEnvironment(), let environment = try? await EnvironmentResource(equirectangular: studio) {
            light.components.set(ImageBasedLightComponent(source: .single(environment), intensityExponent: 0.7))
        }
        root.addChild(light)
        let url = URL.documentsDirectory.appending(path: "\(bakedName).reality")
        do {
            try await root.write(to: url)
            print("Baked device models to \(url.path)")
        } catch {
            print("Baking device models failed: \(error)")
        }
    }

    private static func appleWatch() async -> Entity {
        let root = Entity()
        guard let url = Bundle.main.url(forResource: "AppleWatch", withExtension: "usdz"),
              let scene = try? await Entity(contentsOf: url) else { return root }
        root.addChild(scene)
        let glass = scene.findEntity(named: "screen_13") ?? scene
        let unscaled = glass.visualBounds(relativeTo: root)
        let scale = 0.0425 / max(unscaled.extents.x, unscaled.extents.y, 0.0001)
        scene.scale *= SIMD3(repeating: scale)
        scene.position *= scale

        let aluminium = metal(UIColor(red: 0.86, green: 0.87, blue: 0.88, alpha: 1), roughness: 0.34)
        let band = matte(UIColor(red: 0.87, green: 0.84, blue: 0.78, alpha: 1), roughness: 0.62)
        let crystal = glossy(UIColor(white: 0.015, alpha: 1))
        scene.visit { entity in
            guard var model = entity.components[ModelComponent.self] else { return }
            let lineage = entity.lineage
            model.materials = model.materials.map { material in
                if lineage.contains("strap") { return band }
                if lineage.contains("screen") { return crystal }
                guard let surface = material as? PhysicallyBasedMaterial else { return material }
                let lit = brightness(surface.emissiveColor.color) > 0.05
                return !lit && brightness(surface.baseColor.tint) > 0.3 ? aluminium : material
            }
            entity.components.set(model)
        }

        let face = glass.visualBounds(relativeTo: root)
        if let display = await displayMaterial() {
            let width = face.extents.x * 0.87
            let screen = ModelEntity(
                mesh: .generatePlane(width: width, height: face.extents.y * 0.89, cornerRadius: width * 0.21),
                materials: [display]
            )
            screen.position = [face.center.x, face.center.y, face.max.z + 0.00006]
            root.addChild(screen)
        }
        return root
    }

    private static func fitbitAir() async -> Entity {
        let root = Entity()
        let bandWidth: Float = 0.0182, bandThickness: Float = 0.0022
        let front: Float = 0.0221, halfLength: Float = 0.033, halfDepth: Float = 0.027, easing: Float = 0.0012
        let count = 110
        let loop: [SIMD3<Float>] = (0..<count).map { step in
            let angle = Float.pi / 2 - 0.6 + Float(step) / Float(count) * 2 * .pi
            let depth = halfDepth * sin(angle)
            let flattened = -easing * log(exp(-depth / easing) + exp(-front / easing))
            return SIMD3(0, halfLength * cos(angle), depth > 0 ? flattened : depth)
        }
        let buckleIndex = count - 3
        func outward(_ index: Int) -> SIMD3<Float> {
            let tangent = simd_normalize(loop[(index + 1) % loop.count] - loop[(index + loop.count - 1) % loop.count])
            let normal = SIMD3<Float>(0, tangent.z, -tangent.y)
            return simd_dot(normal, loop[index]) > 0 ? normal : -normal
        }
        let fabric = await woven()
        let trim = matte(UIColor(white: 0.035, alpha: 1), roughness: 0.7)
        let lift = bandThickness * 0.92
        let holderEnd = 22, tailLength = 30, ramp = 6
        func eased(_ value: Float) -> Float {
            let clamped = min(max(value, 0), 1)
            return clamped * clamped * (3 - 2 * clamped)
        }
        let band: [SIMD3<Float>] = ((holderEnd - 1)...(count + holderEnd + tailLength)).map { step in
            let leaving = eased(Float(step - holderEnd) / Float(ramp)) - 1
            let overlapping = eased(Float(step - count - holderEnd) / Float(ramp))
            return loop[step % count] + outward(step % count) * lift * (leaving + overlapping)
        }
        await root.addChild(model(MeshSweep.strip(path: band, widthAxis: [1, 0, 0], width: bandWidth, thickness: bandThickness), fabric))
        await root.addChild(model(MeshSweep.strip(path: Array(band.suffix(4)), widthAxis: [1, 0, 0], width: bandWidth + 0.0003, thickness: bandThickness * 1.08), trim))

        let frame = matte(UIColor(white: 0.055, alpha: 1), roughness: 0.6)
        let clasp = Entity()
        let clearance = bandThickness / 2 + 0.0011
        await clasp.addChild(model(
            MeshSweep.roundedSlab(width: bandWidth + 0.0036, height: 0.0036, depth: 0.0017, cornerRadius: 0.0017, edgeRadius: 0.0008, cornerSteps: 10),
            frame, at: [0, 0, clearance]
        ))
        await clasp.addChild(model(
            MeshSweep.roundedSlab(width: bandWidth + 0.0036, height: 0.0060, depth: 0.0024, cornerRadius: 0.0017, edgeRadius: 0.0008, cornerSteps: 10),
            frame, at: [0, -0.0014, -clearance - 0.0002]
        ))
        for side in [Float(-1), 1] {
            await clasp.addChild(model(
                MeshSweep.roundedSlab(width: 0.0016, height: 0.0034, depth: clearance * 2 + 0.0014, cornerRadius: 0.0007, edgeRadius: 0.0007, rings: 6, cornerSteps: 6),
                frame, at: [side * (bandWidth / 2 + 0.0010), 0, 0]
            ))
        }
        let claspNormal = outward(buckleIndex)
        clasp.orientation = simd_quatf(angle: atan2(-claspNormal.y, claspNormal.z) * 1.35, axis: [1, 0, 0])
        clasp.position = loop[buckleIndex]
        root.addChild(clasp)

        let inner = front - bandThickness / 2
        let holderDepth: Float = 0.0033
        await root.addChild(model(
            MeshSweep.roundedSlab(width: 0.0186, height: 0.0396, depth: holderDepth, cornerRadius: 0.0080, edgeRadius: 0.0010, cornerSteps: 18),
            frame, at: [0, 0, inner - holderDepth / 2]
        ))
        let reach: Float = 0.0038
        await root.addChild(model(
            MeshSweep.roundedSlab(width: 0.0152, height: 0.0349, depth: reach + 0.0012, cornerRadius: 0.0076, edgeRadius: 0.0012, rings: 12, cornerSteps: 18),
            matte(UIColor(white: 0.025, alpha: 1), roughness: 0.32), at: [0, 0, inner + 0.0012 - (reach + 0.0012) / 2]
        ))
        await root.addChild(model(
            MeshSweep.roundedSlab(width: 0.0118, height: 0.0306, depth: 0.0010, cornerRadius: 0.0059, edgeRadius: 0.0004, rings: 6, cornerSteps: 16),
            glossy(UIColor(white: 0.01, alpha: 1)), at: [0, 0, inner - reach + 0.00042]
        ))
        let sensorDepth = inner - reach - 0.00012
        func addFacingWrist(_ mesh: MeshResource, _ material: any RealityKit.Material, offset: Float) {
            let entity = ModelEntity(mesh: mesh, materials: [material])
            entity.orientation = simd_quatf(angle: .pi, axis: [0, 1, 0])
            entity.position = [0, offset, sensorDepth]
            root.addChild(entity)
        }
        let emitter = matte(UIColor(red: 0.42, green: 0.05, blue: 0.05, alpha: 1), roughness: 0.35)
        let sensors: [(Float, any RealityKit.Material)] = [
            (0.0032, matte(UIColor(white: 0.16, alpha: 1), roughness: 0.35)),
            (0.0011, emitter),
            (-0.0010, UnlitMaterial(color: UIColor(red: 0.25, green: 1, blue: 0.5, alpha: 1))),
            (-0.0031, emitter)
        ]
        for (offset, material) in sensors {
            addFacingWrist(.generatePlane(width: 0.0027, height: 0.0015, cornerRadius: 0.0004), material, offset: offset)
        }
        for offset in [Float(0.0060), -0.0059] {
            addFacingWrist(
                .generatePlane(width: 0.0009, height: 0.0009, cornerRadius: 0.00045),
                metal(UIColor(white: 0.75, alpha: 1), roughness: 0.3), offset: offset
            )
        }
        return root
    }

    #endif

    private static func lighting(for root: Entity, light: Entity?) -> Entity {
        let rig = Entity()
        if let light, light.components.has(ImageBasedLightComponent.self) {
            rig.addChild(light)
            root.visit { $0.components.set(ImageBasedLightReceiverComponent(imageBasedLight: light)) }
        }
        let key = DirectionalLight()
        key.light.intensity = 2200
        key.look(at: .zero, from: [0.4, 0.6, 0.8], relativeTo: nil)
        rig.addChild(key)
        let rim = DirectionalLight()
        rim.light.intensity = 1100
        rim.light.color = UIColor(red: 0.7, green: 0.78, blue: 1, alpha: 1)
        rim.look(at: .zero, from: [-0.6, 0.2, -0.5], relativeTo: nil)
        rig.addChild(rim)
        return rig
    }

    #if DEBUG
    private static func model(
        _ descriptor: MeshDescriptor, _ material: any RealityKit.Material, at position: SIMD3<Float> = .zero
    ) async -> ModelEntity {
        let mesh = (try? await MeshResource(from: [descriptor])) ?? .generateBox(size: 0.001)
        let entity = ModelEntity(mesh: mesh, materials: [material])
        entity.position = position
        return entity
    }

    private static func brightness(_ color: UIColor) -> CGFloat {
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
        color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
        return (red + green + blue) / 3
    }

    private static func metal(_ color: UIColor, roughness: Float) -> PhysicallyBasedMaterial {
        surface(color, metallic: 1, roughness: roughness)
    }

    private static func matte(_ color: UIColor, roughness: Float) -> PhysicallyBasedMaterial {
        surface(color, metallic: 0, roughness: roughness)
    }

    private static func glossy(_ color: UIColor) -> PhysicallyBasedMaterial {
        var material = surface(color, metallic: 0, roughness: 0.08)
        material.clearcoat = 1.0
        material.clearcoatRoughness = 0.02
        return material
    }

    private static func surface(_ color: UIColor, metallic: Float, roughness: Float) -> PhysicallyBasedMaterial {
        var material = PhysicallyBasedMaterial()
        material.baseColor = .init(tint: color)
        material.metallic = .init(floatLiteral: metallic)
        material.roughness = .init(floatLiteral: roughness)
        return material
    }

    private static func repeating(_ texture: TextureResource) -> MaterialParameters.Texture {
        var parameters = MaterialParameters.Texture(texture)
        let descriptor = MTLSamplerDescriptor()
        descriptor.minFilter = .linear
        descriptor.magFilter = .linear
        descriptor.mipFilter = .linear
        descriptor.sAddressMode = .repeat
        descriptor.tAddressMode = .repeat
        parameters.sampler = .init(descriptor)
        return parameters
    }

    private static func woven() async -> PhysicallyBasedMaterial {
        var material = matte(UIColor(white: 0.2, alpha: 1), roughness: 0.94)
        let side = 256
        let color = bitmap(side: side) { x, y in
            let across = y - y.rounded(.down)
            let shade = across < 0.07 || across > 0.93 ? 0.03 : 0.025 + 0.40 * knit(x, y)
            return (shade, shade, shade * 1.04)
        }
        let relief = bitmap(side: side) { x, y in
            let step = 1 / Double(side)
            let slopeX = (knit(x + step, y) - knit(x - step, y)) * 3.2
            let slopeY = (knit(x, y + step) - knit(x, y - step)) * 3.2
            let length = (slopeX * slopeX + slopeY * slopeY + 1).squareRoot()
            return (0.5 - 0.5 * slopeX / length, 0.5 - 0.5 * slopeY / length, 0.5 + 0.5 / length)
        }
        if let color, let texture = try? await TextureResource(image: color, options: .init(semantic: .color)) {
            material.baseColor = .init(tint: .white, texture: repeating(texture))
        }
        if let relief, let texture = try? await TextureResource(image: relief, options: .init(semantic: .normal)) {
            material.normal = .init(texture: repeating(texture))
        }
        material.sheen = .init(tint: UIColor(white: 0.5, alpha: 1))
        return material
    }

    private static func knit(_ x: Double, _ y: Double) -> Double {
        let across = y - y.rounded(.down)
        if across < 0.07 || across > 0.93 {
            return 0.55 + 0.25 * abs(sin(x * 40 * .pi))
        }
        let row = across * 11
        let stagger = row.rounded(.down) * 0.3
        let stitch = pow(abs(sin((x * 12 + stagger) * .pi)), 1.8)
        let rib = sin((row - row.rounded(.down)) * .pi)
        return stitch * rib
    }

    private static func bitmap(side: Int, _ pixel: (Double, Double) -> (Double, Double, Double)) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for row in 0..<side {
            for column in 0..<side {
                let (red, green, blue) = pixel(Double(column) / Double(side), Double(row) / Double(side))
                let offset = (row * side + column) * 4
                bytes[offset] = UInt8(max(0, min(1, red)) * 255)
                bytes[offset + 1] = UInt8(max(0, min(1, green)) * 255)
                bytes[offset + 2] = UInt8(max(0, min(1, blue)) * 255)
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
        return CGImage(
            width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }

    private static func displayMaterial() async -> UnlitMaterial? {
        guard let image = displayImage(), let texture = try? await TextureResource(image: image, options: .init(semantic: .color)) else { return nil }
        var material = UnlitMaterial()
        material.color = .init(tint: .white, texture: .init(texture))
        return material
    }

    private static func drawing(_ size: CGSize, actions: (UIGraphicsImageRendererContext) -> Void) -> CGImage? {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image(actions: actions).cgImage
    }

    private static func displayImage() -> CGImage? {
        let size = CGSize(width: 512, height: 600)
        return drawing(size) { context in
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let time = NSAttributedString(string: "10:09", attributes: [
                .font: UIFont.systemFont(ofSize: 58, weight: .semibold).rounded,
                .foregroundColor: UIColor.white,
            ])
            time.draw(at: CGPoint(x: size.width - time.size().width - 52, y: 40))
            let center = CGPoint(x: size.width / 2, y: size.height / 2 + 44)
            let rings: [(UIColor, CGFloat, CGFloat)] = [
                (UIColor(red: 0.30, green: 0.85, blue: 0.52, alpha: 1), 176, 0.82),
                (UIColor(red: 0.50, green: 0.56, blue: 1.0, alpha: 1), 136, 0.68),
                (UIColor(red: 1.0, green: 0.60, blue: 0.24, alpha: 1), 96, 0.55),
            ]
            for (color, radius, fraction) in rings {
                let track = UIBezierPath(arcCenter: center, radius: radius, startAngle: 0, endAngle: 2 * .pi, clockwise: true)
                track.lineWidth = 32
                color.withAlphaComponent(0.22).setStroke()
                track.stroke()
                let arc = UIBezierPath(arcCenter: center, radius: radius, startAngle: -.pi / 2, endAngle: -.pi / 2 + 2 * .pi * fraction, clockwise: true)
                arc.lineWidth = 32
                arc.lineCapStyle = .round
                color.setStroke()
                arc.stroke()
            }
        }
    }

    private static func studioEnvironment() -> CGImage? {
        let size = CGSize(width: 512, height: 256)
        return drawing(size) { context in
            let space = CGColorSpaceCreateDeviceRGB()
            let wash = [UIColor(red: 0.20, green: 0.22, blue: 0.32, alpha: 1).cgColor, UIColor(red: 0.03, green: 0.04, blue: 0.08, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: space, colors: wash as CFArray, locations: [0, 1]) {
                context.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: size.height), options: [])
            }
            let softboxes: [(CGRect, UIColor)] = [
                (CGRect(x: 176, y: 18, width: 170, height: 78), UIColor(white: 1, alpha: 1)),
                (CGRect(x: 26, y: 62, width: 74, height: 120), UIColor(white: 1, alpha: 0.8)),
                (CGRect(x: 392, y: 78, width: 64, height: 104), UIColor(red: 1, green: 0.86, blue: 0.72, alpha: 0.7)),
                (CGRect(x: 250, y: 150, width: 120, height: 40), UIColor(red: 0.6, green: 0.7, blue: 1, alpha: 0.35)),
            ]
            for (frame, color) in softboxes {
                context.cgContext.setShadow(offset: .zero, blur: 14, color: color.cgColor)
                color.setFill()
                UIBezierPath(roundedRect: frame, cornerRadius: 12).fill()
            }
        }
    }
    #endif
}

private extension UIFont {
    var rounded: UIFont {
        fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: pointSize) } ?? self
    }
}

private extension Entity {
    func visit(_ body: (Entity) -> Void) {
        body(self)
        children.forEach { $0.visit(body) }
    }

    var lineage: String {
        var names: [String] = []
        var current: Entity? = self
        while let entity = current {
            names.append(entity.name.lowercased())
            current = entity.parent
        }
        return names.joined(separator: "/")
    }
}

private enum StageCamera {
    static let visibleHeight = 2 * distance * tan(fieldOfView * .pi / 360)
    private static let distance: Float = 1
    private static let fieldOfView: Float = 15

    @MainActor static func make() -> PerspectiveCamera {
        let camera = PerspectiveCamera()
        camera.camera.fieldOfViewInDegrees = fieldOfView
        camera.position = [0, 0, distance]
        return camera
    }

    static func tilted(yaw: Float) -> simd_quatf {
        simd_quatf(angle: 0.18, axis: [1, 0, 0]) * simd_quatf(angle: yaw, axis: [0, 1, 0])
    }
}

struct DeviceStageView: View {
    let slots: [DataSourceDevice: CGRect]
    let size: CGSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var appeared = Date()

    private static let restingScale: Float = 0.0005

    private var showing: Bool { !slots.isEmpty }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion || !showing)) { timeline in
            let yaw = Float(-0.55 + (reduceMotion ? 0 : timeline.date.timeIntervalSince(appeared) * 0.32))
            RealityView { content in
                content.camera = .virtual
                content.add(StageCamera.make())
                let stage = await DeviceModels.stage()
                stage.name = "stage"
                content.add(stage)
            } update: { content in
                guard size.height > 0, let stage = content.entities.first(where: { $0.name == "stage" }) else { return }
                let pointsPerMetre = Float(size.height) / StageCamera.visibleHeight
                for device in DataSourceDevice.allCases {
                    guard let pivot = stage.findEntity(named: device.rawValue), let reach = pivot.components[DeviceReach.self] else { continue }
                    guard let slot = slots[device] else {
                        pivot.position = .zero
                        pivot.scale = SIMD3(repeating: Self.restingScale)
                        continue
                    }
                    pivot.position = [Float(slot.midX - size.width / 2) / pointsPerMetre, Float(size.height / 2 - slot.midY) / pointsPerMetre, 0]
                    pivot.scale = SIMD3(repeating: Float(min(slot.width, slot.height)) * 1.12 / (2 * reach.value * pointsPerMetre))
                    pivot.orientation = StageCamera.tilted(yaw: yaw)
                }
            }
        }
        .opacity(showing ? 1 : 0.01)
        .animation(.easeInOut(duration: 0.3), value: showing)
        .onChange(of: showing) { appeared = Date() }
    }
}

#if DEBUG
struct DeviceStillView: View {
    let device: DataSourceDevice
    let isWhite: Bool
    let yaw: Float

    var body: some View {
        ZStack {
            (isWhite ? Color.white : Color.black).ignoresSafeArea()
            RealityView { content in
                content.camera = .virtual
                content.add(StageCamera.make())
                let stage = await DeviceModels.stage()
                for other in DataSourceDevice.allCases where other != device {
                    stage.findEntity(named: other.rawValue)?.isEnabled = false
                }
                if let pivot = stage.findEntity(named: device.rawValue), let reach = pivot.components[DeviceReach.self] {
                    pivot.scale = SIMD3(repeating: StageCamera.visibleHeight * 0.44 / reach.value)
                    pivot.orientation = StageCamera.tilted(yaw: yaw)
                }
                content.add(stage)
            }
            .frame(width: 360, height: 360)
        }
        .statusBarHidden()
    }
}
#endif
