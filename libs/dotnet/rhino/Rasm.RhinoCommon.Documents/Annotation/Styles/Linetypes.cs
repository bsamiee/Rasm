using System.Drawing;
using System.Numerics;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LinetypeTableState(LinetypeRef Current, ObjectLinetypeSource CurrentLinetypeSource, double LinetypeScale);

public sealed record LinetypePreview(Seq<Seq<Vector2>> Dashes, Seq<Seq<Vector2>> CurveShapes, Seq<Seq<Vector2>> TextSurfaceShapes);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Linetypes : CurrentTable<Linetype> {

    // --- [ROWS]

    private Linetypes() { }

    public static Linetypes Table { get; } = new();

    protected override RhinoDocCommonTable<Linetype> Host(RhinoDoc doc) => doc.Linetypes;

    public override IO<Linetype> Find(RhinoDoc doc, ComponentRef<Linetype> address)
        => address switch {
            ComponentRef<Linetype>.ByIndex { Index: < 0 and var index } => IO.lift(() => Conversions.Required(doc.Linetypes.FindIndex(index), subject: address)).OnMainThread,
            ComponentRef<Linetype>.ByIndex or ComponentRef<Linetype>.ById or ComponentRef<Linetype>.ByName => base.Find(doc, address),
        };

    protected override Linetype Fresh() => new();

    protected override Linetype Copy(Linetype live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.Linetypes.GetUnusedLinetypeName();

    protected override int Insert(RhinoDoc doc, Linetype row) => doc.Linetypes.Add(row);

    protected override Option<Func<RhinoDoc, Linetype, int>> Reference => Some<Func<RhinoDoc, Linetype, int>>(static (doc, row) => doc.Linetypes.AddReferenceLinetype(row));

    protected override bool Write(RhinoDoc doc, Linetype row, int index) => doc.Linetypes.Modify(row, index, quiet: true);

    protected override int CurrentIndex(RhinoDoc doc) => doc.Linetypes.CurrentLinetypeIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true);

    protected override Option<Func<RhinoDoc, int>> Unused => Some<Func<RhinoDoc, int>>(static doc => doc.Linetypes.PurgeUnused());

    protected override Func<Linetype, bool> InUse(RhinoDoc doc) {
        Func<Linetype, bool> styled = SectionStyles.Uses<Linetype>(doc, static style => style.BoundaryLinetypeIndex);
        return row => row.InUse || row.Index == doc.Linetypes.CurrentLinetypeIndex || styled(row);
    }

    // --- [PATTERN]

    public static Seq<UnitsNet.Length> Pattern(Linetype linetype) => Segments(linetype).Map(static length => UnitsNet.Length.FromMillimeters(Quantities.Exact(length))).Strict();

    public static Step<Linetype> SetPattern(Seq<UnitsNet.Length> pattern) => SetSegments(pattern.Map(static length => length.Millimeters.ToDouble()).Strict());

    public static IO<Seq<UnitsNet.Length>> Parse(string text, bool millimeters)
        => use(Products.Of(() => Linetype.CreateFromPatternString(text, millimeters))).Map(Pattern).Bracket();

    public static IO<string> Text(Seq<UnitsNet.Length> pattern, bool millimeters)
        => (from scratch in use(static () => new Linetype())
            from written in SetPattern(pattern).Run(scratch)
            select written.PatternString(millimeters)).Bracket();

    private static Seq<double> Segments(Linetype linetype)
        => toSeq(Range(0, linetype.SegmentCount)).Map(index => {
            linetype.GetSegment(index, out double length, out bool solid);
            return solid ? length : -length;
        }).Strict();

    private static Step<Linetype> SetSegments(Seq<double> segments)
        => Step.Of<Linetype>(row => !segments.IsEmpty && row.SetSegments(segments)) with { Holds = Some<Func<Linetype, bool>>(row => Segments(row) == segments) };

    // --- [TAPER]

    public static Step<Linetype> SetTaper(double startWidth, Option<Point2d> waist, double endWidth) {
        Seq<Point2d> points = [new Point2d(0d, startWidth), .. waist.ToSeq(), new Point2d(1d, endWidth)];
        return Step.Of<Linetype>(row => {
            waist.Match(Some: point => row.SetTaper(startWidth, point, endWidth), None: () => row.SetTaper(startWidth, endWidth));
            return Held(row);
        }) with { Holds = Some(Held) };

        bool Held(Linetype row) => toSeq(row.GetTaperPoints()) == points;
    }

    // --- [STANDARD]

    public static string Name(LineType type, LineWidth width) => StyleSets.Sized($"ISO 128 {type.Key}", width);

    public static RowSpec<Linetype> Standard(LineType type, LineWidth width, LineCap cap)
        => new(Name(type, width), [SetPattern(toSeq(type.Pattern(width, cap))), Step.Write<Linetype>(row => IO.lift(() => {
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
        => from source in state.Current switch {
               LinetypeRef.ByLayer => IO.pure(ObjectLinetypeSource.LinetypeFromLayer),
               LinetypeRef.ByParent => IO.pure(ObjectLinetypeSource.LinetypeFromParent),
               LinetypeRef.Continuous or LinetypeRef.Row => state.Current.Resolve(doc).Bind(index => Table.MakeCurrent(doc, new ComponentRef<Linetype>.ByIndex(index))).Map(_ => state.CurrentLinetypeSource),
           }
           from written in IO.lift(() => { (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale) = (source, state.LinetypeScale); })
           select written;

    // --- [PREVIEW]

    private const double Span = 50d;

    public static IO<Seq<LinetypePreview>> Preview(Seq<Linetype> linetypes, Size pixels)
        => (from curve in use(static () => new LineCurve(Point3d.Origin, new Point3d(Span, 0d, 0d)))
            from extent in IO.lift(() => linetypes.Choose(static linetype => Conversions.Present(linetype.ShapeBounds).Map(static bounds => bounds.Diagonal.Y)).Max(0d))
            from previews in linetypes.MapM(linetype => Previewed(curve, linetype, pixels, extent))
            select previews).Bracket();

    private static IO<LinetypePreview> Previewed(Curve curve, Linetype linetype, Size pixels, double extent)
        => (from copy in use(() => new Linetype(linetype) { WidthUnits = UnitSystem.None })
            let factor = copy.SegmentCount > 1 && copy.PatternLength > 0d && (Span / copy.PatternLength is < 5d or > 50d) ? 10d / copy.PatternLength : 1d
            from rescaled in EditStage.InPlace<Linetype>().Apply(copy, [SetSegments(Segments(copy).Map(length => length * factor).Strict())])
            let scale = extent > 0d ? 0.6d * Span * pixels.Height / pixels.Width / extent : factor
            select new LinetypePreview(Channel(curve, rescaled, pixels, scale, 0), Channel(curve, rescaled, pixels, scale, 1), Channel(curve, rescaled, pixels, scale, 2))).Bracket();

    private static Seq<Seq<Vector2>> Channel(Curve curve, Linetype linetype, Size pixels, double scale, int kind)
        => toSeq(DrawingUtilities.CreateLinetypePreviewGeometryEx(curve, linetype, pixels.Width, pixels.Height, scale, kind))
            .Map(static run => toSeq(run).Map(static point => new Vector2(point.X, point.Y)).Strict())
            .Strict();
}
