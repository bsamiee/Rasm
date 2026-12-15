using System.Numerics;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Motion;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Topten.RichTextKit;

namespace Rasm.UI;

// --- [MODELS] --------------------------------------------------------------------------

public closed record View {

    // --- [FACTS]

    public Option<Key> Key { get; init; }
    public BoxSizing Sizing { get; init; } = BoxSizing.Content;
    public Style Style { get; init; } = Style.None;
    public Behavior Behavior { get; init; } = Behavior.None;
    public Entrance Entrance { get; init; } = new Entrance.Fade();
    public Accessible Spoken { get; init; } = Accessible.Derived;

    public View WithState(StyleState state) => this with { Style = Style with { States = Style.States.TryAdd(state) } };

    public View Grown => this with { Sizing = Sizing with { Width = Layout.Sizing.Fill, Height = Layout.Sizing.Fill } };

    public View Stretched(PhysicalAxis along)
        => along.Switch(
            this,
            horizontal: static view => view with { Sizing = view.Sizing with { Width = Layout.Sizing.Fill, Height = Layout.Sizing.Content } },
            vertical: static view => view with { Sizing = view.Sizing with { Width = Layout.Sizing.Content, Height = Layout.Sizing.Fill } });

    internal static View Divider(PhysicalAxis container)
        => new Layers { Style = new(StyleRole.Divider), Spoken = Accessible.Derived with { Role = AccessRole.Separator } }.Stretched(container.Cross);

    // --- [PROJECTIONS]

    internal bool AcceptsBackground
        => this switch {
            Mark or Image => false,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Text or Glyph or Native or Component => true,
        };

    internal bool Covers
        => this switch {
            Mark or Text or Glyph or Image or Native => true,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Component => false,
        };

    internal bool Shrinks
        => this switch {
            Grid or List or Scroll or Plotted or Image => true,
            Stack or Layers or Fitted or Overflowing or Opening or Mark or Text or Glyph or Native or Component => false,
        };

    internal bool InheritsStates
        => Style.Role.IsNone || this switch {
            Text or Glyph => true,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Image or Native or Component => false,
        };

    internal bool Animated
        => this switch {
            Glyph { Icon: Icon.Art { Animated: true } } or Image { Source: ImageSource.Encoded { FrameCount: > 1 } } => true,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Text or Glyph or Image or Native or Component => false,
        };

    internal bool Hovers
        => this switch {
            Plotted { Hovered.IsSome: true } => true,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Text or Glyph or Image or Native or Component => false,
        };

    internal Option<Text> Written
        => this switch {
            Mark { Figure: Figure.Label { Spans: var spans } } => new Text(spans),
            Text text => text,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Glyph or Image or Native or Component => None,
        };

    internal Option<Scroll> Scrolling
        => this switch {
            Scroll scroll => scroll,
            Stack or Grid or List or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Text or Glyph or Image or Native or Component => None,
        };

    internal Option<PhysicalAxis> MainAxis
        => this switch {
            Stack { Axis: var axis } => axis,
            List { Axis: var axis } => axis,
            Scroll { Axis: var axis } => axis,
            Overflowing { Axis: var axis } => axis,
            Fitted { Along: var along } => along,
            Grid or Layers or Opening or Plotted or Mark or Text or Glyph or Image or Native or Component => None,
        };

    internal Option<Figure> Traced
        => this switch {
            Mark { Figure: var figure } => figure,
            Stack or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Text or Glyph or Image or Native or Component => None,
        };

    internal bool Clips(View child)
        => this switch {
            Scroll => true,
            Plotted => child is Mark,
            Stack or Grid or List or Layers or Fitted or Overflowing or Opening or Mark or Text or Glyph or Image or Native or Component => false,
        };

    // --- [CASES]

    public sealed record Stack(PhysicalAxis Axis, params Seq<View> Views) : View {
        public Gap Gap { get; init; } = Gap.Cell;
        public UnitPoint Align { get; init; } = UnitPoint.Start;
        public bool Wraps { get; init; }
        public Option<Baseline> Baseline { get; init; }
    }

    public sealed record Grid(Tracks Columns, params Seq<Seq<View>> Rows) : View {
        public UnitPoint Align { get; init; } = UnitPoint.Start;
    }

    public sealed record List(PhysicalAxis Axis, Seq<Key> Keys, Func<Key, View> Element) : View {
        public Option<Length> Extent { get; init; }
        public Option<Tracks> Across { get; init; }
        public UnitPoint Align { get; init; } = UnitPoint.Start;
        public StyleRole Rows { get; init; } = StyleRole.ListRow;
    }

    public sealed record Scroll(PhysicalAxis Axis, View Content) : View {
        public ScrollRules Rules { get; init; } = new();
    }

    public sealed record Layers(params Seq<View> Views) : View {
        public UnitPoint Align { get; init; } = UnitPoint.Start;
    }

    public sealed record Fitted(View First, params Seq<View> Others) : View {
        public Option<PhysicalAxis> Along { get; init; }
    }

    public sealed record Overflowing(PhysicalAxis Axis, Seq<View> Views, Func<Seq<Key>, View> Rest) : View {
        public CollapseEnd From { get; init; } = CollapseEnd.End;
        public UnitPoint Align { get; init; } = UnitPoint.Start;
        public HashSet<Key> Kept { get; init; }
    }

    public sealed record Opening(View Owner, Lazy<View> Opened) : View {
        public Trigger Trigger { get; init; } = new Trigger.Press();
        public Tier Tier { get; init; } = Tier.Menu;
        public UnitPoint Side { get; init; } = UnitPoint.Bottom;
        public Gap Gap { get; init; } = Gap.Row;
        public bool Flips { get; init; } = true;
        public Option<IO<Unit>> Dismissed { get; init; }
    }

    public sealed record Plotted(PlotPlane Plane, params Seq<Pinned> Views) : View {
        public Seq<Guide> Guides { get; init; }
        public Option<Func<Option<Vector2>, IO<Unit>>> Hovered { get; init; }
        public Option<Func<Option<Nearest>, IO<Unit>>> Pointed { get; init; }
        public Option<Func<Nearest, View>> Crosshair { get; init; }
    }

    public sealed record Mark(Figure Figure) : View;

    public sealed record Text(params Seq<Span> Spans) : View {
        public TypeRole Role { get; init; } = TypeRole.Body;
        public TextLayout Layout { get; init; } = new();

        public string Content => string.Concat(Spans.Map(static span => span.Text));
    }

    public sealed record Glyph(Icon Icon) : View;

    public sealed record Image(ImageSource Source) : View {
        public ImageRules Rules { get; init; } = new();
    }

    public sealed record Native(Key Control) : View;

    public abstract record Component : View {
        public abstract View Drawn(Context context);
    }
}

public readonly record struct Pinned(Vector2 At, View View) {
    public Option<Vector2> Span { get; init; }
    public UnitPoint Align { get; init; } = UnitPoint.Start;
}

public sealed record ScrollRules {
    public Option<UnitPoint> Snap { get; init; }
    public Option<Seq<Key>> Follows { get; init; }
    public bool KeepsEnd { get; init; }
}

public sealed record TextLayout {
    public Option<int> MaxLines { get; init; }
    public Option<float> MaxHeight { get; init; }
    public Fraction Truncation { get; init; } = Fraction.MaxValue;
    public TextAlignment Alignment { get; init; } = TextAlignment.Auto;
    public Fraction VerticalAlignment { get; init; }
    public Option<string> Placeholder { get; init; }
}

public sealed record ImageRules {
    public ImageFit Fit { get; init; } = ImageFit.Stretch;
    public Factor Density { get; init; } = Factor.Unit;
    public ImageRendering Rendering { get; init; } = ImageRendering.Auto;
    public Option<ColorRamp> Scale { get; init; }
}

public sealed record Context(SolvedTheme Theme, Phase Phase, Tier Tier, QuantityFormat Format, float Width);

public sealed record Style(Option<StyleRole> Role) {
    public static Style None { get; } = new(Option<StyleRole>.None);

    public HashSet<StyleState> States { get; init; }
    public Option<Hue> Tint { get; init; }
    public Option<DataSeries> Series { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public Option<SKMatrix> Transform { get; init; }
    public Option<MotionLevel> Motion { get; init; }
    public StyleSheet Rules { get; init; } = StyleSheet.Empty;
}

public sealed record Behavior {
    public static Behavior None { get; } = new();

    public Option<Part> Part { get; init; }
    public Seq<Command<Unit>> Menu { get; init; }
    public Option<View> Help { get; init; }
    public Option<Uri> Link { get; init; }
    public Option<Lift> Lift { get; init; }
    public Option<Drop> Drop { get; init; }
    public Option<Expiry> Expires { get; init; }
}

public sealed record Expiry(NodaTime.Duration Lifetime, IO<Unit> Elapsed);

public readonly record struct Measure(Gap Gap, float Times = 1f) {
    public static implicit operator Measure(Gap gap) => new(gap);
}

public closed record Trigger {
    private Trigger(Seq<Act> acts) => Acts = acts;

    internal Seq<Act> Acts { get; }

    internal bool AtPointer
        => this switch {
            Secondary => true,
            Hover or Press or Typed or Held => false,
        };

    internal Option<AccessRole> AnchorRole
        => this switch {
            Press => AccessRole.PopUpButton,
            Hover or Secondary or Typed or Held => None,
        };

    internal Option<NodaTime.Duration> Hovered
        => this switch {
            Hover { Delay: var delay } => delay,
            Press { Delay: var delay } => delay,
            Secondary or Typed or Held => None,
        };

    public sealed record Hover(NodaTime.Duration Delay) : Trigger([]);

    public sealed record Press() : Trigger([Act.Press, Act.Confirm]) {
        public Option<NodaTime.Duration> Delay { get; init; }
    }

    public sealed record Secondary() : Trigger([Act.ShowMenu]);

    public sealed record Typed() : Trigger([]);

    public sealed record Held() : Trigger([Act.ShowMenu]);
}
