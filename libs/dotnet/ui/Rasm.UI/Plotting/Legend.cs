using System.Numerics;
using MathNet.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;

namespace Rasm.UI.Plotting;

// --- [MODELS] --------------------------------------------------------------------------

public abstract record Legend : View.Component {
    internal static Option<Legend> Of(Option<ColorAxis> color, Option<Swatches> swatches) => color.Map(static axis => (Legend)new Ramp(axis)) | swatches.Map(static held => (Legend)held);

    // --- [CASES]

    public sealed record Swatches(Seq<Series> Series) : Legend {
        private static readonly Figure s_line = new Figure.Path([new Vector2(0f, 0.5f), new Vector2(1f, 0.5f)]);
        private static readonly Figure s_area = new Figure.Region();

        public Option<Selection> Shown { get; init; }
        public Option<Func<Edit<Selection>, IO<Unit>>> Toggled { get; init; }

        internal Selection Visible => Shown.IfNone(() => new Selection.Many(toHashSet(Series.Map(static held => held.Key))));

        public override View Drawn(Context context) {
            Selection visible = Visible;
            return new View.Stack(PhysicalAxis.Vertical, Series.Map((held, ordinal) => (View)new View.Stack(PhysicalAxis.Horizontal,
                new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center, new View.Mark(held.Figure switch {
                    Figure.Points points => new Figure.Points([new Vector2(0.5f)]) { Marker = points.Marker },
                    Figure.Path or Figure.Curve or Figure.Graph or Figure.Grid or Figure.Label => s_line,
                    Figure.Region or Figure.Bars or Figure.Box or Figure.Field => s_area,
                }) {
                    Style = new(held.Role | Some(StyleRole.Series)) { Series = ColorAxis.Series(None, (uint)ordinal, held.Color, held.Value) },
                })) {
                    Style = new(StyleRole.Legend) { States = visible.Holds(held.Key) ? [] : [StyleState.Disabled] },
                },
                new View.Text(held.Label) { Role = TypeRole.Label }) {
                Key = held.Key,
                Baseline = Baseline.Cap,
                Spoken = Accessible.Derived with { Label = held.Label },
            })) {
                Style = new(StyleRole.Panel),
                Behavior = Behavior.None with {
                    Part = Toggled.Map(edited => (Part)new Part.Choose(Series.Map(static held => held.Key),
                        new Bound<Selection>(new Key.Path(Series.Map(static held => held.Key)), context.Format.Culture.TextInfo.Listed(Series.Map(static held => held.Label)), visible, edited))),
                },
            };
        }
    }

    public sealed record Ramp(ColorAxis Axis) : Legend {
        private static readonly Grips<AxisRange> s_filter = Grips.Fixed(AxisRange.Ends.Map(static end =>
            Lens<AxisRange, Vector2>.New(range => new Vector2(end.Get(range), 0.5f), to => range => end.Set(to.X, range))).Strict());

        private static readonly View.Mark s_strip =
            new(new Figure.Field(Marks.Steps, 1, new Samples(Generate.LinearSpacedMap(Marks.Steps, 0.5d / Marks.Steps, 1d - 0.5d / Marks.Steps, static at => (float)at)))) {
                Style = new(StyleRole.Well),
            };

        public override View Drawn(Context context) {
            PlotPlane.Track plane = new(PhysicalAxis.Horizontal, Axis.Axis);
            return new View.Plotted(plane, new Pinned(plane.Center, Axis.Filter.Match(
                Some: filter => new Part.Drag<AxisRange>(filter, s_filter).Drawn(plane, s_strip),
                None: static () => s_strip))) {
                Guides = [new Guide(plane.Along)],
                Style = new(StyleRole.Legend) {
                    Rules = new(HashMap((StyleRole.Well, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Data())), Scale = Axis.Ramp }))),
                },
            }.Stretched(plane.Along);
        }
    }
}
