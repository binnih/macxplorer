import SwiftUI
import AppKit

/// Toolbar button: a ring that fills as copies progress (orange when paused). Click for details.
struct OperationsButton: View {
    @Bindable var model: WindowModel

    var body: some View {
        let ops = Operations.shared
        let active = ops.hasActiveTransfers
        let allGood = ops.transfers.allSatisfy { $0.phase == .finished && $0.errors.isEmpty }
        Button { model.showOperations.toggle() } label: {
            ZStack {
                Circle().stroke(Color.primary.opacity(0.18), lineWidth: 2.5)
                Circle()
                    .trim(from: 0, to: active ? max(ops.overallFraction, 0.02) : 1)
                    .stroke(ops.anyPaused ? Color.orange : (active ? Color.accentColor : (allGood ? Color.green : Color.secondary)),
                            style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 0.25), value: ops.overallFraction)
                Image(systemName: active ? (ops.anyPaused ? "pause.fill" : "arrow.down") : (allGood ? "checkmark" : "exclamationmark"))
                    .font(.system(size: 7, weight: .heavy))
            }
            .frame(width: 17, height: 17)
            .padding(.horizontal, 2)
        }
        .help(active ? "\(ops.active.count) file operation\(ops.active.count == 1 ? "" : "s") in progress — \(Int(ops.overallFraction * 100))%"
                     : "File operations")
        .popover(isPresented: $model.showOperations, arrowEdge: .bottom) {
            OperationsPopover(model: model)
        }
    }
}

struct OperationsPopover: View {
    let model: WindowModel

    var body: some View {
        let ops = Operations.shared
        VStack(spacing: 0) {
            HStack {
                Text("File Operations").font(.headline)
                Spacer()
                if ops.active.count > 1 {
                    Button(ops.anyPaused ? "Resume All" : "Pause All") {
                        ops.anyPaused ? ops.resumeAll() : ops.pauseAll()
                    }
                    Button("Stop All", role: .destructive) { ops.cancelAll() }
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            Divider()
            if ops.transfers.isEmpty {
                Text("No file operations")
                    .foregroundStyle(.secondary)
                    .padding(24)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(ops.transfers) { op in
                            OperationRow(op: op, model: model)
                            if op.id != ops.transfers.last?.id { Divider().padding(.leading, 54) }
                        }
                    }
                }
                .frame(maxHeight: 420)
                .fixedSize(horizontal: false, vertical: true)
            }
            if ops.hasFinished {
                Divider()
                HStack {
                    Spacer()
                    Button("Clear Finished") { ops.clearFinished() }
                        .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
        }
        .frame(width: 440)
    }
}

struct OperationRow: View {
    let op: FileOperation
    let model: WindowModel

    private var tint: Color {
        switch op.phase {
        case .paused: return .orange
        case .finished: return .green
        case .cancelled: return .secondary
        case .failed: return .red
        default: return .accentColor
        }
    }

    private var icon: String {
        switch op.phase {
        case .finished: return "checkmark.circle.fill"
        case .cancelled: return "stop.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        default: return op.move ? "arrow.right.doc.on.clipboard" : "doc.on.doc.fill"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 22))
                .foregroundStyle(tint)
                .frame(width: 30)

            VStack(alignment: .leading, spacing: 5) {
                Text(op.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                if op.isActive {
                    if op.phase == .preparing && op.totalBytes == 0 {
                        ProgressView().progressViewStyle(.linear)
                    } else {
                        ProgressView(value: op.fraction)
                            .progressViewStyle(.linear)
                            .tint(tint)
                            .animation(.linear(duration: 0.25), value: op.fraction)
                    }
                }
                HStack(spacing: 6) {
                    Text(op.detail)
                        .font(.caption)
                        .foregroundStyle(op.phase == .failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                        .monospacedDigit()
                        .lineLimit(2)
                    if op.isActive {
                        Spacer(minLength: 4)
                        Text("\(Int(op.fraction * 100))%")
                            .font(.caption.weight(.semibold))
                            .monospacedDigit()
                    }
                }
                if op.isActive && !op.currentName.isEmpty {
                    Label(op.currentName, systemImage: "doc")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !op.isActive && op.errors.count > (op.phase == .failed ? 1 : 0) {
                    ForEach(Array(op.errors.prefix(3).enumerated()), id: \.offset) { _, e in   // messages can repeat
                        Text(e).font(.caption2).foregroundStyle(.red).lineLimit(2)
                    }
                }
            }

            if op.isActive {
                Button { op.togglePause() } label: {
                    Image(systemName: op.isPaused ? "play.circle.fill" : "pause.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(op.isPaused ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(op.isPaused ? "Resume" : "Pause")
                .accessibilityLabel(op.isPaused ? "Resume" : "Pause")
                Button { op.cancel() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Stop — finished items are kept, the one in progress is removed")
                .accessibilityLabel("Stop")
            } else if op.phase == .finished {
                Button {
                    model.activeTab.go(to: .folder(op.destination), select: op.completed.map(\.1))
                    model.showOperations = false
                } label: {
                    Image(systemName: "arrow.forward.circle.fill")
                        .font(.system(size: 22))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Show in “\(op.destination.lastPathComponent)”")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

/// A slim bar along the bottom of the window while copies are running, so progress is visible
/// even with the popover closed.
struct OperationsStrip: View {
    let model: WindowModel

    var body: some View {
        let ops = Operations.shared
        let active = ops.active
        if !active.isEmpty {
            let op = active[0]
            HStack(spacing: 10) {
                Image(systemName: op.move ? "arrow.right.doc.on.clipboard" : "doc.on.doc.fill")
                    .foregroundStyle(ops.anyPaused ? Color.orange : Color.accentColor)
                Text(active.count == 1 ? op.title : "\(active.count) file operations")
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 280, alignment: .leading)
                ProgressView(value: ops.overallFraction)
                    .progressViewStyle(.linear)
                    .tint(ops.anyPaused ? .orange : .accentColor)
                Text(active.count == 1 ? op.detail : "\(Int(ops.overallFraction * 100))%")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .frame(maxWidth: 300, alignment: .trailing)
                Button { ops.anyPaused ? ops.resumeAll() : ops.pauseAll() } label: {
                    Image(systemName: ops.anyPaused ? "play.fill" : "pause.fill")
                }
                .buttonStyle(.borderless)
                .help(ops.anyPaused ? "Resume" : "Pause")
                Button { ops.cancelAll() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .help("Stop")
                    .accessibilityLabel("Stop")
                Button { model.showOperations = true } label: { Image(systemName: "chevron.up") }
                    .buttonStyle(.borderless)
                    .help("Show details")
                    .accessibilityLabel("Show details")
            }
            .font(.callout)
            .controlSize(.small)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}
