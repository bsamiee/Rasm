using System.Collections.Generic;
using System.Numerics;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal float End(SKRect rect) => Map(horizontal: rect.Right, vertical: rect.Bottom);
}

public closed record Sizing {
    public sealed record Fixed(Metric Extent) : Sizing;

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
        => Layouts.Distribute(sizes.Map((sizing, index) => sizing.Track(content.At(index).IfNone(0f), space, theme)), space);

    public static Seq<float> Shared(Seq<(float Minimum, float Maximum, float Weight)> rows, float space)
        => Layouts.Distribute(rows.Map(static row => {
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
    public Option<CellSpan> Span { get; init; }
    public Option<PhysicalAxis> Sticks { get; init; }
}

public sealed record Limits(Option<Metric> Min, Option<Metric> Max) {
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

public sealed record CellSpan(int Columns, int Rows);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {
    internal static float Summed(Seq<float> extents, float gap) => (float)(extents.Sum(static extent => (double)extent) + (double)gap * int.Max(0, extents.Count - 1));

    internal static float WithoutGaps(float room, float gap, int count) => (float)((double)room - (double)gap * int.Max(0, count - 1));

    internal static Seq<float> Distribute(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, float space) {
        Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> strict = items.Strict();
        return (float.IsFinite(space) ? space - strict.Sum(static item => (double)item.Basis) : 0d) switch {
            > 0d and var free => Grown(strict, free),
            < 0d and > double.NegativeInfinity and var deficit => Shrunk(strict, -deficit),
            _ => strict.Map(static item => item.Basis).Strict(),
        };
    }

    private static Seq<float> Shrunk(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, double deficit) {
        HashMap<int, double> retained = toSeq(items.Filter(static item => item.Floor < item.Basis)
            .Choose(static item => item.Tier.Map(tier => (Tier: tier, Room: (double)item.Basis - item.Floor)))
            .AggregateBy(static item => item.Tier, 0d, static (room, item) => room + item.Room).OrderBy(static tier => tier.Key))
            .Fold((Remaining: deficit, Fractions: HashMap<int, double>()), static (held, tier) => (
                double.Max(0d, held.Remaining - tier.Value),
                held.Fractions.Add(tier.Key, double.Max(0d, 1d - held.Remaining / tier.Value)))).Fractions;
        return items.Map(item => item.Tier.Bind(retained.Find)
            .Map(keep => (float)double.FusedMultiplyAdd((double)item.Basis - item.Floor, keep, item.Floor)).IfNone(item.Basis)).Strict();
    }

    private static Seq<float> Grown(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, double free) {
        IEnumerable<(double Capacity, double Weight, double Limit)> active = items
            .Filter(static item => item.Most > item.Basis && item.Weight > 0f)
            .Map(static item => (Capacity: (double)item.Most - item.Basis, Weight: (double)item.Weight))
            .Map(static item => (item.Capacity, item.Weight, Limit: item.Capacity / item.Weight)).OrderBy(static item => item.Limit);
        double scale = toSeq(active.ScanRight(static (item, later) => (item.Capacity, item.Weight + later.Weight, item.Limit)))
            .Scan((Free: free, Scale: 0d, Done: false), static (held, item) => (held.Free / item.Weight) switch {
                var share when share <= item.Limit => (held.Free, share, true),
                _ => (held.Free - item.Capacity, item.Limit, false),
            }).TakeUntil(static held => held.Done).Last().Scale;
        return items.Map(item => (float)double.Min(item.Most, double.FusedMultiplyAdd(scale, item.Weight, item.Basis))).Strict();
    }
}
