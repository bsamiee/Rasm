using System.Diagnostics.CodeAnalysis;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Skia.Media;

public closed record Shape {
    internal bool Weighted
        => this switch {
            Icon => true,
            Placed { Inner.Weighted: var weighted } => weighted,
            Combined { First.Weighted: var first, Second.Weighted: var second } => first || second,
            Rounded or Capsule or Outlined => false,
        };

    public sealed record Rounded : Shape;

    public sealed record Capsule : Shape;

    public sealed record Outlined : Shape {
        private readonly int _hash;

        private Outlined(SKPath path, string data) => (Path, PathData, _hash) = (path, data, StringComparer.Ordinal.GetHashCode(data));

        public string PathData { get; }

        internal SKPath Path { get; }

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && _hash == other._hash && string.Equals(PathData, other.PathData, StringComparison.Ordinal);

        public override int GetHashCode() => _hash;

        [MethodShape]
        public static Fin<Outlined> Validated(string pathData)
            => Optional(SKPath.ParseSvgPathData(pathData)).ToFin(Fault.Of(SkiaReason.Unreadable, pathData))
                .Bind(path => Fault.Unless(!path.Bounds.IsEmpty, SkiaReason.Unreadable, pathData)
                    .BiMap(Succ: _ => new Outlined(path, path.ToSvgPathData()), Fail: refused => path.Using(_ => refused)));
    }

    public sealed record Icon(IconSet Set, Outlined Outline) : Shape;

    public sealed record Placed(Shape Inner, SKRect Unit) : Shape;

    public sealed record Combined(Shape First, SKPathOp Op, Shape Second) : Shape;
}
