using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rhino;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [CODECS] --------------------------------------------------------------------------

internal sealed record ComponentRow(Scale Scale, ReadoutFormat Format, Option<double> Resting, bool Settable) {
    internal Interval Range => new(Scale.Signed ? double.Max(0d, Scale.Low) : Scale.Low.At, Scale.High);

    internal Interval Soft => Scale.Usual.Map(static usual => new Interval(usual.Low, usual.High)).IfNone(Range);
}

public sealed class BoundComponents {
    private static readonly ConditionalWeakTable<Bound, BoundComponents> s_decoded = [];

    private readonly Lazy<Seq<ComponentRow>> _rows;
    private readonly Lazy<Seq<double>> _values;
    private readonly Func<ReadOnlySpan<double>, EditPhase, Fin<IO<Unit>>> _write;

    internal BoundComponents(Bound bound, int count, Func<Seq<ComponentRow>> rows, Func<Seq<double>> values, Func<ReadOnlySpan<double>, EditPhase, Fin<IO<Unit>>> written)
        => (Bound, Count, _rows, _values, _write) = (bound, count, new(rows), new(values), written);

    public Bound Bound { get; }
    public int Count { get; }
    public Seq<double> Values => _values.Value;
    public Fin<IO<Unit>> Written(ReadOnlySpan<double> values, EditPhase phase) => _write(values, phase);

    internal Seq<ComponentRow> Rows => _rows.Value;

    public static Fin<Seq<double>> Of<T>(T value) where T : notnull
        => ComponentSchema<T>.Typed.Filter(static codec => codec.Represents(new Domain<T>.Any()))
            .ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Map(codec => codec.Split(new Domain<T>.Any(), value));

    public static Fin<T> With<T>(T value, Seq<double> components) where T : notnull
        => ComponentSchema<T>.Typed.Filter(static codec => codec.Represents(new Domain<T>.Any()))
            .ToFin(Fault.Of(RhinoReason.Unsupported, typeof(T))).Bind(codec => codec.Joined(new Domain<T>.Any(), Some(value), components));

    public static Fin<BoundComponents> For(Bound bound)
        => s_decoded.TryGetValue(bound, out BoundComponents? held) ? held
            : bound.Read(new Opened(bound)).Map(codec => s_decoded.GetValue(bound, _ => codec)).ToFin(Fault.Of(RhinoReason.Unsupported, bound.GetType()));

    private sealed record Opened(Bound Bound) : IShapeReader<Option<BoundComponents>> {
        public Option<BoundComponents> Read<T>() where T : notnull
            => Bound is Bound<T> typed ? ComponentSchema<T>.Typed.Filter(codec => codec.Represents(typed.Domain)).Map(codec => codec.Bind(typed)) : None;
    }
}

internal sealed record ComponentSchema<T>(
    int Width,
    Func<Domain<T>, T, Seq<double>> Split,
    Func<Domain<T>, Option<T>, Seq<double>, Fin<T>> Join,
    Func<Bound<T>, Seq<(Scale Scale, ReadoutFormat Format)>> Shapes) where T : notnull {
    internal Func<Domain<T>, bool> Represents { get; init; } = static _ => true;

    // --- [TABLE]

    private static readonly (Scale Scale, ReadoutFormat Format) s_length = Stated(Scale.Length);
    private static readonly (Scale Scale, ReadoutFormat Format) s_unit = Stated(Scale.Percent with { Step = 0d });
    private static readonly (Scale Scale, ReadoutFormat Format) s_turn = Stated((Scale.Angle with { Step = 0d }).Within(0d, double.Tau));
    private static readonly (Scale Scale, ReadoutFormat Format) s_beyond = Stated(Scale.Percent.Within(-1d, 2d) with { Usual = Some((0d, 1d)) });

    private static (Scale Scale, ReadoutFormat Format) Stated(Scale scale) => (scale, scale.Notation);

    internal static Option<ComponentSchema<T>> Typed { get; } = Chosen() is ComponentSchema<T> schema ? Some(schema) : None;

    private static object Chosen()
        => typeof(T) switch {
            var flag when flag == typeof(bool) => Indexed,
            { IsEnum: true } => Indexed,
            var span when span == typeof(Interval) => Spatial<Interval>(2, static value => Seq(value.T0, value.T1), static values => new Interval(values[0], values[1])),
            var point when point == typeof(Point3d) => Spatial<Point3d>(3, static value => Seq(value.X, value.Y, value.Z),
                static values => new Point3d(values[0], values[1], values[2])),
            var vector when vector == typeof(Vector3d) => Spatial<Vector3d>(3, static value => Seq(value.X, value.Y, value.Z),
                static values => new Vector3d(values[0], values[1], values[2])),
            var plane when plane == typeof(Plane) => Spatial<Plane>(9, static value => Seq(value.Origin.X, value.Origin.Y, value.Origin.Z,
                value.XAxis.X, value.XAxis.Y, value.XAxis.Z, value.YAxis.X, value.YAxis.Y, value.YAxis.Z),
                static values => new Plane(new Point3d(values[0], values[1], values[2]), new Vector3d(values[3], values[4], values[5]), new Vector3d(values[6], values[7], values[8]))),
            var color when color == typeof(Unicolour) => Components<Unicolour>([s_turn, s_unit, s_unit, s_unit],
                static value => Seq(double.DegreesToRadians(value.Hsb.H), value.Hsb.S, value.Hsb.B, value.Alpha.A),
                static values => new Unicolour(ColourSpace.Hsb, double.RadiansToDegrees(values[0]), values[1], values[2], values[3])),
            var share when share == typeof(System.Numerics.Vector2) => Components<System.Numerics.Vector2>([s_beyond, s_beyond],
                static value => Seq((double)value.X, value.Y),
                static values => new System.Numerics.Vector2((float)values[0], (float)values[1])),
            var at when at == typeof(UnitPoint) => Fractions<UnitPoint>(2, Points, static values => Point(values, 0)),
            var line when line == typeof(UnitLine) => Fractions<UnitLine>(4, static value => Points(value.From) + Points(value.To),
                static values => new UnitLine(Point(values, 0), Point(values, 2))),
            var area when area == typeof(UnitRect) => Fractions<UnitRect>(4, static value => Points(value.Low) + Points(value.High),
                static values => new UnitRect(Point(values, 0), Point(values, 2))),
            _ when Domain.Numbered<T>(None, 0d).IsSome => new ComponentSchema<T>(1,
                static (domain, value) => domain switch {
                    Domain<T>.Offered { Items: var items } => Index(items, value),
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File => Domain.Number(value).ToSeq(),
                },
                static (domain, current, values) => domain switch {
                    Domain<T>.Offered { Items: var items } => Picked(items, values),
                    Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File
                        => Domain.Numbered(current, values[0]).IfNone(static () => Fault.Of(RhinoReason.Unsupported, typeof(T))),
                },
                static bound => Seq(bound.Domain switch {
                    Domain<T>.Measured { Scale: var scale } => Stated(scale),
                    Domain<T>.Offered { Items: var items } => Counted(bound, items),
                    Domain<T>.Any or Domain<T>.Text or Domain<T>.File => Stated(Scale.Free),
                })),
            _ => Indexed,
        };

    private static ComponentSchema<T> Indexed
        => new(1,
            static (domain, value) => Index(Offered(domain), value),
            static (domain, _, values) => Picked(Offered(domain), values),
            static bound => [Counted(bound, Offered(bound.Domain))]) { Represents = static domain => !Offered(domain).IsEmpty };

    private static Seq<T> Offered(Domain<T> domain)
        => (domain, typeof(T)) switch {
            (Domain<T>.Offered { Items: var items }, _) => items,
            (_, var flag) when flag == typeof(bool) => Seq((T)(object)false, (T)(object)true),
            (_, { IsEnum: true }) => toSeq(Enum.GetValues(typeof(T)).Cast<T>()),
            (Domain<T>.Any or Domain<T>.Measured or Domain<T>.Text or Domain<T>.File, _) => [],
        };

    private static Seq<double> Index(Seq<T> items, T value)
        => items.Map(static (item, index) => (Item: item, Index: (double)index))
            .Find(row => EqualityComparer<T>.Default.Equals(row.Item, value)).Map(static row => row.Index).ToSeq();

    private static Fin<T> Picked(Seq<T> items, Seq<double> values) => items.Nearest(values[0]).ToFin(Fault.Of(RhinoReason.OutOfRange, values[0]));

    private static (Scale Scale, ReadoutFormat Format) Counted(Bound<T> bound, Seq<T> items)
        => (Scale.Count.Within(0d, double.Max(0d, items.Count - 1d)), new ReadoutFormat.Named(items.Map(item => bound.Domain.Written(bound.Format, item))));

    private static ComponentSchema<TValue> Components<TValue>(Seq<(Scale, ReadoutFormat)> shape, Func<TValue, Seq<double>> split,
        Func<Seq<double>, Fin<TValue>> join) where TValue : notnull
        => new(shape.Count, (_, value) => split(value), (_, _, values) => join(values), _ => shape);

    private static ComponentSchema<TValue> Spatial<TValue>(int width, Func<TValue, Seq<double>> split, Func<Seq<double>, TValue> join) where TValue : notnull
        => Components(toSeq(Enumerable.Repeat(s_length, width)), split, values => join(values));

    private static ComponentSchema<TValue> Fractions<TValue>(int width, Func<TValue, Seq<double>> split, Func<Seq<double>, TValue> join) where TValue : notnull
        => Components(toSeq(Enumerable.Repeat(s_unit, width)), split,
            values => Fault.Unless(values.ForAll(static value => value is >= 0d and <= 1d), RhinoReason.OutOfRange, values).Map(_ => join(values)));

    private static Seq<double> Points(UnitPoint at) => Seq((double)(float)at.X, (float)at.Y);

    private static UnitPoint Point(Seq<double> values, int first) => new(Fraction.Clamped((float)values[first]), Fraction.Clamped((float)values[first + 1]));

    // --- [ROWS]

    internal Fin<T> Joined(Domain<T> domain, Option<T> current, Seq<double> values)
        => values.Count == Width ? Join(domain, current, values) : Fault.Of(RhinoReason.Mismatched, (typeof(T), values.Count, Width));

    internal BoundComponents Bind(Bound<T> bound)
        => new(bound, Width,
            () => {
                Seq<double> resting = bound.Default.Map(value => Split(bound.Domain, value)).IfNone([]);
                return Shapes(bound).Map((shape, index) => new ComponentRow(shape.Scale, shape.Format, resting.At(index), bound.Settable)).Strict();
            },
            () => bound.Value.Map(value => Split(bound.Domain, value)).IfNone([]) switch {
                { Count: var count } values when count == Width => values.Strict(),
                _ => toSeq(Enumerable.Repeat(RhinoMath.UnsetValue, Width)),
            },
            (moved, phase) => Joined(bound.Domain, bound.Value, toSeq(moved.ToArray())).Map(value => bound.Write(phase, value)));
}
