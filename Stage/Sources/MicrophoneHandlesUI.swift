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

    @inline(__always)
    private static func isLFEIndex(_ index: Int, mask: UInt32) -> Bool {
        index >= 0 && index < 32 && ((mask & (1 << UInt32(index))) != 0)
    }

    public init?(from microphones: [SIMD3<Double>], index: Int, to target: SIMD3<Double>, drag: StageDrag,
                 limits: [ClosedRange<Double>], lfeChannelMask: UInt32 = 0) {
        guard limits.count == 3, microphones.indices.contains(index) else { return nil }
        let members: [Int]
        if drag.linked && microphones.count > 1 && !Self.isLFEIndex(index, mask: lfeChannelMask) {
            let nonLFE = microphones.indices.filter { !Self.isLFEIndex($0, mask: lfeChannelMask) }
            members = nonLFE.isEmpty ? [index] : nonLFE
        } else {
            members = [index]
        }
        var delta = (target - microphones[index]) * drag.sensitivity
        for axis in 0..<3 {
            guard delta[axis].isFinite else { return nil }
            if delta[axis] == 0 { continue }
            for member in members {
                let start = microphones[member][axis]
                let bounds = limits[axis]
                delta[axis] = min(bounds.upperBound - start, max(bounds.lowerBound - start, delta[axis]))
            }
        }
        var result = microphones
        for member in members { result[member] += delta }
        self.index = index
        self.positions = result
    }

    /// Rigidly translates all non-LFE microphones (`0..<count` excluding `lfeChannelMask`) by `rawDelta * drag.sensitivity`,
    /// clamping uniformly against `limits` so inter-microphone spacing never distorts while LFE microphones stay fixed.
    public init?(
        translatingAll microphones: [SIMD3<Double>],
        selectedIndex: Int,
        by rawDelta: SIMD3<Double>,
        drag: StageDrag,
        limits: [ClosedRange<Double>],
        lfeChannelMask: UInt32 = 0
    ) {
        let members = microphones.indices.filter { !Self.isLFEIndex($0, mask: lfeChannelMask) }
        guard limits.count == 3, !members.isEmpty else { return nil }
        let safeIdx = min(max(0, selectedIndex), microphones.count - 1)
        var delta = rawDelta * drag.sensitivity
        for axis in 0..<3 {
            guard delta[axis].isFinite else { return nil }
            if delta[axis] == 0 { continue }
            for member in members {
                let m = microphones[member]
                let bounds = limits[axis]
                delta[axis] = min(bounds.upperBound - m[axis], max(bounds.lowerBound - m[axis], delta[axis]))
            }
        }
        var result = microphones
        for member in members { result[member] += delta }
        self.index = safeIdx
        self.positions = result
    }

    /// Rigidly rotates all non-LFE microphones in the horizontal XY plane around their XY centroid so the forward aim
    /// vector turns toward `aimPointXY` (scaled by `drag.sensitivity`), preserving exact stereo/surround geometry while LFE microphones stay fixed.
    public init?(
        rotatingAll microphones: [SIMD3<Double>],
        selectedIndex: Int,
        toAimPoint aimPointXY: SIMD2<Double>,
        drag: StageDrag,
        limits: [ClosedRange<Double>],
        lfeChannelMask: UInt32 = 0
    ) {
        guard limits.count == 3,
              let axis = MicrophoneArrayAxis(microphones: microphones, lfeChannelMask: lfeChannelMask) else {
            return nil
        }
        guard aimPointXY.x.isFinite && aimPointXY.y.isFinite else { return nil }
        let safeIdx = min(max(0, selectedIndex), microphones.count - 1)
        let vx = aimPointXY.x - axis.centroidXY.x
        let vy = aimPointXY.y - axis.centroidXY.y
        let dist = hypot(vx, vy)
        guard dist > 1.0e-4 else {
            self.index = safeIdx
            self.positions = microphones
            return
        }
        let targetAngle = atan2(vy, vx)
        let rawDiff = atan2(sin(targetAngle - axis.forwardAngleRadians), cos(targetAngle - axis.forwardAngleRadians))
        let desiredDelta = rawDiff * drag.sensitivity

        func rotated(_ angle: Double) -> [SIMD3<Double>] {
            let c = cos(angle)
            let s = sin(angle)
            let cx = axis.centroidXY.x
            let cy = axis.centroidXY.y
            return microphones.enumerated().map { idx, p in
                guard !Self.isLFEIndex(idx, mask: lfeChannelMask) else { return p }
                let rx = p.x - cx
                let ry = p.y - cy
                return SIMD3(cx + rx * c - ry * s, cy + rx * s + ry * c, p.z)
            }
        }

        func withinBounds(_ pts: [SIMD3<Double>]) -> Bool {
            let xLim = limits[0]
            let yLim = limits[1]
            for (idx, p) in pts.enumerated() where !Self.isLFEIndex(idx, mask: lfeChannelMask) {
                if !xLim.contains(p.x) || !yLim.contains(p.y) { return false }
            }
            return true
        }

        let fullCandidate = rotated(desiredDelta)
        if withinBounds(fullCandidate) {
            self.index = safeIdx
            self.positions = fullCandidate
            return
        }

        // Rigid boundary clamp via bisection so array geometry never squashes at stage edges.
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<18 {
            let mid = 0.5 * (lo + hi)
            if withinBounds(rotated(desiredDelta * mid)) {
                lo = mid
            } else {
                hi = mid
            }
        }
        self.index = safeIdx
        self.positions = rotated(desiredDelta * lo)
    }

    /// Convenience rotation by an explicit radian delta around the non-LFE array's XY centroid.
    public init?(
        rotatingAll microphones: [SIMD3<Double>],
        selectedIndex: Int = 0,
        byAngleRadians deltaRadians: Double,
        drag: StageDrag = StageDrag(),
        limits: [ClosedRange<Double>],
        lfeChannelMask: UInt32 = 0
    ) {
        guard let axis = MicrophoneArrayAxis(microphones: microphones, lfeChannelMask: lfeChannelMask),
              deltaRadians.isFinite else {
            return nil
        }
        let targetAngle = axis.forwardAngleRadians + deltaRadians
        let aim = SIMD2(
            axis.centroidXY.x + cos(targetAngle) * axis.vectorLength,
            axis.centroidXY.y + sin(targetAngle) * axis.vectorLength
        )
        self.init(
            rotatingAll: microphones,
            selectedIndex: selectedIndex,
            toAimPoint: aim,
            drag: drag,
            limits: limits,
            lfeChannelMask: lfeChannelMask
        )
    }
}

public struct MicrophoneHandles: View {
    static let dragMinimumDistance: CGFloat = 5
    static let minimumHitTargetSize: CGFloat = 44

    @Environment(\.instrumentTheme) private var theme
    private let microphones: [SIMD3<Double>]
    private let selection: Int
    private let micPreview: GestureState<MicrophoneMove?>
    private let options: StageDrag
    private let projection: ViewportProjection
    private let plane: Double
    private let limits: [ClosedRange<Double>]
    private let inspect: (Int) -> Void
    private let inspectGroup: (() -> Void)?
    private let commit: (MicrophoneMove?) -> Void
    private let tint: (Int, Int) -> Color
    private let labels: [String]?
    private let lfeChannelMask: UInt32

    public init(positions: [SIMD3<Double>], selection: Int, preview: GestureState<MicrophoneMove?>,
                drag: StageDrag, projection: ViewportProjection, plane: Double, limits: [ClosedRange<Double>],
                labels: [String]? = nil, lfeChannelMask: UInt32 = 0,
                tint: @escaping (Int, Int) -> Color, inspect: @escaping (Int) -> Void,
                commit: @escaping (MicrophoneMove?) -> Void,
                inspectGroup: (() -> Void)? = nil) {
        microphones = positions
        self.selection = selection
        micPreview = preview
        options = drag
        self.projection = projection
        self.plane = plane
        self.limits = limits
        self.labels = labels
        self.lfeChannelMask = lfeChannelMask
        self.tint = tint
        self.inspect = inspect
        self.inspectGroup = inspectGroup
        self.commit = commit
    }

    public init(positions: [SIMD3<Double>], selection: Int, preview: GestureState<MicrophoneMove?>,
                drag: StageDrag, projection: ViewportProjection, plane: Double, limits: [ClosedRange<Double>],
                labels: [String]? = nil, lfeChannelMask: UInt32 = 0,
                tint: @escaping (Int, Int) -> Color, inspect: @escaping (Int) -> Void,
                inspectGroup: (() -> Void)?,
                commit: @escaping (MicrophoneMove?) -> Void) {
        self.init(
            positions: positions,
            selection: selection,
            preview: preview,
            drag: drag,
            projection: projection,
            plane: plane,
            limits: limits,
            labels: labels,
            lfeChannelMask: lfeChannelMask,
            tint: tint,
            inspect: inspect,
            commit: commit,
            inspectGroup: inspectGroup
        )
    }

    func triggerGroupInspect() {
        if let inspectGroup {
            inspectGroup()
        } else {
            inspect(selection)
        }
    }

    public var body: some View {
        ZStack(alignment: .topLeading) {
            let move = micPreview.wrappedValue
            let selected = move?.index ?? selection
            let livePositions = move?.positions ?? microphones
            ForEach(microphones.indices, id: \.self) { index in
                if livePositions.indices.contains(index) {
                    micHandle(index, position: livePositions[index], projection: projection, selected: selected == index)
                        .zIndex(selected == index ? 3 : 1)
                }
            }
            if let axis = MicrophoneArrayAxis(microphones: livePositions, plane: plane, lfeChannelMask: lfeChannelMask) {
                arrayAxisHandles(axis: axis, projection: projection)
                    .zIndex(2)
            }
        }
        .frame(width: projection.size.width, height: projection.size.height, alignment: .topLeading)
        .font(.system(size: 11, weight: .semibold, design: theme.surface.labelFontDesign))
    }

    @ViewBuilder
    private func arrayAxisHandles(axis: MicrophoneArrayAxis, projection: ViewportProjection) -> some View {
        let allColor = theme.surface.primaryAccent

        // 1. Centroid vertical Z height handle at top of center axis
        if let topScreen = projection.point(axis.topPoint) {
            HStack(spacing: 3) {
                Image(systemName: "arrow.up.and.down")
                Text("All")
            }
            .font(.system(size: 10, weight: .bold, design: theme.surface.labelFontDesign))
            .foregroundStyle(allColor)
            .padding(.horizontal, 7).padding(.vertical, 4)
            .background(theme.surface.recessedWell.opacity(0.92), in: Capsule())
            .overlay(Capsule().strokeBorder(allColor.opacity(0.85)))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .gesture(centroidVerticalDrag(projection: projection))
            .onTapGesture { triggerGroupInspect() }
            .help("Click to inspect microphone settings. Drag vertically to raise or lower all microphones together.")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Microphone array collective height")
            .accessibilityAction { triggerGroupInspect() }
            .position(topScreen)
        }

        // 2. Centroid XY translation handle on the center axis base
        if let baseScreen = projection.point(axis.basePoint) {
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(allColor)
                .padding(7)
                .background(theme.surface.recessedWell.opacity(0.94), in: Circle())
                .overlay(Circle().strokeBorder(allColor, lineWidth: 1.3))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .gesture(centroidHorizontalDrag(projection: projection))
                .onTapGesture { triggerGroupInspect() }
                .help("Click to inspect microphone settings. Drag center axis to move all microphones together on the horizontal plane.")
                .accessibilityLabel("Microphone array center horizontal position")
                .accessibilityAction { triggerGroupInspect() }
                .position(baseScreen)
        }

        // 3. Forward direction vector tip handle for horizontal array rotation around centroid
        if let tipScreen = projection.point(axis.directionTip) {
            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(allColor)
                .padding(7)
                .background(theme.surface.recessedWell.opacity(0.94), in: Circle())
                .overlay(Circle().strokeBorder(allColor, lineWidth: 1.3))
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .gesture(directionVectorRotateDrag(projection: projection))
                .onTapGesture { triggerGroupInspect() }
                .help("Click to inspect microphone settings. Drag aim vector to rotate the microphone array horizontally around its center.")
                .accessibilityLabel("Microphone array horizontal rotation")
                .accessibilityAction { triggerGroupInspect() }
                .position(tipScreen)
        }
    }

    @ViewBuilder
    private func micHandle(_ index: Int, position: SIMD3<Double>, projection: ViewportProjection, selected: Bool) -> some View {
        let stereo = microphones.count == 2
        let label = (labels?.indices.contains(index) == true) ? labels![index] : (stereo ? (index == 0 ? "L" : "R") : "M\(index + 1)")
        let color = tint(index, microphones.count)
        if let point = projection.point(position) {
            if let foot = projection.point(SIMD3(position.x, position.y, plane)) {
                let crowded = abs(point.y - foot.y) < 34 && abs(point.x - foot.x) < 56
                let handle = crowded ? CGPoint(x: foot.x, y: point.y + 36) : foot
                Path { path in
                    path.move(to: point)
                    path.addLine(to: foot)
                    if handle != foot { path.addLine(to: handle) }
                }
                .stroke(color.opacity(selected ? 0.85 : 0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                .allowsHitTesting(false)

                ZStack {
                    Circle()
                        .fill(theme.surface.recessedWell.opacity(0.92))
                        .frame(width: 14, height: 14)
                    Circle()
                        .strokeBorder(color.opacity(selected ? 1.0 : 0.72), lineWidth: selected ? 1.6 : 1.2)
                        .frame(width: 14, height: 14)
                    Circle()
                        .fill(color)
                        .frame(width: 6, height: 6)
                }
                .frame(width: Self.minimumHitTargetSize, height: Self.minimumHitTargetSize)
                .contentShape(Circle())
                .gesture(micDrag(index, projection: projection, plane: plane))
                .onTapGesture { inspect(index) }
                .help("Select for coordinates, or drag to move \(label) on the horizontal plane.")
                .accessibilityLabel("Microphone \(label) horizontal placement")
                .accessibilityAction { inspect(index) }
                .position(handle)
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
                commit(MicrophoneMove(from: microphones, index: index, to: target, drag: options, limits: limits, lfeChannelMask: lfeChannelMask))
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
            return MicrophoneMove(
                from: microphones,
                index: index,
                to: target,
                drag: options.withModifiers,
                limits: limits,
                lfeChannelMask: lfeChannelMask
            )
        }
        return DragGesture(minimumDistance: Self.dragMinimumDistance, coordinateSpace: .global)
            .updating(micPreview) { event, state, _ in state = resolve(event.translation) }
            .onEnded { (event: DragGesture.Value) in commit(resolve(event.translation)) }
    }

    private func centroidHorizontalDrag(projection: ViewportProjection) -> some Gesture {
        let resolve: (CGSize) -> MicrophoneMove? = { translation in
            guard let axis = MicrophoneArrayAxis(microphones: self.microphones, plane: self.plane, lfeChannelMask: self.lfeChannelMask),
                  let start = projection.point(axis.basePoint),
                  let world = projection.horizontalPoint(
                      at: CGPoint(x: start.x + translation.width, y: start.y + translation.height),
                      height: self.plane
                  ) else { return nil }
            let rawDelta = SIMD3(world.x - axis.centroidXY.x, world.y - axis.centroidXY.y, 0.0)
            return MicrophoneMove(
                translatingAll: self.microphones,
                selectedIndex: self.selection,
                by: rawDelta,
                drag: self.options.withModifiers,
                limits: self.limits,
                lfeChannelMask: self.lfeChannelMask
            )
        }
        return DragGesture(minimumDistance: Self.dragMinimumDistance, coordinateSpace: .global)
            .updating(micPreview) { event, state, _ in state = resolve(event.translation) }
            .onEnded { event in commit(resolve(event.translation)) }
    }

    private func centroidVerticalDrag(projection: ViewportProjection) -> some Gesture {
        let resolve: (CGSize) -> MicrophoneMove? = { translation in
            guard let axis = MicrophoneArrayAxis(microphones: self.microphones, plane: self.plane, lfeChannelMask: self.lfeChannelMask) else { return nil }
            let newTopZ = projection.height(from: axis.topPoint, translation: translation.height)
            let rawDelta = SIMD3(0.0, 0.0, newTopZ - axis.topPoint.z)
            return MicrophoneMove(
                translatingAll: self.microphones,
                selectedIndex: self.selection,
                by: rawDelta,
                drag: self.options.withModifiers,
                limits: self.limits,
                lfeChannelMask: self.lfeChannelMask
            )
        }
        return DragGesture(minimumDistance: Self.dragMinimumDistance, coordinateSpace: .global)
            .updating(micPreview) { event, state, _ in state = resolve(event.translation) }
            .onEnded { event in commit(resolve(event.translation)) }
    }

    private func directionVectorRotateDrag(projection: ViewportProjection) -> some Gesture {
        let resolve: (CGSize) -> MicrophoneMove? = { translation in
            guard let axis = MicrophoneArrayAxis(microphones: self.microphones, plane: self.plane, lfeChannelMask: self.lfeChannelMask),
                  let start = projection.point(axis.directionTip),
                  let world = projection.horizontalPoint(
                      at: CGPoint(x: start.x + translation.width, y: start.y + translation.height),
                      height: self.plane
                  ) else { return nil }
            return MicrophoneMove(
                rotatingAll: self.microphones,
                selectedIndex: self.selection,
                toAimPoint: SIMD2(world.x, world.y),
                drag: self.options.withModifiers,
                limits: self.limits,
                lfeChannelMask: self.lfeChannelMask
            )
        }
        return DragGesture(minimumDistance: Self.dragMinimumDistance, coordinateSpace: .global)
            .updating(micPreview) { event, state, _ in state = resolve(event.translation) }
            .onEnded { event in commit(resolve(event.translation)) }
    }
}
