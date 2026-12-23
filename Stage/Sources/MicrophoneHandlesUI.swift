import Viewport
import Style
import SwiftUI
#if os(macOS)
import AppKit
#endif

public struct StageDrag {
    public init(fine: Bool = false, linked: Bool = false) {
        self.fine = fine
        self.linked = linked
    }

    public var fine = false
    public var linked = false

    @MainActor
    public var withModifiers: Self {
        #if os(macOS)
        let flags = NSEvent.modifierFlags
        return Self(fine: fine || flags.contains(.shift), linked: linked || flags.contains(.option))
        #else
        return self
        #endif
    }

    public var sensitivity: Double { fine ? 0.1 : 1 }
}

public struct MicrophoneMove: Sendable {
    public let index: Int
    public let positions: [SIMD3<Double>]

    public init?(from microphones: [SIMD3<Double>], index: Int, to target: SIMD3<Double>, drag: StageDrag,
                 limits: [ClosedRange<Double>]) {
        guard limits.count == 3, microphones.indices.contains(index) else { return nil }
        let group = drag.linked && microphones.count > 1 ? microphones.indices : index..<(index + 1)
        var delta = (target - microphones[index]) * drag.sensitivity
        for axis in 0..<3 {
            guard delta[axis].isFinite else { return nil }
            if delta[axis] == 0 { continue }
            for member in group {
                let start = microphones[member][axis]
                let bounds = limits[axis]
                delta[axis] = min(bounds.upperBound - start, max(bounds.lowerBound - start, delta[axis]))
            }
        }
        var result = microphones
        for member in group { result[member] += delta }
        self.index = index
        self.positions = result
    }
}

public struct MicrophoneHandles: View {
    @Environment(\.instrumentTheme) private var theme
    private let microphones: [SIMD3<Double>]
    private let selection: Int
    private let micPreview: GestureState<MicrophoneMove?>
    private let options: StageDrag
    private let projection: ViewportProjection
    private let plane: Double
    private let limits: [ClosedRange<Double>]
    private let inspect: (Int) -> Void
    private let commit: (MicrophoneMove?) -> Void
    private let tint: (Int, Int) -> Color
    private let labels: [String]?

    public init(positions: [SIMD3<Double>], selection: Int, preview: GestureState<MicrophoneMove?>,
                drag: StageDrag, projection: ViewportProjection, plane: Double, limits: [ClosedRange<Double>],
                labels: [String]? = nil,
                tint: @escaping (Int, Int) -> Color, inspect: @escaping (Int) -> Void,
                commit: @escaping (MicrophoneMove?) -> Void) {
        microphones = positions
        self.selection = selection
        micPreview = preview
        options = drag
        self.projection = projection
        self.plane = plane
        self.limits = limits
        self.labels = labels
        self.tint = tint
        self.inspect = inspect
        self.commit = commit
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            let move = micPreview.wrappedValue
            let selected = move?.index ?? selection
            ForEach(microphones.indices, id: \.self) { index in
                let positions = move?.positions ?? microphones
                if positions.indices.contains(index) {
                    micHandle(index, position: positions[index], projection: projection, selected: selected == index)
                        .zIndex(selected == index ? 1 : 0)
                }
            }
        }
        .frame(width: projection.size.width, height: projection.size.height, alignment: .topLeading)
        .font(.system(size: 11, weight: .semibold, design: theme.surface.labelFontDesign))
    }

    @ViewBuilder
    private func micHandle(_ index: Int, position: SIMD3<Double>, projection: ViewportProjection, selected: Bool) -> some View {
        let stereo = microphones.count == 2
        let label = (labels?.indices.contains(index) == true) ? labels![index] : (stereo ? (index == 0 ? "L" : "R") : "M\(index + 1)")
        let color = tint(index, microphones.count)
        if let point = projection.point(position) {
            if let foot = projection.point(SIMD3(position.x, position.y, plane)) {
                let crowded = abs(point.y - foot.y) < 42 && abs(point.x - foot.x) < 70
                let handle = selected && crowded ? CGPoint(x: foot.x, y: point.y + 44) : foot
                Path { path in
                    path.move(to: point)
                    path.addLine(to: foot)
                    if handle != foot { path.addLine(to: handle) }
                }
                .stroke(color.opacity(selected ? 0.85 : 0.38), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .allowsHitTesting(false)

                if selected {
                    Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                        .foregroundStyle(color)
                        .padding(6)
                        .background(theme.surface.recessedWell.opacity(0.9), in: Circle())
                        .overlay(Circle().strokeBorder(color))
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .gesture(micDrag(index, projection: projection, plane: plane))
                        .help("Drag to move on the XY plane")
                        .accessibilityLabel("Microphone \(label) horizontal placement")
                        .position(handle)
                } else {
                    Circle().fill(color).frame(width: 5, height: 5).position(foot).allowsHitTesting(false)
                }
            }

            HStack(spacing: 4) {
                Image(systemName: "arrow.up.and.down")
                Text(label)
            }
            .foregroundStyle(color)
            .padding(.horizontal, 8).padding(.vertical, 6)
            .background(theme.surface.recessedWell.opacity(0.92), in: Capsule())
            .overlay(Capsule().strokeBorder(color.opacity(selected ? 1 : 0.48)))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(micDrag(index, projection: projection, plane: nil))
            .onTapGesture { inspect(index) }
            .help("Select for coordinates. Drag vertically for height or drag the base for XY placement.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone \(label) height")
            .accessibilityAction { inspect(index) }
            .accessibilityValue(String(format: "%.3f m", position.z))
            .accessibilityAdjustableAction { direction in
                let target = position + SIMD3(0, 0, direction == .increment ? 0.01 : -0.01)
                commit(MicrophoneMove(from: microphones, index: index, to: target, drag: options, limits: limits))
            }
            .position(point)
        }
    }

    private func micDrag(_ index: Int, projection: ViewportProjection, plane: Double?) -> some Gesture {
        let resolve: (CGSize) -> MicrophoneMove? = { translation in
            let microphones = self.microphones
            guard microphones.indices.contains(index) else { return nil }
            var target = microphones[index]
            if let plane {
                guard let start = projection.point(SIMD3(target.x, target.y, plane)),
                      let result = projection.horizontalPoint(
                        at: CGPoint(x: start.x + translation.width, y: start.y + translation.height), height: plane
                      ) else { return nil }
                target.x = result.x
                target.y = result.y
            } else {
                target.z = projection.height(from: target, translation: translation.height)
            }
            return MicrophoneMove(from: microphones, index: index, to: target, drag: options.withModifiers, limits: limits)
        }
        return DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .updating(micPreview) { event, state, _ in state = resolve(event.translation) }
            .onEnded { (event: DragGesture.Value) in commit(resolve(event.translation)) }
    }
}
