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

    public static IO<Seq<UnitsNet.Length>> Parse(string text, LengthUnit unit)
        => IO.lift(Millimeters(unit)).Bind(metric => use(Products.Of(() => Linetype.CreateFromPatternString(text, metric)))).Map(Pattern).Bracket();

    public static IO<string> Text(Seq<UnitsNet.Length> pattern, LengthUnit unit)
        => (from metric in IO.lift(Millimeters(unit))
            from scratch in use(static () => new Linetype())
            from written in SetPattern(pattern).Run(scratch)
            select written.PatternString(metric)).Bracket();

    private static Fin<bool> Millimeters(LengthUnit unit)
        => unit == LengthUnit.Millimeters || unit == LengthUnit.Inches ? unit == LengthUnit.Millimeters : Fault.Of(RhinoReason.Unsupported, unit);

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
            row.SetTaper(startWidth, waist.IfNone(Point2d.Unset), endWidth);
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
            .Map(current => new LinetypeTableState(current, doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale))).OnMainThread;

    public static IO<Unit> WriteTable(RhinoDoc doc, LinetypeTableState state)
        => (from source in IO.lift(Conversions.Known(state.CurrentLinetypeSource))
            from scale in IO.lift(Fault.Unless(state.LinetypeScale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, state.LinetypeScale))
            from current in state.Current switch {
                LinetypeRef.ByLayer => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromLayer, RhinoReason.Declined, state)),
                LinetypeRef.ByParent => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromParent, RhinoReason.Declined, state)),
                LinetypeRef.Continuous or LinetypeRef.Row => state.Current.Resolve(doc).Bind(index => Table.MakeCurrent(doc, new ComponentRef<Linetype>.ByIndex(index))),
            }
            from written in IO.lift(() => { (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale) = (source, state.LinetypeScale); })
            select written).OnMainThread;

    // --- [PREVIEW]

    public static IO<Seq<LinetypePreview>> Preview(Seq<Linetype> linetypes, Size pixels)
        => (from valid in IO.lift(Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels))
            from curve in use(() => new LineCurve(Point3d.Origin, new Point3d(pixels.Width, 0d, 0d)))
            let extent = linetypes.Choose(static line => Conversions.Present(line.ShapeBounds).Map(static bounds => bounds.Diagonal.Y)).Max(0d)
            from previews in linetypes.MapM(line =>
                (from copy in use(() => new Linetype(line) { WidthUnits = UnitSystem.None })
                 let period = copy.PatternLength
                 let factor = copy.SegmentCount > 1 && period > 0d && (pixels.Width / period is < 5d or > 50d) ? pixels.Width / (5d * period) : 1d
                 from resized in unless(factor == 1d, Products.Accepted(() => copy.SetSegments(Segments(copy).Map(length => length * factor)))).As()
                 from preview in Preview(curve, copy, pixels, extent > 0d ? 0.6d * pixels.Height / extent : factor)
                 select preview).Bracket())
            select previews).Bracket().OnMainThread;

    public static IO<LinetypePreview> Preview(Curve curve, Linetype linetype, Size pixels, double scale)
        => IO.lift(() => {
            Seq<Seq<Vector2>> Channel(int kind)
                => toSeq(DrawingUtilities.CreateLinetypePreviewGeometryEx(curve, linetype, pixels.Width, pixels.Height, scale, kind))
                    .Map(static run => toSeq(run).Map(static point => new Vector2(point.X, point.Y)).Strict()).Strict();
            return Fault.Unless(pixels is { Width: > 0, Height: > 0 } && scale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (pixels, scale))
                .Map(_ => new LinetypePreview(Channel(0), Channel(1), Channel(2)));
        }).OnMainThread;
}
