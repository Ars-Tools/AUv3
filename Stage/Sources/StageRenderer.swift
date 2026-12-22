import CoreGraphics
import Metal
import PSP
import QuartzCore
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

/// Prepared outside draw(). Optional recording geometry is omitted for instrument-only views.
public struct RecordingGeometry: Equatable, Sendable {
    public let layout: StageLayout
    public let room: RoomDesign
    public let microphones: [SIMD3<Double>]
    public let tint: SIMD4<Float>

    public init(layout: StageLayout, room: RoomDesign, microphones: [SIMD3<Double>], tint: SIMD4<Float>) {
        self.layout = layout
        self.room = room
        self.microphones = microphones
        self.tint = tint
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
        return lines
    }
}

/// Metal 4 stage pass renderer sharing the host's projection, MSAA, residency set, and depth attachment.
public final class StageRenderer {
    private static let uniformSlotStride = 512 // 0: float4x4 matrix (256B aligned), +256: float4 tint (256B aligned)

    public let metal4: Metal4Context
    private let pipeline: any MTLRenderPipelineState
    private let depth: any MTLDepthStencilState
    private let uniformBuffer: any MTLBuffer
    private let vertexTable: any MTL4ArgumentTable
    private let fragmentTable: any MTL4ArgumentTable
    private var vertices: (any MTLBuffer)?
    private var vertexCount = 0
    private var activeSlot = 0

    public var recording: RecordingGeometry? {
        didSet {
            guard recording != oldValue else { return }
            let oldVertices = vertices
            guard let geometry = recording else {
                metal4.swapResident(old: oldVertices, new: nil, retiringSlot: activeSlot)
                vertices = nil
                vertexCount = 0
                return
            }
            let mesh = geometry.wireframe()
            vertexCount = mesh.vertices.count
            let newVertices = mesh.vertices.withUnsafeBytes { bytes -> (any MTLBuffer)? in
                guard !bytes.isEmpty, let data = bytes.baseAddress else { return nil }
                return metal4.device.makeBuffer(bytes: data, length: bytes.count, options: .storageModeShared)
            }
            metal4.swapResident(old: oldVertices, new: newVertices, retiringSlot: activeSlot)
            vertices = newVertices
        }
    }

    public init?(
        context: Metal4Context,
        sampleCount: Int,
        color: MTLPixelFormat = .bgra8Unorm
    ) {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 stageVertex(uint id [[vertex_id]], device const float3 *v [[buffer(0)]],
                                  constant float4x4 &matrix [[buffer(1)]]) {
            return matrix * float4(v[id], 1);
        }
        fragment float4 stageColor(constant float4 &tint [[buffer(0)]]) { return tint; }
        """
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .lessEqual
        state.isDepthWriteEnabled = false

        guard let library = context.makeLibrary(source: source, name: "AUv3.Stage"),
              let pipeline = context.makeRenderPipeline(
                  library: library,
                  vertex: "stageVertex",
                  fragment: "stageColor",
                  pixelFormat: color,
                  sampleCount: sampleCount,
                  alphaBlend: true
              ),
              let depth = context.device.makeDepthStencilState(descriptor: state),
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
        self.pipeline = pipeline
        self.depth = depth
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

        instrument.encodeInstrument(into: encoder, snapshot: snapshot, slot: slot, context: context)
        guard let vertices, vertexCount > 0, let tint = recording?.tint else { return true }

        let slotOffset = (slot % metal4.slotCount) * Self.uniformSlotStride
        let raw = uniformBuffer.contents().advanced(by: slotOffset)
        raw.storeBytes(of: context.projection.matrix, as: simd_float4x4.self)
        raw.advanced(by: 256).storeBytes(of: tint, as: SIMD4<Float>.self)

        let gpuBase = uniformBuffer.gpuAddress + UInt64(slotOffset)
        vertexTable.setAddress(vertices.gpuAddress, index: 0)
        vertexTable.setAddress(gpuBase, index: 1)
        fragmentTable.setAddress(gpuBase + 256, index: 0)

        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setArgumentTable(vertexTable, stages: .vertex)
        encoder.setArgumentTable(fragmentTable, stages: .fragment)
        encoder.drawPrimitives(primitiveType: .line, vertexStart: 0, vertexCount: vertexCount)
        return true
    }
}
