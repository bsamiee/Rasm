using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using Rasm.Geometry.Curves;
using Rasm.Skia.Rendering;
using Rasm.Typography;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(Square))]
[ValidationError<Fault<SkiaReason>>]
public readonly partial struct Corners {
    public float TopLeft { get; }
    public float TopRight { get; }
    public float BottomRight { get; }
    public float BottomLeft { get; }

    internal Corners(Vector4 radii) : this(radii.X, radii.Y, radii.Z, radii.W) { }

    public Vector4 Clockwise => new(TopLeft, TopRight, BottomRight, BottomLeft);
    public Option<float> Uniform => Clockwise == new Vector4(TopLeft) ? Some(TopLeft) : None;
    public float Largest => float.Max(float.Max(TopLeft, TopRight), float.Max(BottomRight, BottomLeft));

    [MethodShape]
    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft)
        => TryCreate(topLeft, topRight, bottomRight, bottomLeft, out Corners made, out Fault<SkiaReason>? fault) ? made : fault;

    public static Fin<Corners> Round(float radius) => Validated(radius, radius, radius, radius);

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float topLeft, ref float topRight, ref float bottomRight, ref float bottomLeft) {
        Vector4 radii = new(topLeft, topRight, bottomRight, bottomLeft);
        validationError = Vector4.AllWhereAllBitsSet(Vector4.IsFinite(radii)) && Vector4.GreaterThanOrEqualAll(radii, Vector4.Zero)
            ? null : Fault.Of(SkiaReason.Range, radii);
    }

    internal SKRoundRect Rounded(SKRect frame) {
        SKRoundRect shape = new();
        shape.SetRectRadii(frame, [new(TopLeft, TopLeft), new(TopRight, TopRight), new(BottomRight, BottomRight), new(BottomLeft, BottomLeft)]);
        return shape;
    }

    internal Corners Fitted(SKSize size) {
        double scale = size is { Width: > 0f and < float.PositiveInfinity, Height: > 0f and < float.PositiveInfinity }
            ? double.Min(1d, double.Min(size.Width / double.Max((double)TopLeft + TopRight, (double)BottomLeft + BottomRight),
                size.Height / double.Max((double)TopLeft + BottomLeft, (double)TopRight + BottomRight)))
            : 0d;
        return new((float)(TopLeft * scale), (float)(TopRight * scale), (float)(BottomRight * scale), (float)(BottomLeft * scale));
    }
}

public closed record Shape {
    public sealed record Rounded : Shape;

    public sealed record Capsule : Shape;

    public sealed record Outlined : Shape {
        private readonly int _hash;
        private readonly Either<string, VectorPath> _source;

        public string PathData => _source.IfRight(static path => path.To());

        internal VectorPath Geometry { get; }
        internal SKRect Bounds { get; }

        private Outlined(SKPath path, SKRect bounds, Either<string, VectorPath> source)
            => (Geometry, Bounds, _source, _hash) = (source.IfLeft(_ => path.Outline()), bounds, source, source.GetHashCode());

        [MethodShape]
        public static Fin<Outlined> Validated(string pathData)
            => Fault.Unless(!string.IsNullOrWhiteSpace(pathData), SkiaReason.Unreadable, pathData)
                .Bind(_ => Optional(SKPath.ParseSvgPathData(pathData)).ToFin(Fault.Of(SkiaReason.Unreadable, pathData)))
                .Bind(path => Measured(path, pathData));

        public static Fin<Outlined> Validated(VectorPath path)
            => Try.lift(path.Drawn).Run().Bind(drawn => Measured(drawn, path));

        private static Fin<Outlined> Measured(SKPath path, Either<string, VectorPath> source)
            => path.Using(held => {
                SKRect bounds = held.TightBounds;
                return Fault.Unless(held.SegmentMasks is not default(SKPathSegmentMask)
                        && bounds is { Width: > 0f } or { Height: > 0f }
                        && float.IsFinite(bounds.Width) && float.IsFinite(bounds.Height), SkiaReason.Unreadable, source.Match<object>(identity, identity))
                    .Map(_ => new Outlined(held, bounds, source));
            });

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && _hash == other._hash && _source == other._source;

        public override int GetHashCode() => _hash;
    }

    public sealed record Icon(IconGrid Grid, Outlined Outline) : Shape {
        public bool Mirrors { get; init; }
    }

    public sealed record Placed(Shape Inner, SKRect Unit) : Shape;

    public sealed record Combined(Shape First, SKPathOp Op, Shape Second) : Shape;

    internal bool Weighted
        => this switch {
            Icon => true,
            Placed { Inner.Weighted: var weighted } => weighted,
            Combined { First.Weighted: var first, Second.Weighted: var second } => first || second,
            Rounded or Capsule or Outlined => false,
        };
}
