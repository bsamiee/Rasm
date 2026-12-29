using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ShareEditor(Bound<Shares> Value) : View.Component {
    public Func<int, TrackSegment> Face { get; init; } = static index => new TrackSegment(Grips.Keyed(index), (index + 1).ToString(CultureInfo.InvariantCulture), 0f);
    public Func<int, Seq<View>> Details { get; init; } = static _ => [];
    public Option<int> Units { get; init; }
    public bool Lists { get; init; } = true;

    public override View Build(BuildContext context) {
        QuantityFormat format = Value.Formatted(context.Format);
        Option<Seq<int>> counts = from total in Units from held in Value.Value from dealt in held.Apportioned(total).ToOption() select dealt;
        Seq<TrackSegment> segments = Value.Value.Map(static held => held.Rows).IfNone([]).Map((row, index) => Face(index) with {
            Weight = (float)row.Part,
            Value = counts.Bind(dealt => dealt.At(index)).Map(count => format.Write(Scale.Count.Notation, count)).IfNone(() => format.Write(Scale.Percent.Notation, row.Part)),
        }).Strict();
        View bar = Value.Value.Map(held => new Interaction.Drag<Shares>(Value, Grips.Shares(PhysicalAxis.Horizontal))
            .Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new SegmentTrack(segments) {
                Boundaries = Some(held.Edges.Map(static edge => (float)edge).Strict()),
                Label = Value.Name,
                ShowCaptions = false,
            })).IfNone(Bound.Blank);
        return new Flex(PhysicalAxis.Vertical, bar.Stretched(PhysicalAxis.Horizontal).Cons(Lists ? Value.Value.Map<View>(held => Listed(held, segments, format)).ToSeq() : [])) {
            Gap = Gap.Row,
            Width = Sizing.Fill,
            Accessibility = new() { Role = AccessibilityRole.Group },
        }.Showing(Value);
    }

    private Grid Listed(Shares held, Seq<TrackSegment> segments, QuantityFormat format) {
        double reserved = held.Rows.Filter(static row => row.Held).Sum(static row => row.Part);
        Seq<Seq<View>> rows = segments.Map((segment, index) => {
            Share row = held.Rows[index];
            Key key = segment.Key.Under(Value.Key);
            double available = double.Clamp(1d - (reserved - (row.Held ? row.Part : 0d)), 0d, 1d);
            Bound<double> share = Value.Focused(shares => shares.Rows.At(index).Map(static item => item.Part),
                (shares, part) => shares.With(index, part), new Domain<double>.Measured(Scale.Percent.Below(available)));
            Bound<bool> locked = Value.Focused(shares => shares.Rows.At(index).Map(static item => item.Held), (shares, keep) => shares.Holding(index, keep)) with {
                Key = new Key.Named(nameof(Share.Held)).Under(key),
                Name = Readout.Words.Write(format.Culture, "Share.Hold", ("item", segment.Label)),
            };
            return Seq<View>(new Slider<double>(share with { Key = key, Name = segment.Label }) { Kind = ControlKind.Scrub })
                + Units.Bind(_ => segment.Value).Map<View>(static count => new Text(count) { Role = TypeRole.Value, MaxLines = 1, Style = StyleRole.Readout }).ToSeq()
                + Seq<View>(new Toggle(locked) { Kind = ControlKind.Button, Content = [new Layers { Style = StyleRole.Lock }] }) + Details(index);
        }).Strict();
        return new Grid(new Tracks(Seq(Sizing.Fill) + toSeq(Enumerable.Repeat(Sizing.Content, rows.Map(static row => row.Count).Max(1) - 1))), rows) {
            Align = UnitPoint.Leading,
            Width = Sizing.Fill,
        };
    }
}
