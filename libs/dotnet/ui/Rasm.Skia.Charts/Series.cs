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

namespace Rasm.Skia.Charts;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union AxisFit(Axis, Scale, Func<Reach, Fin<Axis>>) {
    internal Fin<Axis> Over(Reach reach)
        => this switch {
            null => new Axis.Linear(reach.Rounded),
            Axis axis => axis,
            Scale scale => Axis.Over(scale)(reach),
            Func<Reach, Fin<Axis>> fit => fit(reach),
        };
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
    internal Content<SeriesLayout> Layout { get; private init; }

    private Series(string name, Content<SeriesLayout> layout) => (Key, Name, Layout) = (new Key.Named(name), name, layout);

    private Series(string name, SeriesLayout layout) : this(name, new Content<SeriesLayout>.Ready(layout)) { }

    public Series(string name, Figure figure) : this(name, new SeriesLayout.Given(figure)) { }

    public Series(string name, params Seq<Observation> observations) : this(name, new SeriesLayout.Given(observations)) { }

    public static Series Of<T>(string name, Content<T> content, Func<T, Series> drawn) where T : notnull {
        Series series = content.Current.Map(drawn).IfNone(() => new Series(name, Seq<Observation>()));
        return series with {
            Layout = content switch {
                Content<T>.Pending pending => new Content<SeriesLayout>.Pending { Prior = series.Layout.Current, Work = pending.Work },
                Content<T>.Ready => series.Layout,
                Content<T>.Empty empty => new Content<SeriesLayout>.Empty(empty.Reason),
                Content<T>.Failed failed => new Content<SeriesLayout>.Failed(failed.Error),
            },
        };
    }

    // --- [CONTENT]

    public Option<Error> Failure => Layout is Content<SeriesLayout>.Failed failed ? Some(failed.Error) : None;

    public Option<Figure> Plotted => Layout.Current.Bind(static layout => layout is SeriesLayout.Given { Marks: Figure figure } ? Some(figure) : None);

    public Fin<Seq<Observation>> Observations(PlotFrame frame)
        => In(frame).Map(static placed => placed.Bind(static marks => marks is Seq<Observation> observations ? Some(observations) : None).IfNone([]));

    internal Fin<Option<Marks>> In(PlotFrame frame)
        => Layout switch {
            Content<SeriesLayout>.Failed failed => failed.Error,
            Content<SeriesLayout>.Pending or Content<SeriesLayout>.Ready or Content<SeriesLayout>.Empty => Layout.Current.Traverse(layout => layout.In(frame)).As(),
        };

    internal Series Replotted(Figure figure) {
        SeriesLayout given = new SeriesLayout.Given(figure);
        return this with { Layout = Layout is Content<SeriesLayout>.Pending pending ? pending with { Prior = given } : new Content<SeriesLayout>.Ready(given) };
    }

    internal bool Computed => Layout.Current.Exists(static layout => layout is not SeriesLayout.Given);

    internal bool Measured => Layout.Current.ForAll(static layout => layout.Measured);

    internal Reach Reached(PhysicalAxis along) => Layout.Current.Map(layout => layout.Reached(along)).IfNone(Reach.Empty);

    private static Series Made(string name, Fin<Series> series) => Of(name, Content.Arrived(series), static made => made);

    private static Samples Read<T>(IEnumerable<T> values) where T : INumberBase<T>
        => Samples.Immutable(values is ImmutableArray<float> held ? held : [.. values.Select(static value => float.CreateSaturating(value))]);

    // --- [VALUES]

    public static Series Line<T>(string name, params IEnumerable<T> values) where T : INumberBase<T> => new(name, new Figure.Curve(Read(values)));

    public static Series Bars<T>(string name, params IEnumerable<(string Category, T Value)> values) where T : INumberBase<T> {
        Seq<(string Category, T Value)> rows = toSeq(values).Strict();
        return Made(name, Axis.Band.Validated(rows.Map(static row => row.Category), s_padding)
            .Map(bands => new Series(name, new Figure.Bars(Read(rows.Map(static row => row.Value)))) { X = bands }));
    }

    public static Series Boxes<T>(string name, params IEnumerable<(string Category, IEnumerable<T> Values)> groups) where T : INumberBase<T> {
        Seq<(string Category, IEnumerable<T> Values)> rows = toSeq(groups).Strict();
        return Made(name, from bands in Axis.Band.Validated(rows.Map(static row => row.Category), s_padding)
                          from boxes in rows.Map(static (row, index) => (row.Category, row.Values, Index: index)).Traverse(static row => Summary.Of(Read(row.Values))
                              .Map(summary => new Observation(new Key.Named(row.Category), new Figure.Box(row.Index, summary)) {
                                  Name = row.Category, At = new Vector2(row.Index, summary.Median),
                              })).As()
                          select new Series(name, boxes) { X = bands });
    }

    // --- [STATISTICS]

    public static Series Histogram<T>(string name, IEnumerable<T> values, Option<Scale> scale = default, Option<Seq<float>> edges = default, Option<Samples> weights = default)
        where T : INumberBase<T>
        => Made(name, Charts.Histogram.Of(Read(values), scale, edges, weights).Map(binned => new Series(name, binned.Figure) {
            Binned = binned,
            X = scale.Match<AxisFit>(Some: static held => held, None: static () => default),
        }));

    public static Series Density<T>(string name, IEnumerable<T> values, Option<Factor> bandwidth = default, Option<AxisRange> domain = default, int count = 256,
        Option<Func<double, double>> kernel = default) where T : INumberBase<T>
        => Made(name, Densities.Estimated([.. values.Select(static value => double.CreateSaturating(value)).Where(double.IsFinite).Order()], bandwidth, domain, count, kernel)
            .Map(curve => new Series(name, curve)));

    public static Series Regression(string name, Seq<Vector2> points, int order = 1) {
        Seq<Vector2> placed = points.Filter(Figure.Placeable).Strict();
        return Made(name, from _ in Fault.Unless(order >= 0 && placed.Map(static point => point.X).Distinct().Skip(order).Any(), ChartReason.Range, (order, points.Count))
                          from domain in Reach.Of([.. placed.Map(static point => point.X)]).Range.ToFin(Fault.Of(ChartReason.Empty, points.Count))
                          let fit = Fit.PolynomialFunc([.. placed.Map(point => Centered(domain, point.X))], [.. placed.Map(static point => (double)point.Y)], order)
                          select new Series(name, new Figure.Graph(domain, at => (float)fit(Centered(domain, at)))));

        static double Centered(AxisRange domain, float at) => 2d * ((double)at - domain.From) / ((double)domain.To - domain.From) - 1d;
    }

    // --- [DISTRIBUTIONS]

    public static Series Dodged(string name, Seq<float> values, Factor radius, Option<PhysicalAxis> along = default)
        => new(name, new SeriesLayout.Dodged(along.IfNone(PhysicalAxis.Horizontal), values, radius));

    public static Series Jittered(string name, Seq<float> values, Factor width, int seed = 0, Option<PhysicalAxis> along = default)
        => new(name, new SeriesLayout.Jittered(along.IfNone(PhysicalAxis.Horizontal), values, width, seed));

    public static Series Hexbins(string name, Seq<Vector2> points, Factor radius) => new(name, new SeriesLayout.Hexbins(points, radius));

    public static Series Contours(string name, Figure.Field field, Option<Seq<float>> thresholds = default)
        => new(name, new SeriesLayout.Contours(field, thresholds.IfNone(() => field.Values.Reach.Cuts(0.1f))));

    public static Series Triangulation(string name, Seq<Vector2> sites, Option<TriangulationPart> part = default)
        => new(name, new SeriesLayout.Triangulation(sites, part.IfNone(TriangulationPart.Triangles)));

    public static Series Voronoi(string name, Seq<Vector2> sites) => new(name, new SeriesLayout.Voronoi(sites));

    // --- [HIERARCHIES]

    public static Series Treemap(string name, Hierarchy root, float inner = 0f, float outer = 0f) => new(name, new SeriesLayout.Treemap(root, inner, outer));

    public static Series Tree(string name, Hierarchy root, Option<PhysicalAxis> along = default)
        => new(name, new SeriesLayout.Tree(root, along.IfNone(PhysicalAxis.Vertical)));

    // --- [FLOWS]

    public static Series Sankey(string name, Seq<Flow> flows, Option<Fraction> width = default, Option<Fraction> gap = default)
        => new(name, new SeriesLayout.Sankey(flows, width.IfNone(Fraction.Clamped(0.1f)), gap.IfNone(Fraction.Clamped(0.1f))));

    public static Series Chord(string name, Seq<Flow> flows, Option<Seq<Key>> groups = default, Option<Fraction> gap = default, Option<Fraction> inner = default)
        => new(name, new SeriesLayout.Chord(flows, groups, gap.IfNone(Fraction.Clamped(0.01f)), inner.IfNone(Fraction.Clamped(0.9f)))) { Plane = PlotPlane.Polar.Unit };
}
