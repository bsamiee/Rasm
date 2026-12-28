import Inspector
import SwiftUI

// --- [ENTRY_POINTS] --------------------------------------------------------------------

@main struct InspectorMain: App {
    var body: some Scene { Window("Interface Inspector", id: "inspector") { InspectorView().frame(minWidth: 740, minHeight: 460) }.defaultSize(width: 1120, height: 700) }
}
