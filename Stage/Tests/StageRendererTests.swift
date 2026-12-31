import CoreGraphics
import Foundation
import Metal
import PSP
import Testing
import Viewport
import simd
@testable import Stage

@Suite struct StageRendererTests {
    @Test func stageRendererLoadsPackageBundleLibraryAndReleasesTransientCompiler() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let context = Metal4Context(device: device, slotCount: 2, label: "AUv3.Stage.Test") else {
            return
        }
        weak var weakCompiler: AnyObject?
        let renderer: StageRenderer? = autoreleasepool {
            StageRenderer.withScopedCompiler(context: context) { compiler in
                weakCompiler = compiler
                return StageRenderer(context: context, sampleCount: 1, compiler: compiler)
            }
        }
        let stage = try #require(renderer)
        #expect(weakCompiler == nil, "Transient MTL4Compiler must not be retained after StageRenderer initialization")

        struct DummyInstrument: InstrumentRenderer {
            func encodeInstrument(into encoder: any MTL4RenderCommandEncoder, snapshot: Void, slot: Int, context: StageRenderContext) {}
        }

        var room = RoomDesign()
        room.enabled = true
        stage.recording = RecordingGeometry(
            layout: StageLayout(center: .zero),
            room: room,
            microphones: [SIMD3(0.48, -0.32, 1.18), SIMD3(1.04, -0.32, 1.18)],
            tint: SIMD4<Float>(0.9, 0.78, 0.42, 1.0)
        )

        let tex = try #require(context.renderOffscreen(width: 64, height: 64) { slot, cmdBuf, target in
            let pass = MTL4RenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            let proj = ViewportProjection(size: CGSize(width: 64, height: 64), matrix: matrix_identity_float4x4)
            return stage.encode(
                into: cmdBuf,
                pass: pass,
                slot: slot,
                context: StageRenderContext(projection: proj, eye: SIMD3<Float>(0, -2, 1.2)),
                instrument: DummyInstrument(),
                snapshot: ()
            )
        })
        #expect(tex.width == 64 && tex.height == 64)
    }

    @Test func stageRendererThinLensRoomDoFCornerBlurAndOrthographicSharpStep() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let context = Metal4Context(device: device, slotCount: 2, label: "AUv3.Stage.ThinLensDoF"),
              let stage = StageRenderer(context: context, sampleCount: 1) else {
            return
        }
        struct EmptyInstrument: InstrumentRenderer {
            func encodeInstrument(into encoder: any MTL4RenderCommandEncoder, snapshot: Void, slot: Int, context: StageRenderContext) {}
        }

        let w = 512, h = 256
        let eye = SIMD3<Float>(0, -4.0, 2.0)
        let f: Float = 1.0
        let zNear: Float = 0.2, zFar: Float = 120.0
        let q = zFar / (zFar - zNear)
        // Perspective camera at `eye = (0, -4, 2)` looking horizontally along `+Y` (90° FOV).
        let persp = simd_float4x4(columns: (
            SIMD4<Float>(f, 0, 0, 0),
            SIMD4<Float>(0, 0, q, 1),
            SIMD4<Float>(0, f, 0, 0),
            SIMD4<Float>(0, -2.0 * f, q * (4.0 - zNear), 4.0)
        ))

        // Orthographic parallel projection (`c.w == 1`) placing Cathedral's `(-13, +22)` Left/Back corner right at `ndc.x == 0` (`px = 255|256`).
        let orthoCorner = simd_float4x4(columns: (
            SIMD4<Float>(0.1, 0, 0, 0),
            SIMD4<Float>(0.025, 0, 1.0 / 60.0, 0),
            SIMD4<Float>(0, 0.1, 0, 0),
            SIMD4<Float>(0.75, -0.46, 0.5, 1.0)
        ))

        func renderPixels(room: RoomDesign, matrix: simd_float4x4) throws -> [UInt8] {
            // Pass bright magenta `tint` with `microphones: []` to prove zero Room wireframe lines are drawn.
            stage.recording = RecordingGeometry(
                layout: StageLayout(center: .zero),
                room: room,
                microphones: [],
                tint: SIMD4<Float>(1, 0, 1, 1)
            )
            let tex = try #require(context.renderOffscreen(width: w, height: h) { slot, cmdBuf, target in
                let pass = MTL4RenderPassDescriptor()
                pass.colorAttachments[0].texture = target
                pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
                pass.colorAttachments[0].loadAction = .clear
                pass.colorAttachments[0].storeAction = .store
                let proj = ViewportProjection(size: CGSize(width: w, height: h), matrix: matrix)
                return stage.encode(
                    into: cmdBuf, pass: pass, slot: slot,
                    context: StageRenderContext(projection: proj, eye: eye),
                    instrument: EmptyInstrument(), snapshot: ()
                )
            })
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            tex.getBytes(&pixels, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            return pixels
        }

        func luma(_ px: [UInt8], _ x: Int, _ y: Int) -> Double {
            let i = (y * w + x) * 4
            let b = Double(px[i]), g = Double(px[i + 1]), r = Double(px[i + 2])
            return 0.2126 * r + 0.7152 * g + 0.0722 * b
        }

        // 1. Anechoic (`room.enabled == false`): clear color stays completely untouched.
        var anechoic = RoomDesign()
        anechoic.enabled = false
        let emptyPx = try renderPixels(room: anechoic, matrix: persp)
        #expect(emptyPx.allSatisfy { $0 == 0 })

        // 2. Smallest Booth (`3.5 x 4.0 x 2.6 m`, `z = 6.0 m`, physical CoC ~ 1.0 px): stays crisp (~1 px optical transition) at Left/Back corner.
        var booth = RoomDesign()
        booth.enabled = true; booth.width = 3.5; booth.length = 4.0; booth.height = 2.6
        let boothPx = try renderPixels(room: booth, matrix: persp)
        let boothMaxRGB = stride(from: 0, to: boothPx.count, by: 4).map {
            max(boothPx[$0], max(boothPx[$0 + 1], boothPx[$0 + 2]))
        }.max() ?? 0
        #expect(boothMaxRGB > 30 && boothMaxRGB < 150)

        let bRow = (176...187).map { x in luma(boothPx, x, 128) }
        let bLeft = bRow.first!, bBack = bRow.last!
        let bSpan = bLeft - bBack
        #expect(bSpan > 8.0)
        let bMaxStep = zip(bRow, bRow.dropFirst()).map { abs($0 - $1) }.max() ?? 0
        let bBackNeighborStep = abs(luma(boothPx, 185, 128) - luma(boothPx, 184, 128))
        #expect(bMaxStep > 0.36 * bSpan && bMaxStep > 3.5 * bBackNeighborStep)

        // 3. Cathedral (`26 x 44 x 23 m`, `z = 26.0 m`, physical CoC ~ 2.6 px) Perspective: far Left/Back corner (`px = 128, py = 115`) blurs smoothly.
        var cathedral = RoomDesign()
        cathedral.enabled = true; cathedral.width = 26; cathedral.length = 44; cathedral.height = 23
        let cathPx = try renderPixels(room: cathedral, matrix: persp)
        let cathMaxRGB = stride(from: 0, to: cathPx.count, by: 4).map {
            max(cathPx[$0], max(cathPx[$0 + 1], cathPx[$0 + 2]))
        }.max() ?? 0
        #expect(cathMaxRGB > 30 && cathMaxRGB < 150)

        let cathRow = (118...138).map { x in luma(cathPx, x, 115) }
        let cLeft = cathRow.first!, cBack = cathRow.last!
        let cSpan = cLeft - cBack
        #expect(cSpan > 6.0)
        let cMidCount = cathRow.filter { $0 > cBack + 0.15 * cSpan && $0 < cLeft - 0.15 * cSpan }.count
        let cMaxStep = zip(cathRow, cathRow.dropFirst()).map { abs($0 - $1) }.max() ?? 0
        #expect(cMidCount >= 4)
        #expect(cMaxStep < 0.35 * cSpan && (cMaxStep / cSpan) < 0.70 * (bMaxStep / bSpan))

        // 4. Same Cathedral Left/Back corner in Orthographic `Plan` projection (`orthoCorner`): crisp 1-pixel step between `px = 255` and `px = 256`!
        let orthoPx = try renderPixels(room: cathedral, matrix: orthoCorner)
        let orthoLeftNear = luma(orthoPx, 255, 128)
        let orthoBackNear = luma(orthoPx, 256, 128)
        let orthoJump = orthoLeftNear - orthoBackNear
        let orthoNeighborStepL = abs(luma(orthoPx, 255, 128) - luma(orthoPx, 254, 128))
        let orthoNeighborStepR = abs(luma(orthoPx, 257, 128) - luma(orthoPx, 256, 128))
        #expect(orthoJump > 6.0)
        #expect(orthoJump > 5.0 * orthoNeighborStepL && orthoJump > 5.0 * orthoNeighborStepR)
    }
}
