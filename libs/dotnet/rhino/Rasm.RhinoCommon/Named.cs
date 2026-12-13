using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Viewport;

namespace Rasm.RhinoCommon;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class NamedStates {
    public static Seq<NamedTable> Tables { get; } =
        [LayerStates.Table, NamedViews.Table, ConstructionPlanes.Table, NamedPosition.Table, Snapshots.Table, NamedSelection.Table, Markups.Table];

    public static ReadModel<Seq<NamedEntry>> Catalog { get; } = NamedTable.Catalog(Tables);
}
