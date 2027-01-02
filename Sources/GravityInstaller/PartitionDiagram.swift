// SPDX-License-Identifier: GPL-2.0-only
import SwiftUI
import AppKit
import GravityCore

/// AppKit drag overlay whose `mouseDownCanMoveWindow = false` prevents
/// `NSWindow.isMovableByWindowBackground` from hijacking drags on the partition bar.
private struct PartitionDragOverlay: NSViewRepresentable {
    var onDragStart: () -> Void
    var onDragDelta: (CGFloat) -> Void
    var onDragEnd: () -> Void

    final class DragView: NSView {
        var onDragStart: () -> Void = {}
        var onDragDelta: (CGFloat) -> Void = { _ in }
        var onDragEnd: () -> Void = {}
        private var startX: CGFloat?

        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .resizeLeftRight)
        }

        override func mouseDown(with event: NSEvent) {
            let loc = convert(event.locationInWindow, from: nil)
            startX = loc.x
            onDragStart()
        }

        override func mouseDragged(with event: NSEvent) {
            guard let startX else { return }
            let loc = convert(event.locationInWindow, from: nil)
            onDragDelta(loc.x - startX)
        }

        override func mouseUp(with event: NSEvent) {
            startX = nil
            onDragEnd()
        }
    }

    func makeNSView(context: Context) -> DragView {
        let view = DragView()
        view.onDragStart = onDragStart
        view.onDragDelta = onDragDelta
        view.onDragEnd = onDragEnd
        return view
    }

    func updateNSView(_ view: DragView, context: Context) {
        view.onDragStart = onDragStart
        view.onDragDelta = onDragDelta
        view.onDragEnd = onDragEnd
    }
}

// Name the property-wrapper type explicitly; newer SDKs also export a State macro.
private typealias DragOrigin = SwiftUI.State<Double?>

/// Both this diagram and the slider edit the same boundary, measured from the
/// left edge of the combined macOS and available space.
struct PartitionDiagram: View {
    let target: StorageTarget
    @Binding var boundaryGB: Double
    var minimumBytes: Int64 = 0
    var onStep: ((Bool) -> Void)? = nil
    @DragOrigin private var dragStartGB: Double? = nil
    private typealias T = InstallerTheme
    private var layout: PartitionLayout {
        PartitionLayout(target: target, requestedBytes: StorageAllocation.allocationBytes(forBoundaryGB: boundaryGB, target: target))
    }
    private var linux: Int64 { layout.linuxBytes }
    private var macOS: Int64 { layout.macOSBytes }
    private var unused: Int64 { layout.unusedBytes }
    private var used: Int64 { layout.macOSUsedBytes }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geometry in
                let totalWidth = max(16, geometry.size.width)
                let available = max(1, totalWidth - 16)
                let totalBytes = max(Int64(1), target.diagramTotalBytes)
                let macWidth = min(available, max(0, available * CGFloat(macOS) / CGFloat(totalBytes)))
                let unusedWidth = min(max(0, available - macWidth), max(0, available * CGFloat(unused) / CGFloat(totalBytes)))
                let linuxWidth = max(0, available - macWidth - unusedWidth)
                let usedWidth = min(macWidth, max(0, available * CGFloat(min(macOS, used)) / CGFloat(totalBytes)))

                HStack(spacing: 0) {
                    if macWidth > 0 {
                        ZStack(alignment: .leading) {
                            T.surface
                            if usedWidth > 0 {
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    HStack(spacing: 0) {
                                        T.border.opacity(0.45).frame(width: usedWidth, height: 6)
                                        Spacer(minLength: 0)
                                    }
                                }
                            }
                            if macWidth >= 168 {
                                labels("macOS", "\(sizeText(macOS)) · \(sizeText(max(0, macOS - used))) free", width: macWidth)
                            } else if macWidth >= 88 {
                                labels("macOS", sizeText(macOS), width: macWidth)
                            } else if macWidth >= 52 {
                                labels("macOS", nil, width: macWidth)
                            }
                        }
                        .frame(width: macWidth, height: 72, alignment: .leading)
                        .clipped()
                        .clipShape(PartitionSegment(leading: true))
                        .overlay(PartitionSegment(leading: true).stroke(T.hairline, lineWidth: 1))
                    }
                    if unusedWidth > 0 {
                        ZStack(alignment: .leading) {
                            Color.white
                            Rectangle().strokeBorder(T.hairline, style: StrokeStyle(lineWidth: 1, dash: [3, 3])).padding(.horizontal, 3)
                            if unusedWidth >= 64 {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Unallocated").font(T.font(12, .medium)).minimumScaleFactor(0.7)
                                    Text(sizeText(unused)).font(T.font(11)).minimumScaleFactor(0.7)
                                }.lineLimit(1).padding(.horizontal, 6)
                            }
                        }
                        .frame(width: unusedWidth, height: 72, alignment: .leading)
                        .clipped()
                        .help("\(sizeText(unused)) will remain unallocated")
                    }
                    Capsule().fill(T.border).frame(width: 4, height: 32)
                        .frame(width: 16, height: 72).background(.white)
                    if linuxWidth > 0 {
                        ZStack(alignment: .leading) {
                            T.accent
                            if linuxWidth >= 120 {
                                labels("Gravity Linux", sizeText(linux), width: linuxWidth)
                            } else if linuxWidth >= 72 {
                                labels("Linux", sizeText(linux), width: linuxWidth)
                            } else if linuxWidth >= 46 {
                                labels(sizeText(linux), nil, width: linuxWidth)
                            }
                        }
                        .foregroundStyle(.white)
                        .frame(width: linuxWidth, height: 72, alignment: .leading)
                        .clipped()
                        .clipShape(PartitionSegment(leading: false))
                    }
                }
                .frame(width: totalWidth, height: 72, alignment: .leading)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay {
                    PartitionDragOverlay(
                        onDragStart: { dragStartGB = boundaryGB },
                        onDragDelta: { deltaX in
                            let origin = dragStartGB ?? boundaryGB
                            let raw = origin + Double(deltaX / available) * Double(target.diagramTotalBytes) / 1e9
                            let snapped = StorageAllocation.allocationBytes(forBoundaryGB: raw, target: target, snapToDisplayStep: true, minimumBytes: minimumBytes)
                            boundaryGB = Double(target.diagramTotalBytes - snapped) / 1e9
                        },
                        onDragEnd: { dragStartGB = nil }
                    )
                }
            }.frame(height: 72)

            HStack(spacing: 12) {
                if macOS > 0 {
                    Text("macOS: \(sizeText(macOS)) (\(sizeText(max(0, macOS - used))) free)")
                }
                if unused > 0 {
                    Text("Unallocated: \(sizeText(unused))")
                }
                Spacer(minLength: 0)
                Text("Gravity Linux: \(linux == 0 ? "0 GB" : sizeText(linux))")
            }
            .font(T.font(11))
            .foregroundStyle(T.muted)
            .lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Partition diagram")
        .accessibilityValue("macOS \(sizeText(macOS)), unallocated \(sizeText(unused)), Gravity Linux \(linux == 0 ? "0 GB" : sizeText(linux))")
        .accessibilityAdjustableAction { direction in
            let increase = (direction == .increment)
            if let onStep { onStep(increase) } else { boundaryGB += increase ? -1 : 1 }
        }
    }

    private func labels(_ name: String, _ detail: String?, width: CGFloat) -> some View {
        let pad: CGFloat = width >= 110 ? 14 : 8
        return VStack(alignment: .leading, spacing: 2) {
            Text(name).font(T.font(14, .semibold)).lineLimit(1).minimumScaleFactor(0.75)
            if let detail {
                Text(detail).font(T.font(12)).lineLimit(1).minimumScaleFactor(0.75)
            }
        }
        .padding(.horizontal, pad)
        .frame(width: width, alignment: .leading)
        .clipped()
    }
}
