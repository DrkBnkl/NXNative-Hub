import SwiftUI

// MARK: - Review sheet for a dropped update NSP

struct UpdateDropSheet: View {
    @EnvironmentObject private var updateDrop: UpdateDropManager
    @EnvironmentObject private var importManager: ImportBatchManager
    @EnvironmentObject private var buildManager: BuildManager
    @EnvironmentObject private var buildMonitor: ActiveBuildMonitor
    @State private var removeSource = true

    /// Batch conversion, single build or a build started in Terminal: any of them may read from the drive.
    private var buildIsRunning: Bool {
        importManager.isConverting || buildManager.isRunning || buildMonitor.activeBuild != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            Divider()
            checkList
            if let plan = updateDrop.plan, updateDrop.phase == .review {
                planView(plan)
            }
            if let reason = updateDrop.blockReason, updateDrop.phase == .review {
                Label(reason, systemImage: "xmark.octagon.fill")
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if updateDrop.phase == .analyzing || updateDrop.phase == .installing {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: updateDrop.progress)
                    Text(updateDrop.stepText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if updateDrop.phase == .finished {
                Label(updateDrop.resultText,
                      systemImage: updateDrop.resultIsError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                    .foregroundStyle(updateDrop.resultIsError ? Color.red : Color.green)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(20)
        .frame(width: 520)
        .frame(minHeight: 340)
        .onChange(of: updateDrop.plan?.source) { _, _ in
            // Default: tidy up a file that was copied onto the drive by hand; leave files elsewhere (NAS) alone.
            removeSource = updateDrop.plan?.sourceOnSameVolume ?? false
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "arrow.down.doc.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(tr("Update übernehmen", "Add Update"))
                    .font(.headline)
                Text(updateDrop.fileName)
                    .font(.callout.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if updateDrop.queuedCount > 0 {
                Text(tr("+\(updateDrop.queuedCount) weitere", "+\(updateDrop.queuedCount) more"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var checkList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(updateDrop.checks) { check in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: check.passed ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(check.passed ? Color.green : Color.red)
                    Text(check.title)
                        .fontWeight(.medium)
                    Text(check.detail)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                }
                .font(.callout)
            }
        }
    }

    private func planView(_ plan: UpdateDropManager.Plan) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 6) {
                LabeledContent(tr("Ziel", "Target")) {
                    Text(plan.target.lastPathComponent)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                LabeledContent(tr("Ordner", "Folder")) {
                    Text(plan.gameFolder.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !plan.replacedUpdates.isEmpty {
                    LabeledContent(tr("In den Papierkorb", "To the Trash")) {
                        VStack(alignment: .trailing, spacing: 2) {
                            ForEach(plan.replacedUpdates, id: \.url) { old in
                                Text(old.url.lastPathComponent)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                    }
                }
                Toggle(plan.sourceOnSameVolume
                       ? tr("Datei verschieben statt kopieren (Original verschwindet von seinem Platz)",
                            "Move the file instead of copying it (the original leaves its place)")
                       : tr("Quelldatei danach in den Papierkorb legen", "Move the source file to the Trash afterwards"),
                       isOn: $removeSource)
                    .padding(.top, 4)
            }
            .font(.callout)
            .padding(4)
        }
    }

    @ViewBuilder
    private var buttons: some View {
        HStack {
            if updateDrop.queuedCount > 0, updateDrop.phase == .review || updateDrop.phase == .finished {
                Button(tr("Alle abbrechen", "Cancel All")) { updateDrop.cancelAll() }
            }
            Spacer()
            switch updateDrop.phase {
            case .review:
                Button(tr("Abbrechen", "Cancel"), role: .cancel) { updateDrop.dismissCurrent() }
                    .keyboardShortcut(.cancelAction)
                if updateDrop.plan != nil {
                    Button(tr("Übernehmen", "Add Update")) {
                        updateDrop.install(removeSource: removeSource, buildIsRunning: buildIsRunning) {
                            importManager.scanImportFolder()
                        }
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(buildIsRunning)
                    .help(buildIsRunning ? tr("Erst nach dem laufenden Build möglich", "Possible once the running build has finished") : "")
                }
            case .finished:
                Button(updateDrop.queuedCount > 0 ? tr("Weiter", "Next") : tr("Fertig", "Done")) {
                    updateDrop.dismissCurrent()
                }
                .keyboardShortcut(.defaultAction)
            case .analyzing, .installing, .idle:
                EmptyView()
            }
        }
    }
}
