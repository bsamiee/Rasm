using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Rasm.UI.Styling;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, SwitchMethods = SwitchMapMethodsGeneration.DefaultWithPartialOverloads)]
public abstract partial record Shape {
    internal virtual bool Weighted => false;

    public sealed record Rounded : Shape;

    public sealed record Capsule : Shape;

    public sealed record Outlined : Shape {
        private readonly int _hash;

        private Outlined(SKPath path) {
            (Path, PathData) = (path, path.ToSvgPathData());
            _hash = StringComparer.Ordinal.GetHashCode(PathData);
        }

        public string PathData { get; }

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && string.Equals(PathData, other.PathData, StringComparison.Ordinal);

        public override int GetHashCode() => _hash;

        public static Fin<Outlined> Validated(string pathData)
            => Optional(SKPath.ParseSvgPathData(pathData)).ToFin(Fault.Of(UIReason.Unreadable, pathData))
                .Bind(path => Fault.Unless(!path.Bounds.IsEmpty, UIReason.Unreadable, pathData).BiMap(Succ: _ => new Outlined(path), Fail: refused => {
                    path.Dispose();
                    return refused;
                }));

        internal SKPath Path { get; }
    }

    public sealed record Icon(IconSet Set, Outlined Outline) : Shape {
        internal override bool Weighted => true;

        public View Drawn => new View.Box { Role = StyleRole.Icon, Sheet = new StyleSheet(HashMap((StyleRole.Icon, new ViewStyle { Shape = this }))) };
    }

    public sealed record Placed(Shape Inner, SKRect Unit) : Shape {
        internal override bool Weighted => Inner.Weighted;
    }

    public sealed record Combined(Shape First, SKPathOp Op, Shape Second) : Shape {
        internal override bool Weighted => First.Weighted || Second.Weighted;
    }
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

[ComplexValueObject(SkipFactoryMethods = true, AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(Square))]
public readonly partial struct Corners {
    public float TopLeft { get; }
    public float TopRight { get; }
    public float BottomRight { get; }
    public float BottomLeft { get; }

    public Option<float> Uniform => Clockwise == new Vector4(TopLeft) ? Some(TopLeft) : None;

    private Vector4 Clockwise => new(TopLeft, TopRight, BottomRight, BottomLeft);

    internal float[] Radii => [TopLeft, TopRight, BottomRight, BottomLeft];

    private Corners(Vector4 clockwise) : this(clockwise.X, clockwise.Y, clockwise.Z, clockwise.W) { }

    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft) {
        Vector4 radii = new(topLeft, topRight, bottomRight, bottomLeft);
        return Fault.Unless(Vector4.AllWhereAllBitsSet(Vector4.IsFinite(radii)) && Vector4.GreaterThanOrEqualAll(radii, Vector4.Zero), UIReason.Range, radii).Map(_ => new Corners(radii));
    }

    internal static Corners Round(float radius) => new(new Vector4(radius));

    internal Corners Within(SKRect outer, SKRect inner)
        => new(Vector4.Max(Vector4.Zero, Clockwise - Vector4.Max(
            new Vector4(inner.Left - outer.Left, outer.Right - inner.Right, outer.Right - inner.Right, inner.Left - outer.Left),
            Vector4.Max(Vector4.Zero, new Vector4(inner.Top - outer.Top, inner.Top - outer.Top, outer.Bottom - inner.Bottom, outer.Bottom - inner.Bottom)))));

    internal SKRoundRect Rounded(SKRect frame) {
        SKRoundRect shape = new();
        shape.SetRectRadii(frame, [new SKPoint(TopLeft, TopLeft), new SKPoint(TopRight, TopRight), new SKPoint(BottomRight, BottomRight), new SKPoint(BottomLeft, BottomLeft)]);
        return shape;
    }

    internal Corners Fitted(SKSize size) {
        Vector4 sides = Clockwise + Vector4.Shuffle(Clockwise, 1, 2, 3, 0);
        Vector4 ratios = Vector4.Min(Vector4.One, new Vector4(size.Width, size.Height, size.Width, size.Height) / Vector4.Max(sides, new Vector4(float.Epsilon)));
        return new(Clockwise * float.Min(float.Min(ratios.X, ratios.Y), float.Min(ratios.Z, ratios.W)));
    }
}
