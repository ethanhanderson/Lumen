import LumenComponents
import SwiftUI

/// The sidebar: folders of design files (a folder opens and closes; its files are the libraries), the scenes on disk, and the library problems.
///
/// Launch (I-APP-RUN-3, CAVEATS C32): the column is in the first layout, but empty. The `List` builds after the first picture
/// (`AppModel.chromeReady`), because a sidebar `List` in the first layout cost about 90 ms of launch time.
/// The selected row is derived from the shown page (`AppModel.sidebarSelection`): there is no second selection to keep true.
/// It reads plain values (`AppModel.designIndex`, `sidebarFiles`), not `libraries`, so a stored edit does not run its body.
struct DesignSidebar: View {
    @Environment(AppModel.self) private var model
    /// Grows when the `List` writes nil (a Command-click on the selected row). The binding reads it, so the body runs again and the
    /// `List` reads the derived selection again: the row stays highlighted.
    @State private var deselects = 0

    var body: some View {
        if model.chromeReady {
            let revision = deselects
            let selection = Binding(
                get: { _ = revision; return model.sidebarSelection },
                set: { item in
                    if item == nil { deselects += 1 } else { model.selectSidebar(item) }
                })
            let files = model.sidebarFiles
            List(selection: selection) {
                Section("Design Files") {
                    ForEach(model.designIndex.folders) { folder in
                        DesignFolderGroup(folder: folder)
                    }
                    ForEach(model.designIndex.looseFiles) { file in
                        DesignFileLink(file: file)
                    }
                }
                if !files.isEmpty {
                    Section("Scenes on Disk") {
                        ForEach(files) { item in
                            Label(item.title, systemImage: item.group == "Saved" ? "doc" : "clock")
                                .lineLimit(1)
                                .tag(SidebarItem.file(item.id))
                                .help(item.url.path)
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .onAppear {
                LaunchProfile.mark("sidebar list appeared")
                revealSelectedFolder()
            }
            .onChange(of: model.selectedLibraryID) { revealSelectedFolder() }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !model.libraries.issues.isEmpty {
                    ProblemsRow(issues: model.libraries.issues)
                }
            }
        } else {
            Color.clear
        }
    }
}

extension DesignSidebar {
    /// Opens the folder that holds the selected design file, so the selected row is never hidden in a closed folder (I-APP-UI-5).
    /// It writes the stored state of the folder (`DesignFolderGroup.openKey`); the group reads it again.
    private func revealSelectedFolder() {
        guard let file = model.designIndex.file(model.selectedLibraryID), let folder = file.folderID else { return }
        let key = DesignFolderGroup.openKey(folder)
        // An unset key reads as open (the default), so only a stored false changes.
        if UserDefaults.standard.object(forKey: key) as? Bool == false { UserDefaults.standard.set(true, forKey: key) }
    }
}

/// One folder of design files: a disclosure group. A click on its row opens or closes it; it is not a page target. The open state is
/// stored per folder (`sidebar.folder.<id>.open`, default open).
private struct DesignFolderGroup: View {
    let folder: DesignFolderSummary
    @AppStorage private var isOpen: Bool

    init(folder: DesignFolderSummary) {
        self.folder = folder
        _isOpen = AppStorage(wrappedValue: true, Self.openKey(folder.id))
    }

    static func openKey(_ id: String) -> String { "sidebar.folder.\(id).open" }

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            ForEach(folder.files) { file in
                DesignFileLink(file: file)
            }
        } label: {
            DesignFolderRow(folder: folder)
                .contentShape(Rectangle())
                .onTapGesture { isOpen.toggle() }
        }
    }
}

/// A design file row that the `List` selects: its tag is the library id.
private struct DesignFileLink: View {
    @Environment(AppModel.self) private var model
    let file: DesignFileSummary

    var body: some View {
        DesignFileRow(file: file)
            .tag(SidebarItem.library(file.id))
            .contextMenu {
                Button("Reload Libraries") { model.reloadLibraries() }
            }
    }
}

/// One folder: its symbol, its name and how many design files it holds.
private struct DesignFolderRow: View, Equatable {
    let folder: DesignFolderSummary

    var body: some View {
        Label {
            HStack {
                Text(folder.name)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(folder.files.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: folder.symbol)
        }
        .accessibilityElement(children: .combine)
    }
}

/// One design file: its symbol, its name, and how much it holds. It takes only what it shows, as an `Equatable` value.
private struct DesignFileRow: View, Equatable {
    let file: DesignFileSummary

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .lineLimit(1)
                Text("\(file.pageCount) \(file.pageCount == 1 ? "page" : "pages") · \(file.frameCount) \(file.frameCount == 1 ? "frame" : "frames")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        } icon: {
            Image(systemName: file.symbol)
        }
        .accessibilityElement(children: .combine)
    }
}

/// The library issues (a bad manifest or scene file): one row at the bottom of the sidebar that opens a list of them.
struct ProblemsRow: View {
    let issues: [LibraryIssue]
    @State private var isShown = false

    /// A stable id for each issue: its path and its message. The same issue keeps its row when the list changes.
    private var rows: [(id: String, issue: LibraryIssue)] {
        var seen: [String: Int] = [:]
        return issues.map { issue in
            let base = "\(issue.path)|\(issue.message)"
            seen[base, default: 0] += 1
            // Two identical issues (the same path and message) get the number of the repeat, so the ids stay unique.
            return (seen[base] == 1 ? base : "\(base)|\(seen[base] ?? 0)", issue)
        }
    }

    var body: some View {
        Button { isShown.toggle() } label: {
            Label("\(issues.count) \(issues.count == 1 ? "Problem" : "Problems")", systemImage: "exclamationmark.triangle")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(issues.count) library problems")
        .accessibilityLabel("Library problems")
        .popover(isPresented: $isShown) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows, id: \.id) { row in
                        Label((row.issue.path as NSString).lastPathComponent, systemImage: row.issue.severity == .error ? "exclamationmark.triangle" : "info.circle")
                            .help(row.issue.description)
                        Text(row.issue.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 360, height: min(CGFloat(issues.count) * 56 + 32, 360))
        }
    }
}
