import CoreGraphics
import Metal
import PSP
import QuartzCore
import Viewport
import simd

/// An instrument owns the representation of its snapshot. Stage owns the pass.
public protocol InstrumentRenderer {
    associatedtype Snapshot
    func encodeInstrument(into encoder: MTLRenderCommandEncoder, snapshot: Snapshot,
                          context: StageRenderContext)
}

public struct StageRenderContext: Sendable {
    public let projection: ViewportProjection
    public let eye: SIMD3<Float>
    /// Authoritative `CAMetalDisplayLink` presentation timestamp (`CFTimeInterval`).
    public let presentationTimestamp: CFTimeInterval
    /// `CAMetalDisplayLink` submission deadline timestamp (`CFTimeInterval`).
    public let targetTimestamp: CFTimeInterval

    public init(
        projection: ViewportProjection,
        eye: SIMD3<Float>,
        presentationTimestamp: CFTimeInterval = 0,
        targetTimestamp: CFTimeInterval = 0
    ) {
        self.projection = projection
        self.eye = eye
        self.presentationTimestamp = presentationTimestamp
        self.targetTimestamp = targetTimestamp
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

/// The recording rig and instrument share the host's projection, MSAA and depth attachment.
public final class StageRenderer {
    private let pipeline: MTLRenderPipelineState
    private let depth: MTLDepthStencilState
    private var vertices: MTLBuffer?
    private var vertexCount = 0

    public var recording: RecordingGeometry? {
        didSet {
            guard recording != oldValue else { return }
            guard let geometry = recording else {
                vertices = nil
                vertexCount = 0
                return
            }
            let mesh = geometry.wireframe()
            vertexCount = mesh.vertices.count
            vertices = mesh.vertices.withUnsafeBytes { bytes -> MTLBuffer? in
                guard !bytes.isEmpty, let data = bytes.baseAddress else { return nil }
                return pipeline.device.makeBuffer(bytes: data, length: bytes.count)
            }
        }
    }

    public init?(device: MTLDevice, sampleCount: Int, color: MTLPixelFormat = .bgra8Unorm,
                 depthFormat: MTLPixelFormat = .depth32Float) {
        let source = """
        #include <metal_stdlib>
        using namespace metal;
        vertex float4 stageVertex(uint id [[vertex_id]], device const float3 *v [[buffer(0)]],
                                  constant float4x4 &matrix [[buffer(1)]]) {
            return matrix * float4(v[id], 1);
        }
        fragment float4 stageColor(constant float4 &tint [[buffer(0)]]) { return tint; }
        """
        guard let library = try? device.makeLibrary(source: source, options: nil) else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "stageVertex")
        desc.fragmentFunction = library.makeFunction(name: "stageColor")
        desc.rasterSampleCount = sampleCount
        desc.depthAttachmentPixelFormat = depthFormat
        desc.colorAttachments[0].pixelFormat = color
        desc.colorAttachments[0].isBlendingEnabled = true
        desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        let state = MTLDepthStencilDescriptor()
        state.depthCompareFunction = .lessEqual
        state.isDepthWriteEnabled = false
        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc),
              let depth = device.makeDepthStencilState(descriptor: state) else { return nil }
        self.pipeline = pipeline
        self.depth = depth
    }

    public func encode<Instrument: InstrumentRenderer>(
        into command: MTLCommandBuffer, pass: MTLRenderPassDescriptor, context: StageRenderContext,
        instrument: Instrument, snapshot: Instrument.Snapshot
    ) {
        guard let encoder = command.makeRenderCommandEncoder(descriptor: pass) else { return }
        defer { encoder.endEncoding() }
        instrument.encodeInstrument(into: encoder, snapshot: snapshot, context: context)
        guard let vertices, var tint = recording?.tint else { return }
        var matrix = context.projection.matrix
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(depth)
        encoder.setVertexBuffer(vertices, offset: 0, index: 0)
        encoder.setVertexBytes(&matrix, length: MemoryLayout<simd_float4x4>.stride, index: 1)
        encoder.setFragmentBytes(&tint, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: vertexCount)
    }
}
