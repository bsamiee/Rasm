using System.Numerics;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using Topten.RichTextKit;
using UnitsNet;

namespace Rasm.Presentation;

// --- [MODELS] --------------------------------------------------------------------------

public closed record View {

    // --- [FACTS]

    public Option<Key> Key { get; init; }
    public BoxSizing BoxSizing { get; init; } = BoxSizing.Content;
    public Look Style { get; init; } = Look.None;
    public Behavior Behavior { get; init; } = Behavior.None;
    public Entrance Entrance { get; init; } = new Entrance.Fade();
    public Accessible Spoken { get; init; } = Accessible.Derived;

    public View WithState(StyleState state) => this with { Style = Style with { States = Style.States.TryAdd(state) } };

    public View LabelledBy(Key label) => this with { Spoken = Spoken with { LabelledBy = label } };

    public View Grown() => this with { BoxSizing = BoxSizing with { Width = Sizing.Fill, Height = Sizing.Fill } };

    public View Stretched(PhysicalAxis along)
        => this with {
            BoxSizing = BoxSizing with {
                Width = along.Map(horizontal: Sizing.Fill, vertical: Sizing.Content),
                Height = along.Map(horizontal: Sizing.Content, vertical: Sizing.Fill),
            },
        };

    internal static View Divider(PhysicalAxis container) => new Layers { Style = new(StyleRole.Divider), Spoken = Accessible.Derived with { Role = AccessRole.Separator } }.Stretched(container.Cross);

    // --- [PROJECTIONS]

    internal Option<TCase> Case<TCase>() where TCase : View => Optional(this as TCase);

    internal bool AcceptsBackground => this is not (Mark or Image);

    internal bool Covers => this is Mark or Text or Glyph or Image or Native;

    internal bool Shrinks => this is Grid or List or Scroll or Plotted or Image;

    internal bool InheritsStates => Style.Role.IsNone || this is Text or Glyph;

    internal bool Animated
        => this switch {
            Glyph { Icon: Icon.Art { Animated: true } } => true,
            Image image => image.Source switch {
                ImageSource.Encoded encoded => encoded.FrameCount > 1,
                ImageSource.Still or ImageSource.Backed => false,
            },
            Flex or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Text or Glyph or Native or Component => false,
        };

    internal bool Hovers => Behavior.Help.IsSome || this is Mark { Key.IsSome: true } or Plotted { Hovered.IsSome: true };

    internal Option<Text> Written
        => this switch {
            Mark { Figure: Figure.Label { Spans: var spans } } => new Text(spans),
            Text text => text,
            Flex or Grid or List or Scroll or Layers or Fitted or Overflowing or Opening or Plotted or Mark or Glyph or Image or Native or Component => None,
        };

    internal Option<PhysicalAxis> MainAxis
        => this switch {
            Flex { Axis: var axis } => axis,
            List { Axis: var axis } => axis,
            Scroll { Axis: var axis } => axis,
            Overflowing { Axis: var axis } => axis,
            Fitted { Along: var along } => along,
            Grid or Layers or Opening or Plotted or Mark or Text or Glyph or Image or Native or Component => None,
        };

    internal Option<Figure> Traced => Case<Mark>().Map(static mark => mark.Figure);
    internal Option<Figure> Inspectable => Case<Mark>().Filter(static mark => mark.Inspect).Map(static mark => mark.Figure);

    internal bool Clips(View child) => this is Scroll || (this is Plotted && child is Mark);

    // --- [CASES]

    public sealed record Flex(PhysicalAxis Axis, params Seq<View> Views) : View {
        public Gap Gap { get; init; } = Gap.Cell;
        public UnitPoint Align { get; init; }
        public bool Wraps { get; init; }
        public Option<Baseline> Baseline { get; init; }
    }

    public sealed record Grid(Tracks Columns, params Seq<Seq<View>> Rows) : View {
        public UnitPoint Align { get; init; }
    }

    public sealed record List(PhysicalAxis Axis, Seq<Key> Keys, Func<Key, View> Element) : View {
        public Option<Metric> Extent { get; init; }
        public Option<Tracks> Across { get; init; }
        public UnitPoint Align { get; init; }
        public StyleRole Rows { get; init; } = StyleRole.ListRow;
        public Option<Func<Key, float>> Estimate { get; init; }
        public bool VariableExtent { get; init; }
        public Option<Key> Anchor { get; init; }

        internal bool UsesVariableExtent => VariableExtent || Estimate.IsSome;
    }

    public sealed record Scroll(PhysicalAxis Axis, View Content) : View {
        public Option<UnitPoint> Snap { get; init; }
        public Option<Seq<Key>> Follows { get; init; }
        public bool KeepsEnd { get; init; }
    }

    public sealed record Layers(params Seq<View> Views) : View {
        public UnitPoint Align { get; init; }
    }

    public sealed record Fitted(View First, params Seq<View> Others) : View {
        public Option<PhysicalAxis> Along { get; init; }
    }

    public sealed record Overflowing(PhysicalAxis Axis, Seq<View> Views, Func<Seq<Key>, View> Rest) : View {
        public CollapseEnd From { get; init; } = CollapseEnd.End;
        public UnitPoint Align { get; init; }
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

    public sealed record Mark(Figure Figure) : View {
        public bool Inspect { get; init; } = true;
    }

    public sealed record Text(params Seq<Span> Spans) : View {
        public Option<TypeRole> Role { get; init; }
        public Option<int> MaxLines { get; init; }
        public Option<float> MaxHeight { get; init; }
        public Fraction Truncation { get; init; } = Fraction.MaxValue;
        public TextAlignment Alignment { get; init; } = TextAlignment.Auto;
        public Fraction VerticalAlignment { get; init; }
        public Option<string> Placeholder { get; init; }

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

    public sealed record Adaptive(Func<Context, View> Draw) : Component {
        public override View Drawn(Context context) => Draw(context);
    }
}

public sealed record Pinned(Vector2 At, View View) {
    public Option<Vector2> Span { get; init; }
    public UnitPoint Align { get; init; }
}

public sealed record ImageRules {
    public ImageFit Fit { get; init; } = ImageFit.Stretch;
    public Factor Density { get; init; } = Factor.Unit;
    public ImageRendering Rendering { get; init; } = ImageRendering.Auto;
    public Option<ColorRamp> Scale { get; init; }
    public Option<SKRect> Source { get; init; }
    public Option<SKSize> Footprint { get; init; }
    public FootprintPolicy FootprintPolicy { get; init; } = new FootprintPolicy.Exact();
}

public closed record FootprintPolicy {
    public Option<SKSizeI> IntrinsicLimit { get; init; }
    public Option<SKSizeI> Budget { get; init; }
    public float Overshoot { get; init; } = 1f;

    public sealed record Exact : FootprintPolicy;

    public sealed record Bucketed(int Step = 64) : FootprintPolicy {
        public float GrowthFactor { get; init; } = 1.25f;
    }

    public SKSizeI ResolvePixels(SKSize targetPoints, float scale, Option<ImageFit> fit = default, Option<SKSizeI> sourcePixels = default) {
        if (!float.IsFinite(targetPoints.Width) || !float.IsFinite(targetPoints.Height) || targetPoints.Width <= 0f || targetPoints.Height <= 0f)
            return SKSizeI.Empty;
        double effectiveScale = double.Max(float.IsFinite(scale) && scale > 0f ? scale : 1f, 1e-4d);
        double overshoot = float.IsFinite(Overshoot) && Overshoot > 1f ? Overshoot : 1d;
        double targetW = targetPoints.Width * effectiveScale * overshoot;
        double targetH = targetPoints.Height * effectiveScale * overshoot;

        Option<SKSizeI> reference = sourcePixels.Filter(static size => size is { Width: > 0, Height: > 0 })
            | IntrinsicLimit.Filter(static size => size is { Width: > 0, Height: > 0 });
        ImageFit effectiveFit = fit.IfNone(ImageFit.Stretch);
        (double rawW, double rawH) = reference.Match(
            Some: src => effectiveFit == ImageFit.Stretch
                ? (targetW, targetH)
                : Fitted(targetW, targetH, src.Width / (double)src.Height, effectiveFit == ImageFit.Cover),
            None: () => (targetW, targetH));

        (double quantizedW, double quantizedH) = this switch {
            Bucketed bucketed => Bucket(rawW, rawH, int.Max(1, bucketed.Step), float.IsFinite(bucketed.GrowthFactor) && bucketed.GrowthFactor > 1f ? bucketed.GrowthFactor : 1.25f),
            Exact => (rawW, rawH),
        };

        (double cappedW, double cappedH) = Cap(Cap((quantizedW, quantizedH), IntrinsicLimit), Budget);
        return new SKSizeI(int.Max(1, int.CreateSaturating(double.Ceiling(cappedW))), int.Max(1, int.CreateSaturating(double.Ceiling(cappedH))));
    }

    public SKSize LogicalFootprint(SKSize targetPoints, float scale, Option<ImageFit> fit = default, Option<SKSizeI> sourcePixels = default) {
        SKSizeI pixels = ResolvePixels(targetPoints, scale, fit, sourcePixels);
        float safeScale = float.IsFinite(scale) && scale > 0f ? scale : 1f;
        return pixels is { Width: > 0, Height: > 0 } ? new SKSize(pixels.Width / safeScale, pixels.Height / safeScale) : SKSize.Empty;
    }

    private static (double Width, double Height) Fitted(double targetW, double targetH, double aspect, bool cover) {
        if (!double.IsFinite(aspect) || aspect <= 0d) return (targetW, targetH);
        double byWidthH = targetW / aspect;
        double byHeightW = targetH * aspect;
        return cover
            ? byWidthH >= targetH ? (targetW, byWidthH) : (byHeightW, targetH)
            : byWidthH <= targetH ? (targetW, byWidthH) : (byHeightW, targetH);
    }

    private static (double Width, double Height) Bucket(double width, double height, int step, float growth) {
        double major = double.Max(width, height);
        if (major <= 0d) return (width, height);
        double bucket = step;
        while (bucket < major) {
            double next = double.Ceiling(bucket * growth / step) * step;
            bucket = next > bucket ? next : bucket + step;
        }

        double factor = bucket / major;
        return (width * factor, height * factor);
    }

    private static (double Width, double Height) Cap((double Width, double Height) size, Option<SKSizeI> limit)
        => limit.Filter(static bound => bound is { Width: > 0, Height: > 0 }).Match(
            Some: bound => {
                double scale = double.Min(1d, double.Min(bound.Width / size.Width, bound.Height / size.Height));
                return (size.Width * scale, size.Height * scale);
            },
            None: () => size);
}

public sealed record Context(SolvedTheme Theme, Phase Phase, Tier Tier, QuantityFormat Format, float Width) {
    internal Option<Cascade> Enclosing { get; init; }
    internal Option<Seq<Key>> Hovered { get; init; }

    public SKSize Measure(View view, SKSize offered) {
        LayoutPass pass = new([], [], Theme.Host.Shaping, Format, Tier, float.Min(offered.Width, Width));
        Cascade cascade = Enclosing.IfNone(() => Cascade.Root(Theme, Theme.Over(Tier, None), Tier));
        LayoutNode node = Layouts.Built(pass, cascade, [view.Key.IfNone(Key.Slot.Tools)], view, None);
        return Layouts.Preferred(pass, node, offered);
    }
}

public sealed record Look(Option<StyleRole> Role) {
    public static Look None { get; } = new(Option<StyleRole>.None);

    public HashSet<StyleState> States { get; init; }
    public Option<Angle> Tint { get; init; }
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

public closed record Trigger {
    internal Seq<Act> Acts
        => this switch {
            Press or Typed => [Act.Press, Act.Confirm],
            Secondary or Held => [Act.ShowMenu],
            Hover => [],
        };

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

    public sealed record Hover(NodaTime.Duration Delay) : Trigger;

    public sealed record Press : Trigger {
        public Option<NodaTime.Duration> Delay { get; init; }
    }

    public sealed record Secondary : Trigger;

    public sealed record Typed : Trigger {
        public Option<Key> Scope { get; init; }
    }

    public sealed record Held : Trigger;
}
