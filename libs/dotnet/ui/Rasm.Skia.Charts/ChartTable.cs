using Rasm.Editing;
using Rasm.Skia.Figures;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SeriesTable(Key Key, string Name, Option<string> Unit, SeriesSummary Summary, Seq<TabularDatum> Rows, Option<Histogram> Binned);

public sealed record ChartTable(string Title, PlotPlane Plane, Seq<SeriesTable> Series, Option<LinkedCursor> Cursor);
