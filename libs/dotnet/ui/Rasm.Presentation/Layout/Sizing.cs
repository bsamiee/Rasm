using System.Collections.Generic;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Presentation.Layout;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<int>(SkipIComparable = true)]
public sealed partial class PhysicalAxis {
    public static readonly PhysicalAxis Horizontal = new(0);
    public static readonly PhysicalAxis Vertical = new(1);

    public PhysicalAxis Cross => Map(horizontal: Vertical, vertical: Horizontal);

    public float Of(Vector2 value) => value[Key];

    public float Of(SKSize size) => Of(size.ToPoint());

    public float Of(UnitPoint point) => Of(point.Vector);

    public Vector2 With(Vector2 value, float along) => value.WithElement(Key, along);

    public SKRect Spanned(SKRect frame, float start, float extent) => SKRect.Create(With(frame.Location, start), new SKSize(With(frame.Size.ToPoint(), extent)));

    internal float End(SKRect rect) => Of(new SKPoint(rect.Right, rect.Bottom));
}

public closed record Sizing {
    public static Sizing Content { get; } = new Fit();
    public static Sizing Fill { get; } = new Grow(Factor.Unit);

    public Limits Limits { get; init; } = Limits.Open;

    internal float GrowWeight
        => this switch {
            Grow { Weight: var weight } => (float)weight,
            Fixed or Fit or Share => 0f,
        };

    internal Option<int> ShrinkTier
        => this switch {
            Fixed => None,
            Grow => Some(0),
            Fit or Share => Some(1),
        };

    internal bool Stretches => GrowWeight > 0f;

    internal Option<float> Definite(SolvedTheme theme)
        => this switch {
            Fixed { Extent: var extent } => Limits.Clamped(theme.Points(extent), theme),
            Fit or Grow or Share => None,
        };

    public static Seq<float> Shared(Seq<Sizing> sizes, Seq<float> content, float space, SolvedTheme theme)
        => Layouts.Distribute(sizes.Zip(content, (sizing, fit) => (Sizing: sizing, Basis: sizing.Based(fit, space, theme), Floor: sizing.Floor(0f, theme))), space, theme);

    internal float Floor(float content, SolvedTheme theme) => float.Max(Limits.Solved(theme).Least, content);

    internal float Based(float fit, float space, SolvedTheme theme)
        => Limits.Clamped(this switch {
            Fixed { Extent: var extent } => theme.Points(extent),
            Share { Of: var of } when float.IsFinite(space) => (float)of * space,
            Fit or Grow or Share => fit,
        }, theme);

    public sealed record Fixed(Metric Extent) : Sizing;

    public sealed record Fit : Sizing;

    public sealed record Grow(Factor Weight) : Sizing;

    public sealed record Share(Fraction Of) : Sizing;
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
        float least = Min.Map(theme.Points).IfNone(0f);
        return (least, float.Max(least, Max.Map(theme.Points).IfNone(float.PositiveInfinity)));
    }

    internal float Clamped(float value, SolvedTheme theme) {
        (float least, float most) = Solved(theme);
        return float.Clamp(value, least, most);
    }
}

public sealed record CellSpan(int Columns, int Rows);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {
    internal static float Summed(Seq<float> extents, float gap) => extents.Sum(static extent => extent) + gap * int.Max(0, extents.Count - 1);

    internal static float WithoutGaps(float room, float gap, int count) => room - gap * int.Max(0, count - 1);

    internal static Seq<float> Distribute(Seq<(Sizing Sizing, float Basis, float Floor)> items, float space, SolvedTheme theme) {
        Seq<(Sizing Sizing, float Basis, float Floor)> strict = items.Strict();
        double[] extents = [.. strict.Map(static item => (double)item.Basis)];
        double free = space - TensorPrimitives.Sum(extents);
        return (float.IsFinite(space), free) switch {
            (true, > 0d) when strict.Exists(static item => item.Sizing.Stretches) => Grown(strict, extents, free, theme),
            (true, < 0d) => toSeq(toSeq(strict.Map(static item => item.Sizing.ShrinkTier).Somes().Distinct().Order())
                .Fold(extents, (held, tier) => Shrunk(strict, held, TensorPrimitives.Sum(held) - space, tier))).Map(static extent => (float)extent).Strict(),
            _ => strict.Map(static item => item.Basis).Strict(),
        };
    }

    private static double[] Shrunk(Seq<(Sizing Sizing, float Basis, float Floor)> items, double[] extents, double deficit, int tier) {
        double[] room = [.. items.Map((item, index) => item.Sizing.ShrinkTier == Some(tier) ? double.Max(0d, extents[index] - item.Floor) : 0d)];
        double total = TensorPrimitives.Sum(room);
        TensorPrimitives.MultiplyAdd(room, total switch { > 0d => -double.Clamp(deficit, 0d, total) / total, _ => 0d }, extents, room);
        return room;
    }

    private static Seq<float> Grown(Seq<(Sizing Sizing, float Basis, float Floor)> items, double[] extents, double free, SolvedTheme theme) {
        Seq<float> most = items.Map((item, index) => item.Sizing.Stretches ? item.Sizing.Limits.Solved(theme).Most : (float)extents[index]).Strict();
        IEnumerable<(double Capacity, double Weight, double Limit)> active = items
            .Map((item, index) => (Capacity: most[index] - extents[index], Weight: (double)item.Sizing.GrowWeight))
            .Filter(static item => item.Capacity > 0d && item.Weight > 0d)
            .Map(static item => (item.Capacity, item.Weight, Limit: item.Capacity / item.Weight)).OrderBy(static item => item.Limit);
        double scale = toSeq(active.ScanRight(static (item, later) => (item.Capacity, item.Weight + later.Weight, item.Limit)))
            .Scan((Free: free, Scale: 0d, Done: false), static (held, item) => (held.Free / item.Weight) switch {
                var share when share <= item.Limit => (held.Free, share, true),
                _ => (held.Free - item.Capacity, item.Limit, false),
            }).TakeUntil(static held => held.Done).Last().Scale;
        return items.Map((item, index) => item.Sizing.Stretches ? (float)double.Min(most[index], extents[index] + scale * item.Sizing.GrowWeight) : item.Basis).Strict();
    }
}
