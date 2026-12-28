using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Snap;

namespace Rasm.Grasshopper.Canvases;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ObjectPlacement {
    internal PlacementRule Rule { get; }

    private ObjectPlacement(PlacementRule rule) => Rule = rule;

    public Nomen Nomen => Rule.Nomen;

    // --- [KINDS]

    public static ObjectPlacement Level { get; } = new(new PlacementRule.Level());

    public static ObjectPlacement Tidy { get; } = new(new PlacementRule.Tidy());

    public static ObjectPlacement Layered { get; } = new(new PlacementRule.Layered());

    public static ObjectPlacement Align(Orientation axis, float edge, Option<float> coordinate = default) => new(new PlacementRule.Align(axis, edge, coordinate));

    public static ObjectPlacement Space(Orientation axis, Option<int> gap = default) => new(new PlacementRule.Space(axis, gap));

    public static ObjectPlacement Within(RectangleF bounds) => new(new PlacementRule.Frame(bounds));

    public static ObjectPlacement SnapTo(SnapSpace snaps, Option<double> cutoff = default)
        => new(new PlacementRule.Grid(snaps, cutoff.ForAll(static reach => reach >= 0d)
            ? cutoff.IfNone(double.MaxValue) : throw new ArgumentOutOfRangeException(nameof(cutoff), cutoff, message: null)));

    internal static Seq<Func<SnappingSettings, ObjectPlacement>> Usual { get; } =
        LayoutAxes.All.Bind(static axis => PlacementRule.Sides.Map(edge => fun((SnappingSettings _) => Align(axis, edge))))
            + LayoutAxes.All.Bind(static axis => Seq(
                fun((SnappingSettings _) => Space(axis)),
                fun((SnappingSettings settings) => Space(axis, axis.Gap(settings)))))
            + Seq(fun(static (SnappingSettings _) => Level), fun(static (SnappingSettings _) => Tidy), fun(static (SnappingSettings _) => Layered));

    // --- [ARRANGEMENT]

    public static Seq<(IDocumentObject Object, PointF Pivot)> Arranged(Document document, Seq<IDocumentObject> objects, Seq<ObjectPlacement> placements, SnappingSettings settings)
        => PlacementRule.Arranged(document, objects, placements.Map(static placement => placement.Rule).Strict(), settings);
}
