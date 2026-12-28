using System.Diagnostics.CodeAnalysis;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Shape {
    public sealed record Rounded : Shape;

    public sealed record Capsule : Shape;

    public sealed record Outlined : Shape {
        private readonly int _hash;

        public string PathData { get; }

        internal SKPath Path { get; }
        internal SKRect Bounds { get; }

        private Outlined(SKPath path, SKRect bounds, string data)
            => (Path, Bounds, PathData, _hash) = (path, bounds, data, StringComparer.Ordinal.GetHashCode(data));

        [MethodShape]
        public static Fin<Outlined> Validated(string pathData)
            => Fault.Unless(!string.IsNullOrWhiteSpace(pathData), SkiaReason.Unreadable, pathData)
                .Bind(_ => Optional(SKPath.ParseSvgPathData(pathData)).ToFin(Fault.Of(SkiaReason.Unreadable, pathData)))
                .Bind(path => {
                    SKRect bounds = path.TightBounds;
                    return Fault.Unless(path.SegmentMasks is not default(SKPathSegmentMask)
                            && bounds is { Width: > 0f } or { Height: > 0f }
                            && float.IsFinite(bounds.Width) && float.IsFinite(bounds.Height), SkiaReason.Unreadable, pathData)
                        .BiMap(Succ: _ => new Outlined(path, bounds, pathData), Fail: refused => path.Using(_ => refused));
                });

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && _hash == other._hash && string.Equals(PathData, other.PathData, StringComparison.Ordinal);

        public override int GetHashCode() => _hash;
    }

    public sealed record Icon(IconGrid Grid, Outlined Outline) : Shape;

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
