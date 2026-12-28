using System.Drawing;
using System.Numerics;
using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.UI;

namespace Rasm.RhinoCommon.Documents.Tables;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class BuiltInLinetype {
    public static readonly BuiltInLinetype Continuous = new(static () => Linetype.Continuous);
    public static readonly BuiltInLinetype ByLayer = new(static () => Linetype.ByLayer);
    public static readonly BuiltInLinetype ByParent = new(static () => Linetype.ByParent);
    public static readonly BuiltInLinetype Hidden = new(static () => Linetype.Hidden);
    public static readonly BuiltInLinetype Dashed = new(static () => Linetype.Dashed);
    public static readonly BuiltInLinetype DashDot = new(static () => Linetype.DashDot);
    public static readonly BuiltInLinetype Center = new(static () => Linetype.Center);
    public static readonly BuiltInLinetype Border = new(static () => Linetype.Border);
    public static readonly BuiltInLinetype Dots = new(static () => Linetype.Dots);

    private static readonly Lazy<FrozenDictionary<BuiltInLinetype, (int Index, string Name)>> s_rows = new(static () =>
        Items.ToFrozenDictionary(static item => item, static item => {
            using Linetype held = item.Pattern();
            return (held.Index, held.Name);
        }));

    public int Index => s_rows.Value[this].Index;

    public string Name => s_rows.Value[this].Name;

    [UseDelegateFromConstructor]
    public partial Linetype Pattern();
}

public readonly union LinetypeRef(BuiltInLinetype, ComponentRef<Linetype>, Linetype) {
    public static Option<LinetypeRef> FromHost(int index)
        => index >= 0
            ? Some<LinetypeRef>(new ComponentRef<Linetype>(index))
            : toSeq(BuiltInLinetype.Items).Find(row => row.Index == index).Map<LinetypeRef>(static row => row);

    public static Option<LinetypeRef> FromName(string name)
        => Conversions.Present(name).Map(value => toSeq(BuiltInLinetype.Items).Find(row => StringComparer.OrdinalIgnoreCase.Equals(row.Name, value))
            .Map<LinetypeRef>(static row => row)
            .IfNone(() => new ComponentRef<Linetype>(value)));

    public static IO<LinetypeRef> Read(ObjectAttributes attributes)
        => Scopes.Acquired(IO.lift(() => Optional(attributes.GetCustomLinetype()))).Map(custom =>
            (custom.Map<LinetypeRef>(static pattern => pattern) || (attributes.LinetypeSource switch {
                ObjectLinetypeSource.LinetypeFromLayer => Some<LinetypeRef>(BuiltInLinetype.ByLayer),
                ObjectLinetypeSource.LinetypeFromParent => Some<LinetypeRef>(BuiltInLinetype.ByParent),
                ObjectLinetypeSource.LinetypeFromObject => FromHost(attributes.LinetypeIndex),
            })).IfNone(static () => BuiltInLinetype.Continuous));

    public IO<int> Resolve(RhinoDoc doc)
        => (this switch {
            BuiltInLinetype pattern => IO.pure(pattern.Index),
            ComponentRef<Linetype> address when address.Value is < 0 => IO.fail<int>(Fault.Of(RhinoReason.Missing, address.Value)),
            ComponentRef<Linetype> address => address.Find(doc.Linetypes).Map(static held => held.Index),
            Linetype custom => IO.fail<int>(Fault.Of(RhinoReason.Unsupported, custom.Name)),
        }).OnMainThread;

    internal IO<Unit> Apply(RhinoDoc doc, ObjectAttributes staged) {
        return this switch {
            Linetype custom => IO.lift(() => {
                staged.LinetypeSource = ObjectLinetypeSource.LinetypeFromObject;
                staged.SetCustomLinetype(custom);
            }),
            BuiltInLinetype pattern when pattern == BuiltInLinetype.ByLayer => Listed(ObjectLinetypeSource.LinetypeFromLayer, -1),
            BuiltInLinetype pattern when pattern == BuiltInLinetype.ByParent => Listed(ObjectLinetypeSource.LinetypeFromParent, -1),
            BuiltInLinetype or ComponentRef<Linetype> => Resolve(doc).Bind(index => Listed(ObjectLinetypeSource.LinetypeFromObject, index)),
        };

        IO<Unit> Listed(ObjectLinetypeSource source, int index)
            => IO.lift(() => {
                staged.RemoveCustomLinetype();
                (staged.LinetypeSource, staged.LinetypeIndex) = (source, index);
            });
    }
}

public sealed record LinetypeTableState(LinetypeRef Current, ObjectLinetypeSource CurrentLinetypeSource, double LinetypeScale);

public sealed record LinetypePreview(Seq<Seq<Vector2>> Dashes, Seq<Seq<Vector2>> CurveShapes, Seq<Seq<Vector2>> TextSurfaceShapes);

public sealed record LinetypeShape(GeometryBase Geometry, double LocalOffset);

public sealed class Linetypes : CurrentTable<Linetype> {
    private Linetypes() { }

    public static Linetypes Table { get; } = new();

    // --- [ROWS]

    protected override RhinoDocCommonTable<Linetype> Host(RhinoDoc doc) => doc.Linetypes;

    public override IO<Linetype> Find(RhinoDoc doc, ComponentRef<Linetype> address)
        => address switch {
            int index when index < 0 => IO.lift(() => Conversions.Required(doc.Linetypes.FindIndex(index), subject: index)).OnMainThread,
            Guid or int or string => base.Find(doc, address),
        };

    protected override Linetype Fresh() => new();

    protected override Linetype Copy(Linetype live) => new(live);

    protected override string FreeName(RhinoDoc doc) => doc.Linetypes.GetUnusedLinetypeName();

    protected override int Insert(RhinoDoc doc, Linetype row) => doc.Linetypes.Add(row);

    protected override Option<Func<RhinoDoc, Linetype, int>> Reference => Some<Func<RhinoDoc, Linetype, int>>(static (doc, row) => doc.Linetypes.AddReferenceLinetype(row));

    protected override bool Write(RhinoDoc doc, Linetype row, int index) => doc.Linetypes.Modify(row, index, quiet: true);

    protected override Option<Func<RhinoDoc, int, bool>> Restore => Some<Func<RhinoDoc, int, bool>>(static (doc, index) => doc.Linetypes.Undelete(index));

    protected override int CurrentIndex(RhinoDoc doc) => doc.Linetypes.CurrentLinetypeIndex;

    protected override bool Activate(RhinoDoc doc, int index) => doc.Linetypes.SetCurrentLinetypeIndex(index, quiet: true);

    protected internal override Func<Linetype, bool> InUse(RhinoDoc doc) {
        Lazy<HashSet<int>> used = new(() => UnusedRows.Used(doc, ModelComponentType.LinePattern));
        return row => row.InUse || row.Index == doc.Linetypes.CurrentLinetypeIndex || used.Value.Contains(row.Index);
    }

    // --- [CONTENT]

    protected override Seq<(Func<Linetype, object?> Read, Func<Linetype, Step<Linetype>> Take)> Contents => [
        (static row => Segments(row), static prior => SetPattern(Pattern(prior))),
        (static row => Taper(row), static prior => SetTaper(Taper(prior))),
        (static row => row.HasShapes ? WithShapes(row, static rows => rows.Map(static shape => (shape.LocalOffset, ComponentContent.Hash(shape.Geometry))).Strict(), static _ => []) : [],
            static prior => Step.Write<Linetype>(row => (prior.HasShapes ? Shapes(prior) : IO.pure(Seq<LinetypeShape>())).Bind(shapes => IO.lift(() => {
                row.RemoveAllShapes();
                return Calls.Each(shapes, (shape, at) => Fault.Unless(shape.Geometry switch {
                    Curve curve => row.AddShape(curve, shape.LocalOffset),
                    TextEntity text => row.AddShape(text, shape.LocalOffset),
                    _ => false,
                }, RhinoReason.Declined, shape.Geometry.ObjectType, at));
            })).Map(unit).Bracket())),
        Texts(static row => row.GetUserStrings(), static row => row),
    ];

    // --- [PATTERN]

    public static Seq<UnitsNet.Length> Pattern(Linetype linetype) => Segments(linetype).Map(static length => UnitsNet.Length.FromMillimeters(Quantities.Exact(length))).Strict();

    public static Step<Linetype> SetPattern(Seq<UnitsNet.Length> pattern) {
        Seq<double> segments = pattern.Map(static length => length.Millimeters.ToDouble()).Strict();
        return Step.Of<Linetype>(row => segments.IsEmpty ? row.ClearPattern() : row.SetSegments(segments)) with { Holds = Some<Func<Linetype, bool>>(row => Segments(row) == segments) };
    }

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

    public static unsafe Step<Linetype> SetTaper(Seq<Point2d> points) {
        Seq<Point2d> ordered = points.Strict();
        return Step.Write<Linetype>(row => (ordered.Count, Native.Available) switch {
            (0, _) => IO.lift(row.RemoveTaper),
            (_, true) => IO.lift(() => Native.Pinned(ordered.Map(static pt => new rhino_point2d { x = pt.X, y = pt.Y }), pinned =>
                Native.Value<byte>(ordered.Count, _ => DocumentNative.rhino_linetype_taper_set((void*)Native.NonConstPointer(row), pinned, (nuint)ordered.Count), row))).Map(unit),
            (2, false) when ordered[0].X is 0d && ordered[1].X is 1d => Managed(row, () => row.SetTaper(ordered[0].Y, ordered[1].Y)),
            (3, false) when ordered[0].X is 0d && ordered[2].X is 1d => Managed(row, () => row.SetTaper(ordered[0].Y, ordered[1], ordered[2].Y)),
            (_, false) => IO.fail<Unit>(Native.Unavailable),
        }) with { Holds = Some<Func<Linetype, bool>>(row => Taper(row) == ordered) };

        IO<Unit> Managed(Linetype row, Action write)
            => IO.lift(() => {
                write();
                return Fault.Unless(Taper(row) == ordered, RhinoReason.Declined, ordered);
            });
    }

    private static Seq<Point2d> Taper(Linetype linetype) => toSeq(linetype.GetTaperPoints()).Strict();

    // --- [SHAPES]

    public static IO<Seq<LinetypeShape>> Shapes(Linetype linetype)
        => Scopes.Acquired(IO.lift(() => ReadShapes(linetype)), static shapes => IO.lift(() => Calls.Disposed(shapes.Map(static shape => shape.Geometry)))).OnMainThread;

    internal static unsafe Fin<Seq<LinetypeShape>> ReadShapes(Linetype linetype)
        => Native.Available
            ? Native.GeometryRows<rhino_linetype_shape, LinetypeShape>(
                    linetype.Name,
                    (row, geometry) => Conversions.Required(geometry, subject: linetype.Name).Map(held => new LinetypeShape(held, row.local_offset)),
                    rows => DocumentNative.rhino_linetype_shapes_read((void*)Native.ConstPointer(linetype), *rows),
                    linetype)
            : Native.Unavailable;

    internal static T WithShapes<T>(Linetype linetype, Func<Seq<LinetypeShape>, T> read, Func<Error, T> unavailable)
        => ReadShapes(linetype).Match(rows => {
            try { return read(rows); } finally { _ = Calls.Disposed(rows.Map(static row => row.Geometry)); }
        }, unavailable);

    // --- [STANDARD]

    public static string Name(StrokeStyle style)
        => StyleSets.Sized(style.Cap.Map(butt: $"ISO 128 {style.Type.Key}", round: $"ISO 128 {style.Type.Key} Round"), style.Width);

    public static RowSpec<Linetype> Standard(StrokeStyle style)
        => new(Name(style), [
            SetPattern(toSeq(style.Pattern)),
            Step.Set(static (Linetype row) => row.Width, style.Width.Width.Millimeters.ToDouble()),
            Step.Set(static (Linetype row) => row.WidthUnits, UnitSystem.Millimeters),
            Step.Set(static (Linetype row) => row.LineCapStyle, style.Cap.Map(butt: LineCapStyle.Flat, round: LineCapStyle.Round)),
            SetTaper([]),
            Step.Write<Linetype>(static row => IO.lift(() => {
                row.RemoveAllShapes();
                row.DeleteAllUserStrings();
            })),
        ]);

    // --- [TABLES]

    public static IO<int> LoadDefaults(RhinoDoc doc, bool ignoreDeleted = false)
        => Commits.Write(doc, IO.lift(() => doc.Linetypes.LoadDefaultLinetypes(ignoreDeleted)));

    public static IO<LinetypeRef> ForObject(RhinoDoc doc, RhinoObject target)
        => IO.lift(() => Conversions.Required(LinetypeRef.FromHost(doc.Linetypes.LinetypeIndexForObject(target)), subject: target.Id)).OnMainThread;

    public static IO<LinetypeTableState> ReadTable(RhinoDoc doc)
        => IO.lift(() => {
            ObjectLinetypeSource source = doc.Linetypes.CurrentLinetypeSource;
            Option<LinetypeRef> current = source switch {
                ObjectLinetypeSource.LinetypeFromLayer => Some<LinetypeRef>(BuiltInLinetype.ByLayer),
                ObjectLinetypeSource.LinetypeFromParent => Some<LinetypeRef>(BuiltInLinetype.ByParent),
                ObjectLinetypeSource.LinetypeFromObject => LinetypeRef.FromHost(doc.Linetypes.CurrentLinetypeIndex),
            };
            return Conversions.Required(current).Map(held => new LinetypeTableState(held, source, doc.Linetypes.LinetypeScale));
        }).OnMainThread;

    public static IO<Unit> WriteTable(RhinoDoc doc, LinetypeTableState state) {
        IO<(ObjectLinetypeSource Source, double Scale)> held = IO.lift(() => (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale));
        return Commits.Write(doc,
            from source in IO.lift(Conversions.Known(state.CurrentLinetypeSource))
            from scale in IO.lift(Fault.Unless(state.LinetypeScale is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, state.LinetypeScale))
            from prior in held
            from current in state.Current switch {
                BuiltInLinetype pattern when pattern == BuiltInLinetype.ByLayer => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromLayer, RhinoReason.Declined, state)),
                BuiltInLinetype pattern when pattern == BuiltInLinetype.ByParent => IO.lift(Fault.Unless(source is ObjectLinetypeSource.LinetypeFromParent, RhinoReason.Declined, state)),
                Linetype custom => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, custom.Name)),
                BuiltInLinetype or ComponentRef<Linetype> => state.Current.Resolve(doc).Bind(index => Table.MakeCurrent(doc, index)),
            }
            from written in EditTransaction.Run(edit => edit.Apply(
                Set((source, state.LinetypeScale)), _ => when(held.Map(settings => settings == (source, state.LinetypeScale)), Set(prior)).As()))
            select written);

        IO<Unit> Set((ObjectLinetypeSource Source, double Scale) settings)
            => IO.lift(() => { (doc.Linetypes.CurrentLinetypeSource, doc.Linetypes.LinetypeScale) = settings; });
    }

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

public sealed record PlotWeight {
    private const double ObjectWeight = -10d;
    private readonly double _millimeters;

    private PlotWeight(double millimeters) => _millimeters = millimeters;

    public static PlotWeight Default { get; } = new(0d);

    public static PlotWeight NoPlot { get; } = new(-1d);

    public Option<UnitsNet.Length> Width => Some(_millimeters).Filter(static width => width > 0d).Map(static width => UnitsNet.Length.FromMillimeters(Quantities.Exact(width)));

    public static PlotWeight Of(LineWidth width) => FromHost(width.Width.Millimeters.ToDouble());

    // --- [HOST]

    public static PlotWeight FromHost(double millimeters) => millimeters < 0d ? NoPlot : new PlotWeight(millimeters);

    public double ToHost() => _millimeters;

    public static Option<PlotWeight> FromSection(double millimeters)
        => Conversions.Present(RhinoMath.IsValidDouble(millimeters) && millimeters >= NoPlot._millimeters, millimeters).Map(FromHost);

    public static double ToSection(Option<PlotWeight> weight) => weight.Map(static held => held._millimeters).IfNone(ObjectWeight);
}
