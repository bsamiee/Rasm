using System.Collections.Generic;
using System.Numerics;
using MathNet.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union AxisFit(Axis, Scale, Func<DataExtent, Fin<Axis>>);

public readonly union ObservationFace(Figure, Func<View>);

public sealed record Observation(Key Key, ObservationFace Face) {
    public Option<string> Name { get; init; }
    public Option<StyleRole> Role { get; init; }
    public Option<Vector2> At { get; init; }
    public Option<SKRect> Bounds { get; init; }
    public Option<double> Value { get; init; }
    public Option<(Key From, Key To)> Joins { get; init; }
    public Seq<int> Sources { get; init; }
    public Option<Func<View>> Tip { get; init; }

    public Observation(Key key, Func<View> face) : this(key, new ObservationFace(face)) { }

    internal Option<Figure> Traced => Face is Figure figure ? Some(figure) : None;

    internal Option<SKRect> Box
        => (Bounds.Map(static box => box.Standardized) || Traced.Map(static figure => (Across: figure.Extent(PhysicalAxis.Horizontal), Up: figure.Extent(PhysicalAxis.Vertical)))
                .Map(static held => new SKRect(held.Across.Low, held.Up.Low, held.Across.High, held.Up.High))).Filter(Figure.Placeable)
            || At.Filter(Figure.Placeable).Map(static at => new SKRect(at.X, at.Y, at.X, at.Y));

    internal Option<Vector2> Center => At.Filter(Figure.Placeable) || Box.Map(static box => new Vector2(box.MidX, box.MidY));

    internal static Option<Observation> Outlined(PlotFrame frame, Key key, float value, SKPoint center, Figure.Path outline)
        => from at in frame.Valued(center)
           from path in frame.Valued(outline)
           select new Observation(key, path) { At = at, Value = (double)value };

    internal static Option<Observation> Rectangle(PlotFrame frame, Key key, float value, SKRect rect) {
        SKPoint center = new(rect.MidX, rect.MidY);
        return frame.Rectilinear
            ? from low in frame.Valued(new SKPoint(rect.Left, rect.Bottom))
              from high in frame.Valued(new SKPoint(rect.Right, rect.Top))
              from region in Figure.Region.Spanning(new SKRect(low.X, low.Y, high.X, high.Y))
              from at in frame.Valued(center)
              select new Observation(key, region) { At = at, Value = (double)value }
            : Outlined(frame, key, value, center, new Figure.Path([rect.Location, new(rect.Right, rect.Top), new(rect.Right, rect.Bottom), new(rect.Left, rect.Bottom)]) { Closed = true });
    }

    internal DataExtent Extent(PhysicalAxis along)
        => Traced.Map(figure => figure.Extent(along)).IfNone(() => Box.Map(box => DataExtent.Of(along.Of(box.Location), along.End(box))).IfNone(DataExtent.Empty));
}

internal readonly union Marks(Figure, Seq<Observation>, Placement) {
    internal Option<Figure> Traced => this is Figure figure ? Some(figure) : None;
    internal Seq<Observation> Observations => this is Seq<Observation> held ? held : [];
}

internal abstract record Placement(Option<Seq<Vector2>> Points) {
    internal abstract Fin<Marks> In(PlotFrame frame);
}

internal sealed record Placement<T>(T Inputs, Func<T, PlotFrame, Fin<Marks>> Place, Option<Seq<Vector2>> Points) : Placement(Points) where T : notnull {
    internal override Fin<Marks> In(PlotFrame frame) => Place(Inputs, frame);
}

public sealed record Series {
    private static readonly Fraction s_padding = Fraction.Clamped(0.2f);
    private static readonly ElementStyle s_link = ElementStyle.None with { Opacity = Fraction.Half };

    public Key Key { get; init; }
    public string Name { get; init; }
    public AxisFit X { get; init; }
    public AxisFit Y { get; init; }
    public Option<PlotPlane> Plane { get; init; }
    public Option<PlotChannel> Channel { get; init; }
    public Option<string> Unit { get; init; }
    public Seq<Key> Keys { get; init; }
    public Option<StyleRole> Role { get; init; }
    public Option<ColorValue> Color { get; init; }
    public Option<double> Value { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Func<Observation, ElementStyle> Styled { get; init; } = static observation => observation.Joins.IsSome ? s_link : ElementStyle.None;
    public Option<Func<Observation, View>> Labels { get; init; }
    public Option<Vector2> LabelAt { get; init; }
    public Option<Figure> Legend { get; init; }
    public Option<Func<Seq<Observation>, Figure>> Overview { get; init; }
    public bool Visible { get; init; } = true;
    public Option<Histogram> Binned { get; private init; }
    internal Content<Marks> Marks { get; private init; }

    private Series(string name, Marks marks) => (Key, Name, Marks) = (new Key.Named(name), name, new Content<Marks>.Ready(marks));
    public Series(string name, Figure figure) : this(name, (Marks)figure) { }
    public Series(string name, params Seq<Observation> observations) : this(name, (Marks)observations) { }

    public Option<Error> Failure => Marks is Content<Marks>.Failed failed ? Some(failed.Error) : None;
    public Option<Figure> Plotted => Marks.Current.Bind(static marks => marks.Traced);
    internal Option<Placement> Placement => Marks.Current.Bind(static marks => marks is Placement placement ? Some(placement) : None);

    public static Series Of<T>(string name, Content<T> content, Func<T, Series> drawn) where T : notnull {
        Series series = content.Current.Map(drawn).IfNone(() => new Series(name, Seq<Observation>()));
        return series with {
            Marks = content switch {
                Content<T>.Pending pending => new Content<Marks>.Pending { Prior = series.Marks.Current, Work = pending.Work },
                Content<T>.Ready => series.Marks,
                Content<T>.Empty empty => new Content<Marks>.Empty(empty.Reason),
                Content<T>.Failed failed => new Content<Marks>.Failed(failed.Error),
            },
        };
    }

    private static Series Of(string name, Fin<Series> series) => Of(name, (Content<Series>)series, static made => made);

    private static Series Of<T>(string name, T inputs, Func<T, PlotFrame, Fin<Marks>> place, Option<Seq<Vector2>> points = default) where T : notnull
        => new(name, new Placement<T>(inputs, place, points));

    // --- [CONTENT]

    public Fin<Seq<Observation>> Observations(PlotFrame frame) => In(frame).Map(static marks => marks.Observations);

    internal Fin<Marks> In(PlotFrame frame, Option<BuildContext> context = default)
        => Failure.Match(
            Some: static error => error,
            None: () => Placement.Map(placement => context.Map(scope => scope.Remembered((placement, frame), static input => input.placement.In(input.frame)))
                .IfNone(() => placement.In(frame))).IfNone(() => Marks.Current.IfNone(static () => Seq<Observation>())));

    internal Series Replotted(Figure figure)
        => this with { Marks = Marks is Content<Marks>.Pending pending ? pending with { Prior = Some<Marks>(figure) } : new Content<Marks>.Ready(figure) };

    internal DataExtent Extent(PhysicalAxis along, Chart chart)
        => Marks.Current.Map(marks => marks switch {
            null => DataExtent.Empty,
            Figure figure => figure.Extent(along),
            Seq<Observation> observations => observations.Filter(row => chart.WhenHidden.ReservesLayout || chart.Shows(row.Key, Key, row.Value))
                .Fold(DataExtent.Empty, (extent, held) => extent.Joined(held.Extent(along))),
            Placement placement => DataExtent.Of([.. placement.Points.IfNone([]).Map(along.Of)]),
        }).IfNone(DataExtent.Empty);

    // --- [VALUES]

    public static Series Line<T>(string name, params IEnumerable<T> values) where T : INumberBase<T> => new(name, new Figure.Curve(Samples.Of(values)));

    public static Series Bars<T>(string name, params IEnumerable<(string Category, T Value)> values) where T : INumberBase<T> {
        Seq<(string Category, T Value)> rows = toSeq(values).Strict();
        return Of(name, Axis.Band.Validated(rows.Map(static row => row.Category), s_padding)
            .Map(bands => new Series(name, new Figure.Bars(Samples.Of(rows.Map(static row => row.Value)))) { X = bands }));
    }

    public static Series Boxes<T>(string name, params IEnumerable<(string Category, IEnumerable<T> Values)> groups) where T : INumberBase<T> {
        Seq<(string Category, IEnumerable<T> Values)> rows = toSeq(groups).Strict();
        return Of(name, from bands in Axis.Band.Validated(rows.Map(static row => row.Category), s_padding)
                        from boxes in rows.Map(static (row, index) => (row.Category, row.Values, Index: index)).Traverse(static row => Figure.Box.Of(row.Index, Samples.Of(row.Values))
                            .Map(box => new Observation(new Key.Named(row.Category), box) { Name = row.Category, At = new Vector2(row.Index, box.Median) })).As()
                        select new Series(name, boxes) { X = bands });
    }

    // --- [STATISTICS]

    public static Series Histogram<T>(string name, IEnumerable<T> values, Option<Scale> scale = default, Option<Seq<float>> edges = default, Option<Samples> weights = default)
        where T : INumberBase<T>
        => Of(name, Charts.Histogram.Of(Samples.Of(values), scale, edges, weights).Map(binned => new Series(name, binned.Figure) {
            Binned = binned,
            X = scale.Match<AxisFit>(Some: static held => held, None: static () => default),
        }));

    public static Series Density<T>(string name, IEnumerable<T> values, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256,
        Option<Func<double, double>> kernel = default) where T : INumberBase<T>
        => Of(name, Distributions.Estimated([.. values.Select(static value => double.CreateSaturating(value)).Where(double.IsFinite).Order()], bandwidth, domain, count, kernel)
            .Map(curve => new Series(name, curve)));

    public static Series Regression(string name, Seq<Vector2> points, int order = 1) {
        Seq<Vector2> placed = points.Filter(Figure.Placeable).Strict();
        return Of(name, from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), ChartReason.Range, (order, points.Count))
                        from domain in DataExtent.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(ChartReason.Empty, points.Count))
                        let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
                        select new Series(name, new Figure.Curve(domain, at => (float)fit(Centered(domain, at)))));

        static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.From) / ((double)domain.To - domain.From) - 1d;
    }

    // --- [DISTRIBUTIONS]

    public static Series Dodged(string name, Seq<float> values, Factor radius, Option<PhysicalAxis> along = default) {
        PhysicalAxis axis = along.IfNone(PhysicalAxis.Horizontal);
        return Of(name, (values, radius, axis), static (held, frame) => (Marks)Distributions.Dodged(frame, held.axis, held.values, held.radius), Along(values, axis));
    }

    public static Series Jittered(string name, Seq<float> values, Factor width, int seed = 0, Option<PhysicalAxis> along = default) {
        PhysicalAxis axis = along.IfNone(PhysicalAxis.Horizontal);
        return Of(name, (values, width, seed, axis), static (held, frame) => (Marks)Distributions.Jittered(frame, held.axis, held.values, held.width, held.seed), Along(values, axis));
    }

    public static Series Hexbins(string name, Seq<Vector2> points, Factor radius)
        => Of(name, (points, radius), static (held, frame) => (Marks)Distributions.Hexbins(frame, held.points, held.radius), points);

    public static Series Contours(string name, Figure.Field field, Option<Seq<Tick>> levels = default, bool lines = false, float least = 0f)
        => Of(name, (field, levels: levels.IfNone(() => field.Intensity.IfNone(() => Axis.Over(Scale.Free)(field.Values.Extent).IfFail(AxisRange.Unit)).Ticks(0.4f)), lines, least),
            static (held, frame) => (Marks)Distributions.Contours(frame, held.field, held.levels, held.lines, held.least), Some(Seq<Vector2>()));

    public static Series Triangulation(string name, Seq<Vector2> sites, Option<TriangulationPart> part = default)
        => Of(name, (sites, part: part.IfNone(TriangulationPart.Triangles)), static (held, frame) => (Marks)held.part.Placed(frame, held.sites), sites);

    public static Series Voronoi(string name, Seq<Vector2> sites) => Of(name, sites, static (held, frame) => (Marks)Meshes.Voronoi(frame, held), sites);

    private static Seq<Vector2> Along(Seq<float> values, PhysicalAxis axis) => values.Map(value => axis.With(new Vector2(float.NaN), value)).Strict();

    // --- [NETWORKS]

    public static Series Treemap(string name, Hierarchy root, float inner = 0f, float outer = 0f)
        => Of(name, (root, inner, outer), static (held, frame) => held.root.Treemap(frame, held.inner, held.outer));

    public static Series Tree(string name, Hierarchy root, Option<PhysicalAxis> along = default)
        => Of(name, (root, along: along.IfNone(PhysicalAxis.Vertical)), static (held, frame) => (Marks)held.root.Tree(frame, held.along));

    public static Series Sankey(string name, Seq<Flow> flows, Option<Fraction> width = default, Option<Fraction> gap = default, Option<PhysicalAxis> along = default)
        => Of(name, (flows, width: width.IfNone(Fraction.Clamped(0.1f)), gap: gap.IfNone(Fraction.Clamped(0.1f)), along: along.IfNone(PhysicalAxis.Horizontal)),
            static (held, frame) => Flows.Sankey(frame, held.flows, (float)held.width, (float)held.gap, held.along));

    public static Series Chord(string name, Seq<Flow> flows, Option<Seq<Key>> groups = default, Option<Fraction> gap = default, Option<Fraction> inner = default)
        => Of(name, (flows, groups, gap, inner: inner.IfNone(Fraction.Clamped(0.9f))),
            static (held, frame) => Flows.Chord(frame, held.flows, held.groups, held.gap, held.inner)) with { Plane = PlotPlane.Polar.Unit };
}
