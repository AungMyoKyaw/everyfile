import EveryFileCore
import SwiftUI

struct BatchRenameSheet: View {
    let paths: [String]
    let renamer: BatchRenamer
    let onCompleted: () -> Void
    let onDismiss: () -> Void

    @State private var findPattern: String = ""
    @State private var replaceTemplate: String = "{name}{ext}"
    @State private var useRegex: Bool = false
    @State private var caseSensitive: Bool = false
    @State private var startNumber: Int = 1
    @State private var errorMessage: String?
    @State private var statusMessage: String?

    private var spec: BatchRenameSpec {
        BatchRenameSpec(
            findPattern: findPattern,
            replaceTemplate: replaceTemplate,
            useRegex: useRegex,
            caseSensitive: caseSensitive,
            startNumber: startNumber
        )
    }

    private var previewItems: [RenamePreviewItem] {
        renamer.preview(paths: paths, spec: spec)
    }

    private var blockingConflicts: Int {
        previewItems.filter { $0.conflict != .none && $0.conflict != .unchanged }.count
    }

    private var actionableCount: Int {
        previewItems.filter(\.isActionable).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Batch Rename (\(paths.count) items)")
                    .font(.headline)
                Spacer()
                if renamer.canUndo {
                    Button("Undo Last Rename") {
                        do {
                            let tx = try renamer.undoLast()
                            statusMessage = "Undid \(tx.operations.count) rename(s)."
                            errorMessage = nil
                            onCompleted()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .controlSize(.small)
                }
            }

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                GridRow {
                    Text("Find:")
                        .foregroundStyle(.secondary)
                    TextField("Optional text or regex pattern (leave empty for full template)", text: $findPattern)
                        .textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("Replace / Template:")
                        .foregroundStyle(.secondary)
                    TextField("{name}{ext}", text: $replaceTemplate)
                        .textFieldStyle(.roundedBorder)
                }
            }

            HStack(spacing: 14) {
                Toggle("Regex", isOn: $useRegex)
                Toggle("Case Sensitive", isOn: $caseSensitive)
                Stepper("Start #: \(startNumber)", value: $startNumber, in: 0...99999)
                Spacer()
            }
            .font(.callout)

            Text("Tokens: {name}, {ext}, {num}, {num:03}, {date}, {parent}, {upper}, {lower}")
                .font(.caption)
                .foregroundStyle(.secondary)

            List(previewItems) { item in
                HStack(spacing: 8) {
                    Text(item.originalName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "arrow.right")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    Text(item.newName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(item.conflict == .none ? Color.primary : (item.conflict == .unchanged ? Color.secondary : Color.red))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    conflictBadge(item.conflict)
                }
                .font(.system(.caption, design: .monospaced))
            }
            .listStyle(.bordered)
            .frame(minHeight: 210)

            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.green)
            }

            HStack {
                Text("\(actionableCount) ready · \(blockingConflicts) conflict(s)")
                    .font(.caption)
                    .foregroundStyle(blockingConflicts > 0 ? .red : .secondary)
                Spacer()
                Button("Close", role: .cancel) {
                    onDismiss()
                }
                Button("Rename \(actionableCount) File(s)") {
                    do {
                        let tx = try renamer.execute(previewItems)
                        statusMessage = "Renamed \(tx.operations.count) file(s)."
                        errorMessage = nil
                        onCompleted()
                        onDismiss()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(actionableCount == 0 || blockingConflicts > 0)
            }
        }
        .padding(16)
        .frame(width: 680, height: 470)
    }

    @ViewBuilder
    private func conflictBadge(_ conflict: RenameConflict) -> some View {
        switch conflict {
        case .none:
            Text("OK")
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.green.opacity(0.18), in: Capsule())
                .foregroundStyle(.green)
        case .unchanged:
            Text("Same")
                .font(.caption2)
                .foregroundStyle(.secondary)
        case .duplicateTarget:
            Text("Duplicate")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
        case .destinationExists:
            Text("Exists")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
        case .emptyName, .invalidCharacters:
            Text("Invalid")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
        }
    }
}
