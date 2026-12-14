using System.Drawing;
using System.Numerics;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LinetypeTableState(LinetypeRef Current, ObjectLinetypeSource CurrentLinetypeSource, double LinetypeScale);

public sealed record LinetypePreview(Seq<Seq<Vector2>> Dashes, Seq<Seq<Vector2>> CurveShapes, Seq<Seq<Vector2>> TextSurfaceShapes);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Linetypes {

    // --- [ROWS]

    public static TableKind<Linetype> Kind { get; } = new(
        static doc => doc.Linetypes,
        static () => new Linetype(),
        static live => new Linetype(live),
        static (doc, row) => doc.Linetypes.Add(row),
        static (doc, row, index) => doc.Linetypes.Modify(row, index, quiet: true),
        static doc => doc.Linetypes.GetUnusedLinetypeName()) {
        InUse = static doc => {
            HashSet<int> sectioned = toHashSet(SectionStyles.Kind.Live(doc).Map(static style => style.BoundaryLinetypeIndex));
            return row => row.InUse || row.Index == doc.Linetypes.CurrentLinetypeIndex || sectioned.Contains(row.Index);
        },
        Unchanged = Some(Unchanged),
    };

    public static TableKind<Linetype> References { get; } = Kind with { Add = static (doc, row) => doc.Linetypes.AddReferenceLinetype(row) };

    internal static bool Unchanged(Linetype live, Linetype staged)
        => !live.HasShapes && !staged.HasShapes && StyleTables.Same(live, staged, static row => (
            Segments(row), row.Width, row.WidthUnits, Taper(row), row.LineCapStyle, row.LineJoinStyle, row.AlwaysModelDistances, UserStrings.Of(row.GetUserStrings())));

    // --- [PATTERN]

    public static Seq<UnitsNet.Length> Pattern(Linetype linetype) => Segments(linetype).Map(static length => UnitsNet.Length.FromMillimeters(Quantities.Exact(length))).Strict();

    public static RowEdit<Linetype> SetPattern(Seq<UnitsNet.Length> pattern) => SetSegments(pattern.Map(static length => length.Millimeters.ToDouble()).Strict());

    public static IO<Seq<UnitsNet.Length>> Parse(string text, bool millimeters)
        => use(Products.Of(() => Linetype.CreateFromPatternString(text, millimeters))).Map(Pattern).Bracket();

    public static IO<string> Text(Seq<UnitsNet.Length> pattern, bool millimeters)
        => (from scratch in use(static () => new Linetype())
            from written in SetPattern(pattern).Write.Run(scratch)
            select written.PatternString(millimeters)).Bracket();

    private static Seq<double> Segments(Linetype linetype)
        => toSeq(Range(0, linetype.SegmentCount)).Map(index => {
            linetype.GetSegment(index, out double length, out bool solid);
            return solid ? length : -length;
        }).Strict();

    private static RowEdit<Linetype> SetSegments(Seq<double> segments) {
        return new(Step.Of<Linetype>(row => Held(row) || (!segments.IsEmpty && row.SetSegments(segments))), Some(Held));

        bool Held(Linetype row) => Segments(row) == segments;
    }

    // --- [TAPER]

    public static RowEdit<Linetype> SetTaper(double startWidth, Option<Point2d> waist, double endWidth) {
        Seq<Point2d> points = [new Point2d(0d, startWidth), .. waist.ToSeq(), new Point2d(1d, endWidth)];
        return new(
            Step.Of<Linetype>(row => {
                waist.Match(Some: point => row.SetTaper(startWidth, point, endWidth), None: () => row.SetTaper(startWidth, endWidth));
                return Held(row);
            }),
            Some(Held));

        bool Held(Linetype row) => Taper(row) == points;
    }

    private static Seq<Point2d> Taper(Linetype linetype) => toSeq(linetype.GetTaperPoints());

    // --- [STANDARD]

    public static string Name(LineType type, LineWidth width)
        => StyleTables.Sized($"ISO 128 {type.Key}", width);

    public static RowSpec<Linetype> Standard(LineType type, LineWidth width, LineCap cap)
        => new(Name(type, width), [SetPattern(toSeq(type.Pattern(width, cap))), Rows.Write<Linetype>(row => IO.lift(() => {
            (row.Width, row.WidthUnits, row.LineCapStyle) = (width.Width.Millimeters.ToDouble(), UnitSystem.Millimeters, cap.Map(butt: LineCapStyle.Flat, round: LineCapStyle.Round));
            row.RemoveTaper();
            row.RemoveAllShapes();
            row.DeleteAllUserStrings();
        }))]);

    // --- [TABLES]

    public static IO<LinetypeTableState> ReadTable(RhinoDoc doc)
        => IO.lift(() => Conversions.Required(LinetypeRef.FromHost(doc.Linetypes.CurrentLinetypeIndex))
            .Map(current => new LinetypeTableState(current, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale)));

    public static IO<Unit> WriteTable(RhinoDoc doc, LinetypeTableState state)
        => from index in state.Current.Resolve(doc)
           from current in unless(doc.Linetypes.CurrentLinetypeIndex == index, Products.Accepted(() => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true))).As()
           from source in IO.lift(() => { (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale) = (state.CurrentLinetypeSource, state.LinetypeScale); })
           select source;

    // --- [FILES]

    public static IO<Seq<RowSpec<Linetype>>> ReadFile(InputPath path)
        => Products.Acquired(Products.Many(() => Linetype.ReadFromFile(path))).Map(static rows => rows.Map(static row => StyleTables.Copied(Kind, row)).Strict());

    public static IO<Committed<RowChanges<ComponentIdentity>>> Import(RhinoDoc doc, InputPath path, string name, RedrawPolicy redraw)
        => ReadFile(path).Bind(rows => StyleTables.Reconcile(doc, new StyleSpec { Linetypes = rows }, name, redraw)).Bracket();

    // --- [PREVIEW]

    private const double Span = 50d;

    public static IO<Seq<LinetypePreview>> Preview(Seq<Linetype> linetypes, Size pixels)
        => (from curve in use(static () => new LineCurve(Point3d.Origin, new Point3d(Span, 0d, 0d)))
            from extent in IO.lift(() => linetypes.Choose(static linetype => Conversions.Present(linetype.ShapeBounds).Map(static bounds => bounds.Diagonal.Y)).Max(0d))
            from previews in linetypes.TraverseM(linetype => Previewed(curve, linetype, pixels, extent)).As()
            select previews).Bracket();

    private static IO<LinetypePreview> Previewed(Curve curve, Linetype linetype, Size pixels, double extent)
        => (from copy in use(() => new Linetype(linetype) { WidthUnits = UnitSystem.None })
            let factor = copy.SegmentCount > 1 && copy.PatternLength > 0d && (Span / copy.PatternLength is < 5d or > 50d) ? 10d / copy.PatternLength : 1d
            from rescaled in SetSegments(Segments(copy).Map(length => length * factor).Strict()).Write.Run(copy)
            let scale = extent > 0d ? 0.6d * Span * pixels.Height / pixels.Width / extent : factor
            select new LinetypePreview(Channel(curve, rescaled, pixels, scale, 0), Channel(curve, rescaled, pixels, scale, 1), Channel(curve, rescaled, pixels, scale, 2))).Bracket();

    private static Seq<Seq<Vector2>> Channel(Curve curve, Linetype linetype, Size pixels, double scale, int kind)
        => toSeq(DrawingUtilities.CreateLinetypePreviewGeometryEx(curve, linetype, pixels.Width, pixels.Height, scale, kind))
            .Map(static run => toSeq(run).Map(static point => new Vector2(point.X, point.Y)).Strict())
            .Strict();
}
