import SwiftUI

/// The divider between the player and the control column when the player sits on the left:
/// dragging it (or VoiceOver's adjust) resizes the player, and the caller stores the width so it
/// survives relaunches (user, 2026-12-19).
struct PlayerWidthHandle: View {
    @Binding var width: Double
    @State private var dragStart: Double?

    var body: some View {
        Capsule()
            .fill(.secondary)
            .frame(width: 5, height: 56)
            .frame(minWidth: 16, maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 1).onChanged(dragChanged).onEnded(dragEnded))
            .help("ドラッグで動画の幅を変更")
            .accessibilityLabel("動画の幅")
            .accessibilityValue("\(Int(width))ポイント")
            .accessibilityAdjustableAction(adjust)
            .accessibilityIdentifier("player-width-handle")
            .accessibilityElement()
    }

    func dragChanged(_ value: DragGesture.Value) {
        let start = dragStart ?? width
        dragStart = start
        width = Chrome.clampedPlayerWidth(start + value.translation.width)
    }

    func dragEnded(_: DragGesture.Value) { dragStart = nil }

    func adjust(_ direction: AccessibilityAdjustmentDirection) {
        let step = direction == .increment ? Chrome.playerWidthStep : -Chrome.playerWidthStep
        width = Chrome.clampedPlayerWidth(width + step)
    }
}
