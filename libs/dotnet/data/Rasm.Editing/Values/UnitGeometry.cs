using System.ComponentModel;
using System.Numerics;

namespace Rasm.Editing.Values;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct UnitPoint(Fraction X, Fraction Y) : IInterpolated<UnitPoint> {
    public static UnitPoint Start { get; } = new(Fraction.MinValue, Fraction.MinValue);
    public static UnitPoint Center { get; } = new(Fraction.Half, Fraction.Half);
    public static UnitPoint Top { get; } = new(Fraction.Half, Fraction.MinValue);
    public static UnitPoint Bottom { get; } = new(Fraction.Half, Fraction.MaxValue);
    public static UnitPoint Leading { get; } = new(Fraction.MinValue, Fraction.Half);
    public static UnitPoint Trailing { get; } = new(Fraction.MaxValue, Fraction.Half);
    public static UnitPoint TopTrailing { get; } = new(Fraction.MaxValue, Fraction.MinValue);
    public static UnitPoint BottomLeading { get; } = new(Fraction.MinValue, Fraction.MaxValue);
    public static UnitPoint BottomTrailing { get; } = new(Fraction.MaxValue, Fraction.MaxValue);

    public Vector2 Vector => new((float)X, (float)Y);

    public Option<UnitPoint> Toward(UnitPoint to, float progress)
        => float.IsFinite(progress) ? Some(Interpolate(to, progress)) : None;

    internal UnitPoint Interpolate(UnitPoint to, double progress) => new(X.Interpolate(to.X, progress), Y.Interpolate(to.Y, progress));

    public float Distance(UnitPoint to) => Vector2.Distance(Vector, to.Vector);

    public static UnitPoint Clamped(Vector2 point) => new(Fraction.Clamped(point.X), Fraction.Clamped(point.Y));
}

public readonly record struct UnitLine(UnitPoint From, UnitPoint To) : IInterpolated<UnitLine> {
    public bool IsUpright => float.Abs(To.Vector.Y - From.Vector.Y) >= float.Abs(To.Vector.X - From.Vector.X);

    public UnitPoint At(Fraction at) => From.Interpolate(To, at);

    public UnitLine Shifted(Vector2 by) {
        Vector2 kept = Vector2.Clamp(by, -Vector2.Min(From.Vector, To.Vector), Vector2.One - Vector2.Max(From.Vector, To.Vector));
        return new(UnitPoint.Clamped(From.Vector + kept), UnitPoint.Clamped(To.Vector + kept));
    }

    public Option<UnitLine> Toward(UnitLine to, float progress)
        => float.IsFinite(progress) ? Some(new UnitLine(From.Interpolate(to.From, progress), To.Interpolate(to.To, progress))) : None;

    public float Distance(UnitLine to) => float.Hypot(From.Distance(to.From), To.Distance(to.To));
}

public readonly record struct UnitRect(UnitPoint Low, UnitPoint High) : IInterpolated<UnitRect> {
    public static UnitRect Unit { get; } = new(UnitPoint.Start, UnitPoint.BottomTrailing);

    public UnitPoint Center => At(UnitPoint.Center);

    public UnitPoint At(UnitPoint anchor) => new(Low.X.Interpolate(High.X, anchor.X), Low.Y.Interpolate(High.Y, anchor.Y));

    public UnitRect Centered(UnitPoint center) {
        Vector2 extent = Vector2.Abs(High.Vector - Low.Vector);
        Vector2 start = Vector2.Clamp(center.Vector - extent / 2f, Vector2.Zero, Vector2.One - extent);
        return new(UnitPoint.Clamped(start), UnitPoint.Clamped(start + extent));
    }

    [Description("Moves a corner or the middle of an edge and keeps the one across from it, at a proportion of width to height where one is given. The center moves the whole")]
    public UnitRect Moved(UnitPoint anchor, UnitPoint to, Option<Factor> aspect = default)
        => anchor == UnitPoint.Center ? Centered(to)
            : (aspect.ToSeq() is [var ratio] ? Proportioned(anchor.Vector, to.Vector, (float)ratio) : Stretched(anchor.Vector, to.Vector)) switch {
                var (low, high) when low.X < high.X && low.Y < high.Y => new UnitRect(UnitPoint.Clamped(low), UnitPoint.Clamped(high)),
                _ => this,
            };

    private (Vector2 Low, Vector2 High) Stretched(Vector2 anchor, Vector2 to) {
        Vector2 first = Vector2.ConditionalSelect(Vector2.Equals(anchor, Vector2.Zero), to, Low.Vector);
        Vector2 last = Vector2.ConditionalSelect(Vector2.Equals(anchor, Vector2.One), to, High.Vector);
        return (Vector2.Min(first, last), Vector2.Max(first, last));
    }

    private (Vector2 Low, Vector2 High) Proportioned(Vector2 anchor, Vector2 to, float aspect) {
        Vector2 ratio = new(aspect, 1f);
        Vector2 fixedAt = Vector2.Lerp(High.Vector, Low.Vector, anchor);
        Vector2 outward = 2f * anchor - Vector2.One;
        Vector2 room = Vector2.MinNumber(fixedAt / (Vector2.One - anchor), (Vector2.One - fixedAt) / anchor);
        float height = Vector2.Dot((to - fixedAt) * outward, ratio) / Vector2.Dot(outward * outward, ratio * ratio);
        Vector2 size = float.Clamp(height, 0f, float.Min(room.Y, room.X / aspect)) * ratio;
        return (fixedAt - (Vector2.One - anchor) * size, fixedAt + anchor * size);
    }

    public static UnitRect Fitted(Factor proportion, Vector2 pixels) {
        float share = (float)proportion * pixels.Y / pixels.X;
        Vector2 extent = share > 1f ? new(1f, 1f / share) : new(share, 1f);
        return new(UnitPoint.Clamped((Vector2.One - extent) / 2f), UnitPoint.Clamped((Vector2.One + extent) / 2f));
    }

    [Description("Drags a corner to a pointer and keeps the one across from it, given as the anchor. At a proportion of pixels it is the largest that fits the box between them. A drag that leaves less than a pixel changes nothing")]
    public UnitRect Resized(UnitPoint anchor, UnitPoint pointer, Vector2 pixels, Option<Factor> proportion = default) {
        Vector2 direction = new(anchor.X == Low.X ? 1f : -1f, anchor.Y == Low.Y ? 1f : -1f);
        Vector2 requested = (pointer.Vector - anchor.Vector) * direction;
        Vector2 extent = proportion.Map(held => Fitted(held, pixels)).Map(fitted => {
            Vector2 span = fitted.High.Vector - fitted.Low.Vector;
            return span * float.Min(requested.X / span.X, requested.Y / span.Y);
        }).IfNone(requested);
        Vector2 moved = anchor.Vector + extent * direction;
        return extent.X * pixels.X >= 1f && extent.Y * pixels.Y >= 1f
            ? new UnitRect(UnitPoint.Clamped(Vector2.Min(anchor.Vector, moved)), UnitPoint.Clamped(Vector2.Max(anchor.Vector, moved)))
            : this;
    }

    public Option<UnitRect> Toward(UnitRect to, float progress)
        => float.IsFinite(progress) ? Some(new UnitRect(Low.Interpolate(to.Low, progress), High.Interpolate(to.High, progress))) : None;

    public float Distance(UnitRect to) => float.Hypot(Low.Distance(to.Low), High.Distance(to.High));
}
