import CoreGraphics
import Foundation
import Metal
import PSP
import QuartzCore
import Synchronization
import Viewport
import simd

/// An instrument owns the representation of its snapshot. Stage owns the Metal 4 render pass.
public protocol InstrumentRenderer {
    associatedtype Snapshot
    func encodeInstrument(
        into encoder: any MTL4RenderCommandEncoder,
        snapshot: Snapshot,
        slot: Int,
        context: StageRenderContext
    )
}

public struct StageRenderContext: Sendable {
    public let projection: ViewportProjection
    public let eye: SIMD3<Float>
    /// Scheduled scanout timestamp on the active `DisplayLink`'s `time` axis.
    public let presentation: CMTime
    /// Submission deadline on the `base` (`CMClock.hostTimeClock`) axis.
    public let deadline: CMTime

    public init(
        projection: ViewportProjection,
        eye: SIMD3<Float>,
        presentation: CMTime = .zero,
        deadline: CMTime = .zero
    ) {
        self.projection = projection
        self.eye = eye
        self.presentation = presentation
        self.deadline = deadline
    }
}

/// Geometric center-of-gravity axis and horizontal forward aim vector inferred from the first two non-LFE microphones
/// whenever two or more non-LFE microphones are active, requiring no extra persisted axis state.
public struct MicrophoneArrayAxis: Equatable, Sendable {
    public let centroidXY: SIMD2<Double>
    public let meanZ: Double
    public let maxZ: Double
    public let planeZ: Double
    /// Unit horizontal forward direction perpendicular to the first two non-LFE microphones' baseline (`normalize(-(y_1 - y_0), x_1 - x_0)`).
    public let forwardXY: SIMD2<Double>
    public let vectorLength: Double

    public var basePoint: SIMD3<Double> {
        SIMD3(centroidXY.x, centroidXY.y, planeZ)
    }

    public var topPoint: SIMD3<Double> {
        SIMD3(centroidXY.x, centroidXY.y, max(planeZ + 0.24, maxZ + 0.14))
    }

    public var directionTip: SIMD3<Double> {
        SIMD3(
            centroidXY.x + forwardXY.x * vectorLength,
            centroidXY.y + forwardXY.y * vectorLength,
            planeZ
        )
    }

    public var forwardAngleRadians: Double {
        atan2(forwardXY.y, forwardXY.x)
    }

    public init?(microphones: [SIMD3<Double>], plane: Double = 0.80, lfeChannelMask: UInt32 = 0) {
        let nonLFE = microphones.indices.filter { idx in
            idx >= 32 || (lfeChannelMask & (1 << UInt32(idx))) == 0
        }
        guard nonLFE.count >= 2 else { return nil }
        let invN = 1.0 / Double(nonLFE.count)
        var sum = SIMD3<Double>.zero
        var hiZ = microphones[nonLFE[0]].z
        for idx in nonLFE {
            let m = microphones[idx]
            sum += m
            hiZ = max(hiZ, m.z)
        }
        let mean = sum * invN
        self.centroidXY = SIMD2(mean.x, mean.y)
        self.meanZ = mean.z
        self.maxZ = hiZ
        self.planeZ = plane

        let m0 = microphones[nonLFE[0]]
        let m1 = microphones[nonLFE[1]]
        let dx = m1.x - m0.x
        let dy = m1.y - m0.y
        let rawF = SIMD2(-dy, dx)
        let norm = hypot(rawF.x, rawF.y)
        if norm > 1.0e-5 {
            self.forwardXY = rawF / norm
        } else {
            self.forwardXY = SIMD2(0.0, 1.0)
        }
        self.vectorLength = min(0.44, max(0.28, norm * 0.55))
    }
}

/// Prepared outside draw(). Optional recording geometry is omitted for instrument-only views.
public struct RecordingGeometry: Equatable, Sendable {
    public struct ColoredVertex: Equatable, Sendable {
        public var position: SIMD3<Float>
        public var color: SIMD4<Float>

        public init(position: SIMD3<Float>, color: SIMD4<Float>) {
            self.position = position
            self.color = color
        }
    }

    public let layout: StageLayout
    public let room: RoomDesign
    public let microphones: [SIMD3<Double>]
    public let tint: SIMD4<Float>
    public let plane: Double
    public let lfeChannelMask: UInt32

    public init(
        layout: StageLayout,
        room: RoomDesign,
        microphones: [SIMD3<Double>],
        tint: SIMD4<Float>,
        plane: Double = 0.80,
        lfeChannelMask: UInt32 = 0
    ) {
        self.layout = layout
        self.room = room
        self.microphones = microphones
        self.tint = tint
        self.plane = plane
        self.lfeChannelMask = lfeChannelMask
    }

    func wireframe() -> LineMesh {
        var lines = LineMesh()
        let c = SIMD3<Float>(layout.center)
        if room.enabled {
            let span = SIMD3<Float>(Float(room.width)/2, Float(room.length)/2, 0)
            lines.box(minimum: c - span, maximum: c + span + SIMD3(0,0,Float(room.height)))
        }
        for mic in microphones {
            let p = SIMD3<Float>(mic)
            let radius = SIMD3<Float>(0.012,0.012,0.034)
            lines.box(minimum: p - radius, maximum: p + radius)
            lines.segment(p - SIMD3(0,0,radius.z), p - SIMD3(0,0,0.082))
        }
        if let axis = MicrophoneArrayAxis(microphones: microphones, plane: plane, lfeChannelMask: lfeChannelMask) {
            let base = SIMD3<Float>(axis.basePoint)
            let nonLFE = microphones.indices.filter { idx in
                idx >= 32 || (lfeChannelMask & (1 << UInt32(idx))) == 0
            }
            for idx in nonLFE.prefix(2) {
                let foot = SIMD3<Float>(Float(microphones[idx].x), Float(microphones[idx].y), Float(plane))
                lines.segment(base, foot)
            }
        }
        return lines
    }

    /// Procedural 3D triangle mesh for the multi-mic centroid vertical axis and horizontal forward direction vector.
    func arrayAxisTriangles() -> [ColoredVertex] {
        guard let axis = MicrophoneArrayAxis(microphones: microphones, plane: plane, lfeChannelMask: lfeChannelMask) else {
            return []
        }
        var tris: [ColoredVertex] = []
        tris.reserveCapacity(240)

        let axisColor = SIMD4<Float>(
            min(1.0, tint.x * 1.08 + 0.06),
            min(1.0, tint.y * 1.05 + 0.04),
            min(1.0, tint.z * 0.95),
            0.90
        )
        let ringColor = SIMD4<Float>(axisColor.x, axisColor.y, axisColor.z, 0.55)
        let vectorColor = SIMD4<Float>(
            min(1.0, tint.x * 1.15 + 0.08),
            min(1.0, tint.y * 1.12 + 0.06),
            min(1.0, tint.z * 1.04 + 0.04),
            0.94
        )
        let arcColor = SIMD4<Float>(vectorColor.x, vectorColor.y, vectorColor.z, 0.48)

        func addQuad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, _ col: SIMD4<Float>) {
            tris.append(ColoredVertex(position: a, color: col))
            tris.append(ColoredVertex(position: b, color: col))
            tris.append(ColoredVertex(position: c, color: col))
            tris.append(ColoredVertex(position: a, color: col))
            tris.append(ColoredVertex(position: c, color: col))
            tris.append(ColoredVertex(position: d, color: col))
        }

        let base = SIMD3<Float>(axis.basePoint)
        let top = SIMD3<Float>(axis.topPoint)

        // 1. Vertical centroid axis column (8-sided prism) + base ring on horizontal reference plane
        let sides = 8
        let poleR: Float = 0.0055
        let ringIn: Float = 0.026
        let ringOut: Float = 0.036
        let ringZ = base.z + 0.0015
        for i in 0..<sides {
            let a0 = Float(i) * (2.0 * .pi / Float(sides))
            let a1 = Float(i + 1) * (2.0 * .pi / Float(sides))
            let c0 = cos(a0), s0 = sin(a0)
            let c1 = cos(a1), s1 = sin(a1)

            let b0 = base + SIMD3(c0 * poleR, s0 * poleR, 0)
            let b1 = base + SIMD3(c1 * poleR, s1 * poleR, 0)
            let t0 = top + SIMD3(c0 * poleR, s0 * poleR, 0)
            let t1 = top + SIMD3(c1 * poleR, s1 * poleR, 0)
            addQuad(b0, b1, t1, t0, axisColor)

            // Base ring on plane
            let r0i = SIMD3(base.x + c0 * ringIn, base.y + s0 * ringIn, ringZ)
            let r1i = SIMD3(base.x + c1 * ringIn, base.y + s1 * ringIn, ringZ)
            let r1o = SIMD3(base.x + c1 * ringOut, base.y + s1 * ringOut, ringZ)
            let r0o = SIMD3(base.x + c0 * ringOut, base.y + s0 * ringOut, ringZ)
            addQuad(r0i, r1i, r1o, r0o, ringColor)
        }

        // 2. Horizontal forward direction vector shaft + 3D arrowhead on `z = plane`
        let fwd = SIMD3<Float>(Float(axis.forwardXY.x), Float(axis.forwardXY.y), 0)
        let side = SIMD3<Float>(-fwd.y, fwd.x, 0)
        let up = SIMD3<Float>(0, 0, 1)
        let tip = SIMD3<Float>(axis.directionTip) + SIMD3(0, 0, 0.002)
        let start = base + SIMD3(0, 0, 0.002) + fwd * ringOut
        let headLen: Float = 0.068
        let neck = tip - fwd * headLen
        let shaftHalfW: Float = 0.0055
        let shaftHalfH: Float = 0.0035

        // Rectangular 3D shaft (top + two sides)
        addQuad(
            start - side * shaftHalfW + up * shaftHalfH,
            start + side * shaftHalfW + up * shaftHalfH,
            neck + side * shaftHalfW + up * shaftHalfH,
            neck - side * shaftHalfW + up * shaftHalfH,
            vectorColor
        )
        addQuad(
            start + side * shaftHalfW - up * shaftHalfH,
            start + side * shaftHalfW + up * shaftHalfH,
            neck + side * shaftHalfW + up * shaftHalfH,
            neck + side * shaftHalfW - up * shaftHalfH,
            vectorColor
        )
        addQuad(
            start - side * shaftHalfW + up * shaftHalfH,
            start - side * shaftHalfW - up * shaftHalfH,
            neck - side * shaftHalfW - up * shaftHalfH,
            neck - side * shaftHalfW + up * shaftHalfH,
            vectorColor
        )

        // 3D pyramidal arrowhead
        let headHalfW: Float = 0.026
        let headHalfH: Float = 0.008
        let hL = neck - side * headHalfW
        let hR = neck + side * headHalfW
        let hTop = neck + up * headHalfH
        tris.append(ColoredVertex(position: hL, color: vectorColor))
        tris.append(ColoredVertex(position: hR, color: vectorColor))
        tris.append(ColoredVertex(position: tip, color: vectorColor))

        tris.append(ColoredVertex(position: hL, color: vectorColor))
        tris.append(ColoredVertex(position: tip, color: vectorColor))
        tris.append(ColoredVertex(position: hTop, color: vectorColor))

        tris.append(ColoredVertex(position: hTop, color: vectorColor))
        tris.append(ColoredVertex(position: tip, color: vectorColor))
        tris.append(ColoredVertex(position: hR, color: vectorColor))

        // Subtle horizontal rotation arc (+/- 24 deg at vector radius)
        let baseAngle = Float(axis.forwardAngleRadians)
        let arcR = Float(axis.vectorLength)
        let arcHalfSpan: Float = 0.42
        let arcSteps = 10
        let arcHalfW: Float = 0.0028
        for s in 0..<arcSteps {
            if s == 4 || s == 5 { continue } // Leave gap right at arrowhead tip
            let t0 = -arcHalfSpan + (2.0 * arcHalfSpan) * Float(s) / Float(arcSteps)
            let t1 = -arcHalfSpan + (2.0 * arcHalfSpan) * Float(s + 1) / Float(arcSteps)
            let d0 = SIMD3<Float>(cos(baseAngle + t0), sin(baseAngle + t0), 0)
            let d1 = SIMD3<Float>(cos(baseAngle + t1), sin(baseAngle + t1), 0)
            addQuad(
                SIMD3(base.x, base.y, ringZ) + d0 * (arcR - arcHalfW),
                SIMD3(base.x, base.y, ringZ) + d1 * (arcR - arcHalfW),
                SIMD3(base.x, base.y, ringZ) + d1 * (arcR + arcHalfW),
                SIMD3(base.x, base.y, ringZ) + d0 * (arcR + arcHalfW),
                arcColor
            )
        }

        return tris
    }
}

/// Metal 4 stage pass renderer sharing the host's projection, MSAA, residency set, and depth attachment.
public final class StageRenderer {
    private static let uniformSlotStride = 512 // +0: StageLineUniforms (256B aligned), +256: StageRoomUniforms (256B aligned)

    private struct StageLineUniforms {
        var matrix: simd_float4x4
        var viewportAndStart: SIMD4<Float>
        var tint: SIMD4<Float>
    }

    private struct StageRoomUniforms {
        var invMatrix: simd_float4x4
        var roomMin: SIMD4<Float>
        var roomMax: SIMD4<Float>
        var stageCenter: SIMD4<Float>
        var eyeAndFocusDist: SIMD4<Float>
        var camRightAndLens: SIMD4<Float>
        var camUpAndFwdZ: SIMD4<Float>
        var camFwdXYAndPad: SIMD4<Float>
    }

    public let metal4: Metal4Context
    private let roomPipeline: any MTLRenderPipelineState
    private let pipeline: any MTLRenderPipelineState
    private let gizmoPipeline: any MTLRenderPipelineState
    private let opaqueDepth: any MTLDepthStencilState
    private let depth: any MTLDepthStencilState
    private let noDepth: any MTLDepthStencilState
    private let uniformBuffer: any MTLBuffer
    private let vertexTable: any MTL4ArgumentTable
    private let fragmentTable: any MTL4ArgumentTable
    private var vertices: (any MTLBuffer)?
    private var vertexCount = 0
    private var roomSegmentCount = 0
    private var gizmoVertices: (any MTLBuffer)?
    private var gizmoVertexCount = 0
    private var activeSlot = 0

    public var recording: RecordingGeometry? {
        didSet {
            guard recording != oldValue else { return }
            let oldVertices = vertices
            let oldGizmo = gizmoVertices
            guard let geometry = recording else {
                metal4.swapResident(old: oldVertices, new: nil, retiringSlot: activeSlot)
                metal4.swapResident(old: oldGizmo, new: nil, retiringSlot: activeSlot)
                vertices = nil
                vertexCount = 0
                roomSegmentCount = 0
                gizmoVertices = nil
                gizmoVertexCount = 0
                return
            }
            let mesh = geometry.wireframe()
            vertexCount = mesh.vertices.count
            roomSegmentCount = geometry.room.enabled ? 12 : 0
            let newVertices = mesh.vertices.withUnsafeBytes { bytes -> (any MTLBuffer)? in
                guard !bytes.isEmpty, let data = bytes.baseAddress else { return nil }
                return metal4.device.makeBuffer(bytes: data, length: bytes.count, options: .storageModeShared)
            }
            metal4.swapResident(old: oldVertices, new: newVertices, retiringSlot: activeSlot)
            vertices = newVertices

            let tris = geometry.arrayAxisTriangles()
            gizmoVertexCount = tris.count
            let newGizmo = tris.withUnsafeBytes { bytes -> (any MTLBuffer)? in
                guard !bytes.isEmpty, let data = bytes.baseAddress else { return nil }
                return metal4.device.makeBuffer(bytes: data, length: bytes.count, options: .storageModeShared)
            }
            metal4.swapResident(old: oldGizmo, new: newGizmo, retiringSlot: activeSlot)
            gizmoVertices = newGizmo
        }
    }

    private struct PackageLibraryKey: Hashable {
        let bundleID: String
        let deviceID: UInt64
    }

    private static let packageLibraries = Mutex<[PackageLibraryKey: any MTLLibrary]>([:])

    static func loadPackageLibrary(
        context: Metal4Context,
        bundle: Bundle = .module
    ) -> (any MTLLibrary)? {
        let key = PackageLibraryKey(
            bundleID: bundle.bundleIdentifier ?? bundle.bundlePath,
            deviceID: context.device.registryID
        )
        if let cached = packageLibraries.withLock({ $0[key] }) {
            return cached
        }
        guard let library = try? context.device.makeDefaultLibrary(bundle: bundle) else {
            return nil
        }
        return packageLibraries.withLock { table in
            if let existing = table[key] { return existing }
            table[key] = library
            return library
        }
    }

    static func withScopedCompiler<R>(
        context: Metal4Context,
        provided: (any MTL4Compiler)? = nil,
        _ body: (any MTL4Compiler) -> R?
    ) -> R? {
        if let provided {
            return body(provided)
        }
        return autoreleasepool {
            guard let transient = context.makeCompiler() else { return nil }
            return body(transient)
        }
    }

    public init?(
        context: Metal4Context,
        sampleCount: Int,
        color: MTLPixelFormat = .bgra8Unorm,
        compiler: (any MTL4Compiler)? = nil
    ) {
        let overlayState = MTLDepthStencilDescriptor()
        overlayState.depthCompareFunction = .lessEqual
        overlayState.isDepthWriteEnabled = false

        let opaqueState = MTLDepthStencilDescriptor()
        opaqueState.depthCompareFunction = .lessEqual
        opaqueState.isDepthWriteEnabled = true

        let disabledState = MTLDepthStencilDescriptor()
        disabledState.depthCompareFunction = .always
        disabledState.isDepthWriteEnabled = false

        guard let built = Self.withScopedCompiler(context: context, provided: compiler, { comp -> (
            room: any MTLRenderPipelineState,
            line: any MTLRenderPipelineState,
            gizmo: any MTLRenderPipelineState
        )? in
            guard let library = Self.loadPackageLibrary(context: context, bundle: .module),
                  let roomPSO = context.makeRenderPipeline(
                      library: library,
                      vertex: "stageRoomVertex",
                      fragment: "stageRoomFragment",
                      pixelFormat: color,
                      sampleCount: sampleCount,
                      alphaBlend: false,
                      compiler: comp
                  ),
                  let linePSO = context.makeRenderPipeline(
                      library: library,
                      vertex: "stageRibbonVertex",
                      fragment: "stageRibbonFragment",
                      pixelFormat: color,
                      sampleCount: sampleCount,
                      alphaBlend: true,
                      compiler: comp
                  ),
                  let gizmoPSO = context.makeRenderPipeline(
                      library: library,
                      vertex: "stageGizmoVertex",
                      fragment: "stageGizmoFragment",
                      pixelFormat: color,
                      sampleCount: sampleCount,
                      alphaBlend: true,
                      compiler: comp
                  ) else {
                return nil
            }
            return (roomPSO, linePSO, gizmoPSO)
        }),
              let opaqueDepth = context.device.makeDepthStencilState(descriptor: opaqueState),
              let depth = context.device.makeDepthStencilState(descriptor: overlayState),
              let noDepth = context.device.makeDepthStencilState(descriptor: disabledState),
              let uBuf = context.device.makeBuffer(
                  length: Self.uniformSlotStride * context.slotCount,
                  options: .storageModeShared
              ),
              let vTable = context.makeArgumentTable(maxBufferCount: 2),
              let fTable = context.makeArgumentTable(maxBufferCount: 1) else {
            return nil
        }

        context.addResident(uBuf)
        self.metal4 = context
        self.roomPipeline = built.room
        self.pipeline = built.line
        self.gizmoPipeline = built.gizmo
        self.opaqueDepth = opaqueDepth
        self.depth = depth
        self.noDepth = noDepth
        self.uniformBuffer = uBuf
        self.vertexTable = vTable
        self.fragmentTable = fTable
    }

    @discardableResult
    public func encode<Instrument: InstrumentRenderer>(
        into command: any MTL4CommandBuffer,
        pass: MTL4RenderPassDescriptor,
        slot: Int,
        context: StageRenderContext,
        instrument: Instrument,
        snapshot: Instrument.Snapshot
    ) -> Bool {
        activeSlot = slot
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return false }
        defer { encoder.endEncoding() }

        let slotOffset = (slot % metal4.slotCount) * Self.uniformSlotStride
        let rawSlot = uniformBuffer.contents().advanced(by: slotOffset)
        let gpuBase = uniformBuffer.gpuAddress + UInt64(slotOffset)
        let hasDepth = (pass.depthAttachment.texture != nil)
        let m = context.projection.matrix

        // 1. Fullscreen Ray-Slab Room Shell at `ndcZ = 0.9998` FIRST (Apple TBDR HSR-culled behind opaque piano).
        if let rec = recording, rec.room.enabled {
            let c = SIMD3<Float>(rec.layout.center)
            let halfSpan = SIMD3<Float>(Float(rec.room.width) * 0.5, Float(rec.room.length) * 0.5, 0)
            let rMin = c - halfSpan
            let rMax = c + halfSpan + SIMD3<Float>(0, 0, Float(rec.room.height))
            let invM = abs(m.determinant) > 1.0e-12 ? m.inverse : matrix_identity_float4x4

            let rawFwd = SIMD3<Float>(m.columns.0.w, m.columns.1.w, m.columns.2.w)
            let fwdLen = simd_length(rawFwd)
            let isOrtho = fwdLen < 1.0e-4

            let camFwd: SIMD3<Float>
            let camRight: SIMD3<Float>
            let camUp: SIMD3<Float>
            let focusDist: Float
            let lensRadius: Float

            if isOrtho {
                camFwd = SIMD3<Float>(0, 0, -1)
                camRight = SIMD3<Float>(1, 0, 0)
                camUp = SIMD3<Float>(0, 1, 0)
                focusDist = 1.0
                lensRadius = 0.0
            } else {
                camFwd = rawFwd / fwdLen
                let upRef: SIMD3<Float> = abs(camFwd.z) > 0.99
                    ? SIMD3<Float>(0, 1, 0)
                    : SIMD3<Float>(0, 0, 1)
                camRight = simd_normalize(simd_cross(camFwd, upRef))
                camUp = simd_cross(camRight, camFwd)
                let focusPoint = c + SIMD3<Float>(0, 0, Float(rec.plane))
                focusDist = max(0.75, simd_dot(focusPoint - context.eye, camFwd))
                lensRadius = 0.085
            }

            let roomUniforms = StageRoomUniforms(
                invMatrix: invM,
                roomMin: SIMD4<Float>(rMin.x, rMin.y, rMin.z, Float(rec.room.floor)),
                roomMax: SIMD4<Float>(rMax.x, rMax.y, rMax.z, Float(rec.room.walls)),
                stageCenter: SIMD4<Float>(c.x, c.y, c.z, Float(rec.room.ceiling)),
                eyeAndFocusDist: SIMD4<Float>(context.eye.x, context.eye.y, context.eye.z, focusDist),
                camRightAndLens: SIMD4<Float>(camRight.x, camRight.y, camRight.z, lensRadius),
                camUpAndFwdZ: SIMD4<Float>(camUp.x, camUp.y, camUp.z, camFwd.z),
                camFwdXYAndPad: SIMD4<Float>(camFwd.x, camFwd.y, 0, 0)
            )
            rawSlot.advanced(by: 256).storeBytes(of: roomUniforms, as: StageRoomUniforms.self)

            encoder.setDepthStencilState(hasDepth ? opaqueDepth : noDepth)
            encoder.setCullMode(.none)
            vertexTable.setAddress(gpuBase + 256, index: 0)
            fragmentTable.setAddress(gpuBase + 256, index: 0)
            encoder.setRenderPipelineState(roomPipeline)
            encoder.setArgumentTable(vertexTable, stages: .vertex)
            encoder.setArgumentTable(fragmentTable, stages: .fragment)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: 3)
        }

        // 2. Host 3D instrument render pass.
        instrument.encodeInstrument(into: encoder, snapshot: snapshot, slot: slot, context: context)
        guard let geometry = recording else { return true }

        // 3. Crisp anti-aliased Microphone / Plane-Spoke ribbons (skipping the 12 Room wireframe segments) + 3D Array Gizmo.
        let totalSegments = vertexCount / 2
        let startSegment = min(roomSegmentCount, totalSegments)
        let micSegmentCount = max(0, totalSegments - startSegment)

        let lineUniforms = StageLineUniforms(
            matrix: m,
            viewportAndStart: SIMD4<Float>(
                Float(max(1.0, context.projection.size.width)),
                Float(max(1.0, context.projection.size.height)),
                Float(startSegment),
                0
            ),
            tint: geometry.tint
        )
        rawSlot.storeBytes(of: lineUniforms, as: StageLineUniforms.self)

        encoder.setDepthStencilState(hasDepth ? depth : noDepth)
        encoder.setCullMode(.none)

        if let vertices, micSegmentCount > 0 {
            vertexTable.setAddress(vertices.gpuAddress, index: 0)
            vertexTable.setAddress(gpuBase, index: 1)
            encoder.setRenderPipelineState(pipeline)
            encoder.setArgumentTable(vertexTable, stages: .vertex)
            encoder.drawPrimitives(
                primitiveType: .triangle,
                vertexStart: 0,
                vertexCount: 6,
                instanceCount: micSegmentCount
            )
        }

        if let gizmoVertices, gizmoVertexCount > 0 {
            vertexTable.setAddress(gizmoVertices.gpuAddress, index: 0)
            vertexTable.setAddress(gpuBase, index: 1)
            encoder.setRenderPipelineState(gizmoPipeline)
            encoder.setArgumentTable(vertexTable, stages: .vertex)
            encoder.drawPrimitives(primitiveType: .triangle, vertexStart: 0, vertexCount: gizmoVertexCount)
        }

        return true
    }
}
