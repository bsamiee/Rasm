using System.Diagnostics.CodeAnalysis;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Shape {
    public sealed record Rounded : Shape;

    public sealed record Capsule : Shape;

    public sealed record Outlined : Shape {
        private Outlined(SKPath path) => (Path, PathData) = (path, path.ToSvgPathData());

        public string PathData { get; }

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && string.Equals(PathData, other.PathData, StringComparison.Ordinal);

        public override int GetHashCode() => StringComparer.Ordinal.GetHashCode(PathData);

        public static Fin<Outlined> Validated(string pathData) {
            SKPath? parsed = SKPath.ParseSvgPathData(pathData);
            return Optional(parsed)
                .Filter(static path => !path.Bounds.IsEmpty)
                .Map<Fin<Outlined>>(static path => new Outlined(path))
                .IfNone(() => {
                    parsed?.Dispose();
                    return Fault.Of(UIReason.Unreadable, pathData);
                });
        }

        internal SKPath Path { get; }
    }

    public sealed record Icon(IconSet Set, Outlined Outline) : Shape {
        public View Drawn => new View.Box { Role = StyleRole.Icon, Sheet = new StyleSheet(HashMap((StyleRole.Icon, new ViewStyle { Shape = this }))) };
    }

    public sealed record Placed(Shape Inner, SKRect Unit) : Shape;

    public sealed record Combined(Shape First, SKPathOp Op, Shape Second) : Shape;
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class IconSet {
    public static IconSet Lucide { get; } = new(24f, 2f);
    public static IconSet Tabler { get; } = new(24f, 2f);
    public static IconSet Fluent { get; } = new(20f, 1f);
    public static IconSet MaterialCommunity { get; } = new(24f, 2f);

    public float Grid { get; }
    public float Stem { get; }

    internal SKRect Box => SKRect.Create(Grid, Grid);

    public static Fin<IconSet> Validated(float grid, float stem)
        => Fault.Unless(float.IsFinite(grid) && grid > 0f && float.IsFinite(stem) && stem >= 0f, UIReason.Range, (grid, stem)).Map(_ => new IconSet(grid, stem));
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class Corners {
    public static Corners Square { get; } = new(0f, 0f, 0f, 0f);

    public float TopLeft { get; }
    public float TopRight { get; }
    public float BottomRight { get; }
    public float BottomLeft { get; }

    public Option<float> Uniform => Seq(TopRight, BottomRight, BottomLeft).ForAll(radius => radius.CompareTo(TopLeft) is 0) ? Some(TopLeft) : None;

    internal Seq<float> Clockwise => [TopLeft, TopRight, BottomRight, BottomLeft];

    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft)
        => Fault.Unless(Seq(topLeft, topRight, bottomRight, bottomLeft).ForAll(static radius => float.IsFinite(radius) && radius >= 0f), UIReason.Range, (topLeft, topRight, bottomRight, bottomLeft)).Map(_ => new Corners(topLeft, topRight, bottomRight, bottomLeft));

    internal static Corners Round(float radius) => new(radius, radius, radius, radius);

    internal Corners Within(SKRect outer, SKRect inner) {
        (float Left, float Top, float Right, float Bottom) gap =
            (float.Max(0f, inner.Left - outer.Left), float.Max(0f, inner.Top - outer.Top), float.Max(0f, outer.Right - inner.Right), float.Max(0f, outer.Bottom - inner.Bottom));
        return new(Concentric(TopLeft, gap.Left, gap.Top), Concentric(TopRight, gap.Right, gap.Top), Concentric(BottomRight, gap.Right, gap.Bottom), Concentric(BottomLeft, gap.Left, gap.Bottom));
    }

    internal SKRoundRect Rounded(SKRect frame) {
        SKRoundRect shape = new();
        shape.SetRectRadii(frame, [.. Clockwise.Select(static radius => new SKPoint(radius, radius))]);
        return shape;
    }

    internal Corners Fitted(SKSize size) {
        using SKRoundRect fitted = Rounded(SKRect.Create(size));
        return fitted.Radii switch { var radii => new(radii[0].X, radii[1].X, radii[2].X, radii[3].X) };
    }

    private static float Concentric(float outer, float across, float down) => float.Max(0f, outer - float.Max(across, down));
}
