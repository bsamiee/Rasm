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
        Seq<TrackSegment> segments = Value.Value.Map(held => Faced(held, format)).IfNone([]);
        View bar = Value.Value.Map(held => new Interaction.Drag<Shares>(Value, Grips.Shares(PhysicalAxis.Horizontal))
            .Drawn(PlotPlane.Track.Unit(PhysicalAxis.Horizontal), new SegmentTrack(segments) {
                Boundaries = Some(held.Edges.Map(static edge => (float)edge).Strict()),
                Label = Value.Name,
                ShowCaptions = false,
            })).IfNone(Bound.Blank);
        return new Flex(PhysicalAxis.Vertical, bar.Stretched(PhysicalAxis.Horizontal).Cons(Lists ? Value.Value.Map(held => Listed(held, segments, format)).ToSeq() : [])) {
            Gap = Gap.Row,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            Spoken = Accessible.Derived with { Role = AccessRole.Group },
        }.Showing(Value);
    }

    private Seq<TrackSegment> Faced(Shares held, QuantityFormat format) {
        Option<Seq<int>> whole = Units.Bind(total => held.Apportioned(total).ToOption());
        return held.Rows.Map((row, index) => Face(index) with {
            Weight = (float)row.Interaction,
            Value = whole.Bind(counts => counts.At(index)).Map(count => format.Write(Scale.Count.Notation, count)).IfNone(() => format.Write(Scale.Percent.Notation, row.Interaction)),
        }).Strict();
    }

    private View Listed(Shares held, Seq<TrackSegment> segments, QuantityFormat format) {
        Seq<Seq<View>> details = segments.Map((_, index) => Details(index)).Strict();
        int extra = details.Map(static row => row.Count).Max(0);
        return new Grid(new Tracks(Seq<Sizing>(Sizing.Fill, Sizing.Content, Sizing.Content) + toSeq(Enumerable.Repeat<Sizing>(Sizing.Content, extra))),
            held.Rows.Map((row, index) => Seq<View>(Typed(held, segments[index], index), Counted(segments[index]), Locked(segments[index], index, format)) + details[index])) {
            Align = UnitPoint.Leading,
            BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
        };
    }

    private Slider<double> Typed(Shares held, TrackSegment segment, int index) {
        double kept = held.Rows.Map((row, at) => at != index && row.Held ? row.Interaction : 0d).Sum(identity);
        return new(Value.Focused(shares => shares.Rows.At(index).Map(static row => row.Interaction), (shares, part) => shares.With(index, part),
            new Domain<double>.Measured(Scale.Percent.Below(double.Max(0d, 1d - kept)))) with { Key = segment.Key.Under(Value.Key), Name = segment.Label }) { Kind = ControlKind.Scrub };
    }

    private View Counted(TrackSegment segment)
        => Units.Bind(_ => segment.Value).Map<View>(static count => new Text(count) { Role = TypeRole.Value, MaxLines = 1, Style = StyleRole.Readout }).IfNone(Empty);

    private Toggle Locked(TrackSegment segment, int index, QuantityFormat format)
        => new(Value.Focused(shares => shares.Rows.At(index).Map(static row => row.Held), (shares, held) => shares.Holding(index, held)) with {
            Key = new Key.Named(nameof(Share.Held)).Under(segment.Key).Under(Value.Key),
            Name = Readout.Words.Write(format.Culture, "Share.Hold", ("item", segment.Label)),
        }) {
            Kind = ControlKind.Button,
            Content = [new Layers { Style = StyleRole.Lock }],
        };
}
