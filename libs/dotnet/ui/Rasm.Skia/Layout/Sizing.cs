using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Baseline {
    public static readonly Baseline First = new(0, Fraction.MinValue);
    public static readonly Baseline Last = new(^1, Fraction.MinValue);
    public static readonly Baseline Cap = new(0, Fraction.MaxValue);

    internal Index Line { get; }
    internal Fraction Rise { get; }
}

public sealed record Tracks(params Seq<Sizing> Sizes) {
    public bool AutoFill { get; init; }
    public Option<Key> Shared { get; init; }
}

[SmartEnum<int>(SkipIComparable = true)]
public sealed partial class PhysicalAxis {
    public static readonly PhysicalAxis Horizontal = new(0);
    public static readonly PhysicalAxis Vertical = new(1);

    public PhysicalAxis Cross => Map(horizontal: Vertical, vertical: Horizontal);

    public float Of(Vector2 value) => value[Key];

    public float Of(SKSize size) => Map(horizontal: size.Width, vertical: size.Height);

    public float Of(UnitPoint point) => Of(point.Vector);

    public Vector2 With(Vector2 value, float along) => value.WithElement(Key, along);

    public SKRect Spanned(SKRect frame, float start, float extent)
        => Map(horizontal: new SKRect(start, frame.Top, start + extent, frame.Bottom), vertical: new SKRect(frame.Left, start, frame.Right, start + extent));

    public float End(SKRect rect) => Map(horizontal: rect.Right, vertical: rect.Bottom);
}

public closed record Sizing {
    public sealed record Fixed(StyleLength Extent) : Sizing;

    public sealed record Fit : Sizing;

    public sealed record Grow(Factor Weight) : Sizing;

    public sealed record Share(Fraction Of) : Sizing;

    public static Sizing Content { get; } = new Fit();
    public static Sizing Fill { get; } = new Grow(Factor.Unit);

    public Limits Limits { get; init; } = Limits.Open;

    internal bool Stretches => this is Grow;

    internal Option<float> Definite(SolvedTheme theme)
        => this switch {
            Fixed { Extent: var extent } => Limits.Clamped(theme.Points(extent), theme),
            Fit or Grow or Share => None,
        };

    public static Seq<float> Shared(Seq<Sizing> sizes, Seq<float> content, float space, SolvedTheme theme)
        => Extents.Distributed(sizes.Map((sizing, index) => sizing.Track(content.At(index).IfNone(0f), space, theme)), space);

    public static Seq<float> Shared(Seq<(float Minimum, float Maximum, float Weight)> rows, float space)
        => Extents.Distributed(rows.Map(static row => {
            float least = float.IsFinite(row.Minimum) ? float.Max(0f, row.Minimum) : 0f;
            float most = float.IsNaN(row.Maximum) ? least : float.Max(least, row.Maximum);
            return (Basis: least, Most: most, Weight: float.IsFinite(row.Weight) && row.Weight > 0f ? row.Weight : 0f, Floor: least, Tier: Option<int>.None);
        }), space);

    internal (float Basis, float Most, float Weight, float Floor, Option<int> Tier) Track(float fit, float space, SolvedTheme theme, float floor = 0f) {
        (float least, float most) = Limits.Solved(theme);
        (float raw, float weight, Option<int> tier) = this switch {
            Fixed { Extent: var extent } => (theme.Points(extent), 0f, Option<int>.None),
            Grow { Weight: var value } => (fit, (float)value, Some(0)),
            Share { Of: var of } => (float.IsFinite(space) ? (float)of * space : fit, 0f, Some(1)),
            Fit => (fit, 0f, Some(1)),
        };
        float basis = float.Min(most, float.MaxNumber(raw, least));
        return (basis, most, weight, float.Min(basis, float.MaxNumber(floor, least)), tier);
    }

    internal float Based(float fit, float space, SolvedTheme theme) => Track(fit, space, theme).Basis;
}

public sealed record BoxSizing(Sizing Width, Sizing Height) {
    public static BoxSizing Content { get; } = new(Sizing.Content, Sizing.Content);

    public Option<Factor> Aspect { get; init; }
    public Option<TrackSpan> Span { get; init; }
    public Option<PhysicalAxis> Sticks { get; init; }

    internal static BoxSizing Fixed(SKSize size) => new(new Sizing.Fixed(new StyleLength(size.Width)), new Sizing.Fixed(new StyleLength(size.Height)));
}

public sealed record Limits(Option<StyleLength> Min, Option<StyleLength> Max) {
    public static Limits Open { get; } = new(None, None);

    internal (float Least, float Most) Solved(SolvedTheme theme) {
        float least = float.Max(0f, Min.Map(theme.Points).Filter(float.IsFinite).IfNone(0f));
        return (least, Max.Map(theme.Points).Filter(static value => !float.IsNaN(value)).Map(value => float.Max(least, value)).IfNone(float.PositiveInfinity));
    }

    internal float Clamped(float value, SolvedTheme theme) {
        (float least, float most) = Solved(theme);
        return float.Min(most, float.MaxNumber(value, least));
    }
}

public sealed record TrackSpan(int Columns, int Rows);
