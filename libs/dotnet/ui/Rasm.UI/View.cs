using System.Numerics;
using Rasm.UI.Motion;
using Rasm.UI.Automation;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using Topten.RichTextKit;

namespace Rasm.UI;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Key {
    private const char Prefix = '#';

    public string Identifier
        => Switch(
            named: static named => named.Name.StartsWith(Prefix) ? $"{Prefix}{named.Name}" : named.Name,
            ordinal: static ordinal => $"{Prefix}{ordinal.Index}",
            handle: static _ => $"{Prefix}handle");

    public sealed record Named(string Name) : Key;

    public sealed record Ordinal(uint Index) : Key;

    public sealed record Handle : Key;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads, MapMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record View {
    public Option<Key> Key { get; init; }
    public Option<StyleRole> Role { get; init; }
    public HashSet<StyleState> States { get; init; }
    public StyleSheet Sheet { get; init; } = StyleSheet.Empty;
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Option<DataSeries> Series { get; init; }
    public Option<Sizing> Width { get; init; }
    public Option<Sizing> Height { get; init; }
    public Option<Factor> Aspect { get; init; }
    public UnitPoint Align { get; init; } = UnitPoint.Start;
    public Option<Matrix4x4> Transform { get; init; }
    public Option<PhysicalAxis> Sticks { get; init; }
    public Option<CellSpan> Spanning { get; init; }
    public Option<Part> Part { get; init; }
    public Option<Lift> Lift { get; init; }
    public Option<Drop> Drop { get; init; }
    public Option<Uri> Link { get; init; }
    public Option<Expiry> Expires { get; init; }
    public Accessible Accessible { get; init; } = Accessible.Empty;

    public View WithState(StyleState state) => this with { States = States.TryAdd(state) };

    public View Grown => this with { Width = Sizing.Grow.Unit, Height = Sizing.Grow.Unit };

    public View Stretched(PhysicalAxis along)
        => along.Switch(this, horizontal: static view => view with { Width = Sizing.Grow.Unit, Height = Sizing.Fit.Content }, vertical: static view => view with { Width = Sizing.Fit.Content, Height = Sizing.Grow.Unit });

    internal static View Divider(PhysicalAxis container) => new Box { Role = StyleRole.Divider, Accessible = new Accessible { Role = AccessRole.Separator } }.Stretched(container.Cross);

    internal bool AcceptsBackground
        => Map(box: true, flex: true, collapsing: true, grid: true, lazy: true, overlay: true, layer: true, choice: true, scroll: true, plot: true, pin: true, mark: false, text: true, glyph: true, image: false, slot: true);

    internal bool Covers
        => Map(box: false, flex: false, collapsing: false, grid: false, lazy: false, overlay: false, layer: false, choice: false, scroll: false, plot: false, pin: false, mark: true, text: true, glyph: true, image: true, slot: true);

    internal bool Shrinks
        => Map(box: false, flex: false, collapsing: false, grid: true, lazy: true, overlay: false, layer: false, choice: false, scroll: true, plot: true, pin: false, mark: false, text: false, glyph: false, image: true, slot: false);

    internal bool InheritsStates
        => Role.IsNone || Map(box: false, flex: false, collapsing: false, grid: false, lazy: false, overlay: false, layer: false, choice: false, scroll: false, plot: false, pin: false, mark: false, text: true, glyph: true, image: false, slot: false);

    internal bool Animated => SwitchPartially(@default: static _ => false, glyph: static glyph => glyph.Art.Animated, image: static image => image.Source.Switch(still: static _ => false, encoded: static encoded => encoded.FrameCount > 1));

    internal bool Hovers => SwitchPartially(@default: static _ => false, plot: static plot => plot.Hovered.IsSome);

    internal Option<Text> Written
        => SwitchPartially(@default: static _ => None, mark: static mark => mark.Figure.SwitchPartially(@default: static _ => Option<Text>.None, label: static label => Some(new Text(label.Spans))), text: static text => Some(text));

    internal Option<Scroll> Scrolling => SwitchPartially(@default: static _ => None, scroll: static scroll => Some(scroll));

    internal Option<Lazy> Windowed => SwitchPartially(@default: static _ => None, lazy: static lazy => Some(lazy));

    internal Option<Option<Text>> NativeSlot
        => SwitchPartially(
            @default: static _ => None,
            text: static text => text.Edited.IsSome ? Some(Some(text)) : None,
            slot: static _ => Some(Option<Text>.None));

    internal Option<View> Inner
        => SwitchPartially(@default: static _ => None, overlay: static overlay => Some(overlay.Base), layer: static layer => layer.Trigger.IsNone ? Some(layer.Content.Value) : None, pin: static pin => Some(pin.Content));

    internal Option<PhysicalAxis> MainAxis
        => SwitchPartially(
            @default: static _ => None,
            flex: static flex => Some(flex.Axis),
            lazy: static lazy => Some(lazy.Axis),
            choice: static choice => Some(choice.Axis),
            collapsing: static collapsing => Some(collapsing.Axis),
            scroll: static scroll => Some(scroll.Axis));

    internal Option<PlotPlane> Plotted => SwitchPartially(@default: static _ => None, plot: static plot => Some(plot.Plane));

    internal Option<Figure> Traced => SwitchPartially(@default: static _ => None, mark: static mark => Some(mark.Figure));

    internal Option<Pin> Pinned => SwitchPartially(@default: static node => node.Inner.Bind(static inner => inner.Pinned), pin: static pin => Some(pin));

    internal bool Clips(View child) => SwitchPartially(child, @default: static (_, _) => false, scroll: static (_, _) => true, plot: static (child, _) => child.Pinned.IsNone);

    public sealed record Box : View;

    public sealed record Flex(PhysicalAxis Axis, Seq<View> Children) : View {
        public Option<Baseline> Baseline { get; init; }
        public bool Wraps { get; init; }
    }

    public sealed record Collapsing(PhysicalAxis Axis, Seq<View> Items, Func<Seq<Key>, View> Trigger) : View {
        public CollapseEnd From { get; init; } = CollapseEnd.End;
        public HashSet<Key> Kept { get; init; }
    }

    public sealed record Grid(Tracks Columns, Seq<Seq<View>> Rows) : View;

    public sealed record Lazy(PhysicalAxis Axis, Tracks Across, Seq<Key> Items) : View {
        public Option<float> Extent { get; init; }
        public StyleRole Rows { get; init; } = StyleRole.ListRow;
        public HashMap<Key, View> Realized { get; init; }
    }

    public sealed record Overlay(View Base, Seq<View> Above) : View;

    public sealed record Layer(Lazy<View> Content) : View {
        public Layer(View content) : this(new Lazy<View>(content)) { }

        public Option<Seq<Key>> Anchor { get; init; } = Some(Seq<Key>());
        public UnitPoint Side { get; init; } = UnitPoint.Bottom;
        public float Gap { get; init; }
        public bool Flips { get; init; } = true;
        public Option<IO<Unit>> Dismissed { get; init; }
        public bool Modal { get; init; }
        public Option<Trigger> Trigger { get; init; }
    }

    public sealed record Choice(PhysicalAxis Axis, Seq<View> Alternatives) : View;

    public sealed record Scroll(PhysicalAxis Axis, View Content) : View {
        public Option<UnitPoint> Snap { get; init; }
        public Option<Seq<Key>> Follows { get; init; }
        public bool KeepsEnd { get; init; }
    }

    public sealed record Plot(PlotPlane Plane, Seq<View> Children) : View {
        public Seq<Guide> Guides { get; init; }
        public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
        public Option<Func<Nearest, View>> Crosshair { get; init; }
    }

    public sealed record Pin(Vector2 At, View Content) : View {
        public Option<Vector2> Span { get; init; }
    }

    public sealed record Mark(Figure Figure) : View;

    public sealed record Text(Seq<Span> Spans) : View {
        public string Content => string.Concat(Spans.Map(static span => span.Text));
        public Option<int> MaxLines { get; init; }
        public Option<float> MaxHeight { get; init; }
        public Fraction Truncation { get; init; } = Fraction.MaxValue;
        public TextAlignment Alignment { get; init; } = TextAlignment.Auto;
        public Option<TextRange> Selected { get; init; }
        public Option<Func<Edit<string>, IO<Unit>>> Edited { get; init; }
        public Option<string> Placeholder { get; init; }
    }

    public sealed record Glyph(GlyphSource Art) : View;

    public sealed record Image(ImageSource Source) : View {
        public ImageFit Fit { get; init; } = ImageFit.Stretch;
        public Factor Density { get; init; } = Factor.Unit;
        public ImageRendering Rendering { get; init; } = ImageRendering.Auto;
        public Option<ColorRamp> Scale { get; init; }
    }

    public sealed record Slot : View;
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Trigger {
    private Trigger(Seq<Act> acts) => Acts = acts;

    internal Seq<Act> Acts { get; }
    internal bool AtPointer => Map(hover: false, press: false, secondary: true);
    internal Option<AccessRole> AnchorRole => Map(hover: None, press: Some(AccessRole.PopUpButton), secondary: None);
    internal Option<NodaTime.Duration> Hovered => Switch(hover: static hover => Some(hover.Delay), press: static press => press.Delay, secondary: static _ => None);

    public sealed record Hover(NodaTime.Duration Delay) : Trigger([]);

    public sealed record Press() : Trigger([Act.Press, Act.Confirm]) {
        public Option<NodaTime.Duration> Delay { get; init; }
    }

    public sealed record Secondary() : Trigger([Act.ShowMenu]);
}
