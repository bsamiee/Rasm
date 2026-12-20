using System.Drawing;
using System.Numerics;
using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Annotation.Styles;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LinetypeTableState(LinetypeRef Current, ObjectLinetypeSource CurrentLinetypeSource, double LinetypeScale);

public sealed record LinetypePreview(Seq<Seq<Vector2>> Dashes, Seq<Seq<Vector2>> CurveShapes, Seq<Seq<Vector2>> TextSurfaceShapes);

public sealed record LinetypeShape(GeometryBase Geometry, double LocalOffset);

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

    public static Step<Linetype> SetPattern(Seq<UnitsNet.Length> pattern) {
        Seq<double> segments = pattern.Map(static length => length.Millimeters.ToDouble()).Strict();
        return Step.Of<Linetype>(row => !segments.IsEmpty && row.SetSegments(segments)) with { Holds = Some<Func<Linetype, bool>>(row => Segments(row) == segments) };
    }

    public static Step<Linetype> ClearPattern()
        => Step.Of<Linetype>(static row => row.ClearPattern()) with { Holds = Some<Func<Linetype, bool>>(static row => row.SegmentCount is 0) };

    public static Step<Linetype> SetAlwaysModelDistances(bool value)
        => Step.Set<Linetype, bool>(static row => row.AlwaysModelDistances, static (row, held) => row.AlwaysModelDistances = held, value);

    public static Step<Linetype> SetLineJoinStyle(LineJoinStyle join)
        => Step.Write<Linetype>(row => IO.lift(() => Conversions.Known(join).Map(valid => {
            row.LineJoinStyle = valid;
            return unit;
        }))) with { Holds = Some<Func<Linetype, bool>>(row => row.LineJoinStyle == join) };

    public static Step<Linetype> SetWidthUnits(UnitSystem units)
        => Step.Write<Linetype>(row => IO.lift(() => Conversions.Known(units).Map(valid => {
            row.WidthUnits = valid;
            return unit;
        }))) with { Holds = Some<Func<Linetype, bool>>(row => row.WidthUnits == units) };

    public static IO<Seq<UnitsNet.Length>> Parse(string text, LengthUnit unit)
        => IO.lift(Millimeters(unit)).Bind(metric => use(Calls.Of(() => Linetype.CreateFromPatternString(text, metric)))).Map(Pattern).Bracket();

    public static IO<string> Text(Seq<UnitsNet.Length> pattern, LengthUnit unit)
        => (from metric in IO.lift(Millimeters(unit))
            from scratch in use(static () => new Linetype())
            from written in SetPattern(pattern).Run(scratch)
            select written.PatternString(metric)).Bracket();

    private static Fin<bool> Millimeters(LengthUnit unit) => unit == LengthUnit.Millimeters ? true : unit == LengthUnit.Inches ? false : Fault.Of(RhinoReason.Unsupported, unit);

    private static Seq<double> Segments(Linetype linetype)
        => toSeq(Range(0, linetype.SegmentCount)).Map(index => {
            linetype.GetSegment(index, out double length, out bool solid);
            return solid ? length : -length;
        }).Strict();

    // --- [TAPER]

    public static Step<Linetype> SetTaper(double startWidth, Option<Point2d> waist, double endWidth) {
        Seq<Point2d> points = [new Point2d(0d, startWidth), .. waist.ToSeq(), new Point2d(1d, endWidth)];
        return Step.Of<Linetype>(row => {
            row.SetTaper(startWidth, waist.IfNone(Point2d.Unset), endWidth);
            return Held(row);
        }) with { Holds = Some(Held) };

        bool Held(Linetype row) => toSeq(row.GetTaperPoints()) == points;
    }

    public static unsafe Step<Linetype> SetTaper(Seq<Point2d> points) {
        Seq<Point2d> ordered = points.Strict();
        return Step.Write<Linetype>(row => Native.Available
            ? IO.lift(() => Native.Pinned(ordered.Map(static pt => new rhino_point2d { x = pt.X, y = pt.Y }), pinned =>
                Native.Value<byte>(ordered.Count, _ => DocumentNative.rhino_linetype_taper_set((void*)Native.NonConstPointer(row), pinned, (nuint)ordered.Count), row))).Map(unit)
            : ordered.Count switch {
                0 => IO.lift(row.RemoveTaper),
                2 when ordered[0].X is 0d && ordered[1].X is 1d => IO.lift(() => {
                    row.SetTaper(ordered[0].Y, ordered[1].Y);
                    return Fault.Unless(toSeq(row.GetTaperPoints()) == ordered, RhinoReason.Declined, ordered);
                }),
                3 when ordered[0].X is 0d && ordered[2].X is 1d => IO.lift(() => {
                    row.SetTaper(ordered[0].Y, ordered[1], ordered[2].Y);
                    return Fault.Unless(toSeq(row.GetTaperPoints()) == ordered, RhinoReason.Declined, ordered);
                }),
                _ => IO.fail<Unit>(Native.Unavailable),
            }) with { Holds = Some<Func<Linetype, bool>>(row => toSeq(row.GetTaperPoints()) == ordered) };
    }

    public static Step<Linetype> RemoveTaper()
        => Step.Write<Linetype>(static row => IO.lift(row.RemoveTaper)) with { Holds = Some<Func<Linetype, bool>>(static row => row.GetTaperPoints().Length is 0) };

    // --- [SHAPES]

    public static IO<Seq<LinetypeShape>> Shapes(Linetype linetype)
        => Scopes.Acquired(IO.lift(() => ReadShapes(linetype)), static shapes => IO.lift(() => Calls.Disposed(shapes.Map(static shape => shape.Geometry)))).OnMainThread;

    internal static unsafe Fin<Seq<LinetypeShape>> ReadShapes(Linetype linetype)
        => Native.Available
            ? Native.Rows<rhino_linetype_shape, (Option<GeometryBase> Geometry, double Offset)>(
                    linetype.Name,
                    static row => (Optional(Interop.CreateFromNativePointer((nint)row.geometry)), row.local_offset),
                    rows => DocumentNative.rhino_linetype_shapes_read((void*)Native.ConstPointer(linetype), *rows),
                    linetype)
                .Bind(rows => Calls.Each(rows, (row, index) => Conversions.Required(row.Geometry, index, linetype.Name).Map(held => new LinetypeShape(held, row.Offset)))
                    .MapFail(error => Calls.Disposed(rows.Choose(static row => row.Geometry)).Return(error)))
            : Native.Unavailable;

    internal static T WithShapes<T>(Linetype linetype, Func<Seq<LinetypeShape>, T> read, Func<Error, T> unavailable)
        => ReadShapes(linetype).Match(rows => {
            try { return read(rows); } finally { _ = Calls.Disposed(rows.Map(static row => row.Geometry)); }
        }, unavailable);

    // --- [STANDARD]

    public static string Name(StrokeStyle style)
        => StyleSets.Sized(style.Cap.Map(butt: $"ISO 128 {style.Type.Key}", round: $"ISO 128 {style.Type.Key} Round"), style.Width);

    public static RowSpec<Linetype> Standard(StrokeStyle style)
        => new(Name(style), [SetPattern(toSeq(style.Pattern)), Step.Write<Linetype>(row => IO.lift(() => {
            (row.Width, row.WidthUnits, row.LineCapStyle) =
                (style.Width.Width.Millimeters.ToDouble(), UnitSystem.Millimeters, style.Cap.Map(butt: LineCapStyle.Flat, round: LineCapStyle.Round));
            row.RemoveTaper();
            row.RemoveAllShapes();
            row.DeleteAllUserStrings();
        }))]);

    // --- [TABLES]

    public static IO<int> LoadDefaults(RhinoDoc doc, bool ignoreDeleted = false)
        => Commits.Commit(doc, nameof(LoadDefaults), IO.lift(() => doc.Linetypes.LoadDefaultLinetypes(ignoreDeleted)), new Redraw.Silent())
            .Map(static committed => committed.Value).OnMainThread;

    public static IO<LinetypeRef> ForObject(RhinoDoc doc, RhinoObject target)
        => IO.lift(() => Conversions.Required(LinetypeRef.FromHost(doc.Linetypes.LinetypeIndexForObject(target)), subject: target.Id)).OnMainThread;

    public static IO<LinetypeTableState> ReadTable(RhinoDoc doc)
        => IO.lift(() => {
            ObjectLinetypeSource source = doc.Linetypes.CurrentLinetypeSource;
            Option<LinetypeRef> current = source switch {
                ObjectLinetypeSource.LinetypeFromLayer => Some<LinetypeRef>(new LinetypeRef.ByLayer()),
                ObjectLinetypeSource.LinetypeFromParent => Some<LinetypeRef>(new LinetypeRef.ByParent()),
                ObjectLinetypeSource.LinetypeFromObject => LinetypeRef.FromHost(doc.Linetypes.CurrentLinetypeIndex),
            };
            return Conversions.Required(current).Map(held => new LinetypeTableState(held, source, doc.Linetypes.LinetypeScale));
        }).OnMainThread;

    public static IO<Unit> WriteTable(RhinoDoc doc, LinetypeTableState state)
        => Commits.Commit(doc, nameof(WriteTable),
            from source in IO.lift(Conversions.Known(state.CurrentLinetypeSource))
            from scale in IO.lift(Fault.Unless(state.LinetypeScale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, state.LinetypeScale))
            from current in state.Current switch {
                LinetypeRef.ByLayer => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromLayer, RhinoReason.Declined, state)),
                LinetypeRef.ByParent => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromParent, RhinoReason.Declined, state)),
                LinetypeRef.Custom custom => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, custom)),
                LinetypeRef.Continuous or LinetypeRef.Hidden or LinetypeRef.Dashed or LinetypeRef.DashDot or LinetypeRef.Center
                    or LinetypeRef.Border or LinetypeRef.Dots or LinetypeRef.Row
                    => state.Current.Resolve(doc).Bind(index => Table.MakeCurrent(doc, new ComponentRef<Linetype>.ByIndex(index))),
            }
            from written in IO.lift(() => { (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale) = (source, state.LinetypeScale); })
            select written,
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    // --- [PREVIEW]

    public static IO<Seq<LinetypePreview>> Preview(Seq<Linetype> linetypes, Size pixels)
        => (from valid in IO.lift(Fault.Unless(pixels is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, pixels))
            from curve in use(() => new LineCurve(Point3d.Origin, new Point3d(pixels.Width, 0d, 0d)))
            let extent = linetypes.Choose(static line => Conversions.Present(line.ShapeBounds).Map(static bounds => bounds.Diagonal.Y)).Max(0d)
            from previews in linetypes.MapM(line =>
                (from copy in use(() => new Linetype(line) { WidthUnits = UnitSystem.None })
                 let period = copy.PatternLength
                 let factor = copy.SegmentCount > 1 && period > 0d && (pixels.Width / period is < 5d or > 50d) ? pixels.Width / (5d * period) : 1d
                 from resized in unless(factor is 1d, Calls.Accepted(() => copy.SetSegments(Segments(copy).Map(length => length * factor)))).As()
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
