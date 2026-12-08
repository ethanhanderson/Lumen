import LumenComponents
import SwiftUI

/// One page in the picker.
struct PageChoice: Identifiable, Equatable {
    /// `<library id>/<category id>`.
    var key: String
    var title: String
    /// The id of the design file (the library) that holds the page. Two libraries may share a name; an id is unique.
    var libraryID: String
    /// An SF Symbols name (the category symbol).
    var symbol = "square.grid.2x2"

    var id: String { key }
}

/// The toolbar control that picks the page of the selected design file. Up to `segmentedLimit` pages: a segmented picker (symbol and
/// name). More pages: a menu-style picker that shows the current page. The count decides, not the width, so the form is stable while
/// the window resizes. Command-1 to 9 pick the pages from the View menu (`LumenApp`).
struct PageControl: View {
    @Environment(AppModel.self) private var model

    /// The most pages that show as segments. The NCBF file has 9 pages (menu), Examples has 4 (segments).
    static let segmentedLimit = 5

    var body: some View {
        let selection = Binding(get: { model.category ?? "" }, set: { model.choosePage($0) })
        picker(selection, count: model.designFilePages.count)
            .labelsHidden()
            // The window sets icon-only labels for the toolbar. The pages need their names.
            .labelStyle(.titleAndIcon)
            .fixedSize()
            .help("Show another page of this design file")
            .accessibilityIdentifier(CanvasID.pagePicker)
    }

    @ViewBuilder
    private func picker(_ selection: Binding<String>, count: Int) -> some View {
        if count <= Self.segmentedLimit {
            Picker("Page", selection: selection) { items }
                .pickerStyle(.segmented)
        } else {
            Picker("Page", selection: selection) { items }
                .pickerStyle(.menu)
        }
    }

    private var items: some View {
        ForEach(model.designFilePages) { page in
            Label(page.title, systemImage: page.symbol).tag(page.key)
        }
    }
}
