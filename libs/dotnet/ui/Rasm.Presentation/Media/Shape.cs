using System.Diagnostics.CodeAnalysis;
using System.Numerics;
using System.Reflection;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Rendering;
using SkiaSharp;

namespace Rasm.Presentation.Media;

// --- [MODELS] --------------------------------------------------------------------------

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

        internal long ApproximateBytes => Path.PointCount * 8L + Path.VerbCount + 128L;

        public bool Equals([NotNullWhen(true)] Outlined? other) => other is not null && _hash == other._hash && string.Equals(PathData, other.PathData, StringComparison.Ordinal);

        public override int GetHashCode() => _hash;

        [MethodShape]
        public static Fin<Outlined> Validated(string pathData)
            => Optional(SKPath.ParseSvgPathData(pathData)).ToFin(Fault.Of(PresentationReason.Unreadable, pathData))
                .Bind(path => Fault.Unless(!path.Bounds.IsEmpty, PresentationReason.Unreadable, pathData)
                    .BiMap(Succ: _ => new Outlined(path, path.ToSvgPathData()), Fail: refused => path.Using(_ => refused)));
    }

    public sealed record Icon(IconSet Set, Outlined Outline) : Shape;

    public sealed record Placed(Shape Inner, SKRect Unit) : Shape;

    public sealed record Combined(Shape First, SKPathOp Op, Shape Second) : Shape;
}

[ComplexValueObject]
[ValidationError<Fault<PresentationReason>>]
public sealed partial class IconSet {
    public static IconSet Lucide { get; } = new(24f, 2f);
    public static IconSet Tabler { get; } = new(24f, 2f);
    public static IconSet Fluent { get; } = new(20f, 1f);
    public static IconSet MaterialCommunity { get; } = new(24f, 2f);

    public float Grid { get; }
    public float Stem { get; }

    internal SKRect Box => SKRect.Create(Grid, Grid);

    [MethodShape]
    public static Fin<IconSet> Validated(float grid, float stem) => TryCreate(grid, stem, out IconSet? made, out Fault<PresentationReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<PresentationReason>? validationError, ref float grid, ref float stem)
        => validationError = float.IsFinite(grid) && grid > 0f && float.IsFinite(stem) && stem >= 0f
            ? null : Fault.Of(PresentationReason.Range, (grid, stem));
}

[ComplexValueObject(AllowDefaultStructs = true, DefaultInstancePropertyName = nameof(Square))]
[ValidationError<Fault<PresentationReason>>]
public readonly partial struct Corners {
    internal Corners(Vector4 radii) : this(radii.X, radii.Y, radii.Z, radii.W) { }

    public float TopLeft { get; }
    public float TopRight { get; }
    public float BottomRight { get; }
    public float BottomLeft { get; }

    public Vector4 Clockwise => new(TopLeft, TopRight, BottomRight, BottomLeft);
    public Option<float> Uniform => Clockwise == new Vector4(TopLeft) ? Some(TopLeft) : None;
    public float Largest => float.Max(float.Max(TopLeft, TopRight), float.Max(BottomRight, BottomLeft));

    internal float[] Radii => [TopLeft, TopRight, BottomRight, BottomLeft];

    [MethodShape]
    public static Fin<Corners> Validated(float topLeft, float topRight, float bottomRight, float bottomLeft)
        => TryCreate(topLeft, topRight, bottomRight, bottomLeft, out Corners made, out Fault<PresentationReason>? fault) ? made : fault;

    public static Fin<Corners> Round(float radius) => Validated(radius, radius, radius, radius);

    static partial void ValidateFactoryArguments(ref Fault<PresentationReason>? validationError, ref float topLeft, ref float topRight, ref float bottomRight, ref float bottomLeft) {
        Vector4 radii = new(topLeft, topRight, bottomRight, bottomLeft);
        validationError = Vector4.AllWhereAllBitsSet(Vector4.IsFinite(radii)) && Vector4.GreaterThanOrEqualAll(radii, Vector4.Zero)
            ? null : Fault.Of(PresentationReason.Range, radii);
    }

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
        Vector4 ratios = Vector4.ConditionalSelect(Vector4.GreaterThan(sides, Vector4.Zero), new Vector4(size.Width, size.Height, size.Width, size.Height) / sides, Vector4.One);
        return new(Clockwise * float.Clamp(float.Min(float.Min(ratios.X, ratios.Y), float.Min(ratios.Z, ratios.W)), 0f, 1f));
    }
}

public closed record Icon {

    // --- [RESOURCES]

    private static readonly Seq<string> s_kinds = ["svg", "json"];

    public static Fin<Icon> Embedded(Assembly assembly, string name) {
        Seq<(string Light, string Dark)> tried = s_kinds.Map(kind => (Light: $"icons/{name}.{kind}", Dark: $"icons/{name}.dark.{kind}")).Strict();
        return tried
            .Choose(resources => from light in Read(assembly, resources.Light)
                                 let dark = Read(assembly, resources.Dark)
                                 select (Icon)new Art(string.Join('/', [assembly.GetName().Name, resources.Light, .. dark.Map(_ => resources.Dark).ToSeq()]), light) {
                                     Dark = dark,
                                 })
            .Head
            .ToFin(Fault.Of(PresentationReason.Missing, tried.Map(static resources => resources.Light)));
    }

    private static Option<SKData> Read(Assembly assembly, string resource)
        => Optional(assembly.GetManifestResourceStream(resource)).Map(static stream => stream.Using(static held => SKData.Create(held)));

    // --- [CASES]

    public sealed record Outlined(Shape.Icon Shape) : Icon;

    public sealed record Art(string Key, SKData Light) : Icon {
        private const double Flare = 0.05d;
        private static readonly double s_crossover = double.Sqrt((Flare + 1d) * Flare) - Flare;

        public Option<SKData> Dark { get; init; }
        public bool Tinted { get; init; }
        public HashMap<string, ColorValue> Classes { get; init; }

        internal bool Animated => Light.AsSpan().TrimStart(" \t\r\n\uFEFF"u8) is [(byte)'{', ..];

        public bool Equals([NotNullWhen(true)] Art? other)
            => ReferenceEquals(this, other) || (other is not null && string.Equals(Key, other.Key, StringComparison.Ordinal) && Tinted == other.Tinted && Classes == other.Classes
                && Same(Light, other.Light) && (from one in Dark from shade in other.Dark select Same(one, shade)).IfNone(Dark.IsNone && other.Dark.IsNone));

        public override int GetHashCode() => HashCode.Combine(StringComparer.Ordinal.GetHashCode(Key), Dark.IsSome, Tinted);

        internal bool Shaded(SKColorF under) => Dark.IsSome && under.ToUnicolour().RelativeLuminance < s_crossover;

        internal SKData Shown(bool shaded) => shaded ? Dark.IfNone(Light) : Light;

        private static bool Same(SKData one, SKData other) => ReferenceEquals(one, other) || one.AsSpan().SequenceEqual(other.AsSpan());
    }
}

public closed record PathEffect {
    internal bool Timed
        => this switch {
            Dash { Drift: not 0f } or Stamp { Drift: not 0f } => true,
            Dash or Trim or Stamp or Corner => false,
        };

    internal SKPathEffect? Effect(float width, float clock)
        => this switch {
            Dash dash => SKPathEffect.CreateDash([.. dash.Rhythm.Map(beat => beat * width)], (dash.Phase + dash.Drift * clock) * width),
            Trim { From: var from, To: var to } when from > to => SKPathEffect.CreateTrim((float)to, (float)from, SKTrimPathEffectMode.Inverted),
            Trim { From: var from, To: var to } => SKPathEffect.CreateTrim((float)from, (float)to),
            Stamp stamp => SKPathEffect.Create1DPath(stamp.Mark.Path, (float)stamp.Advance, stamp.Phase + stamp.Drift * clock, stamp.Style),
            Corner { Radius: var radius } => SKPathEffect.CreateCorner((float)radius),
        };

    public sealed record Dash : PathEffect {
        private Dash(Seq<float> rhythm) => Rhythm = rhythm;

        public Seq<float> Rhythm { get; }
        public float Phase { get; init; }
        public float Drift { get; init; }

        [MethodShape]
        public static Fin<Dash> Validated(Seq<float> rhythm)
            => Fault.Unless(int.IsEvenInteger(rhythm.Count) && rhythm.ForAll(static beat => float.IsFinite(beat) && beat >= 0f)
                && rhythm.Exists(static beat => beat > 0f),
                PresentationReason.Range, rhythm).Map(_ => new Dash(rhythm));
    }

    public sealed record Trim(Fraction From, Fraction To) : PathEffect;

    public sealed record Stamp(Shape.Outlined Mark, Factor Advance) : PathEffect {
        public SKPath1DPathEffectStyle Style { get; init; } = SKPath1DPathEffectStyle.Rotate;
        public float Phase { get; init; }
        public float Drift { get; init; }
    }

    public sealed record Corner(Factor Radius) : PathEffect;
}

public sealed record Stroke(ColorValue Color) {
    public Seq<Seq<PathEffect>> Patterns { get; init; }
    public SKStrokeCap Cap { get; init; } = SKStrokeCap.Round;
    public SKStrokeJoin Join { get; init; } = SKStrokeJoin.Round;

    internal bool Timed => Patterns.Exists(static cycle => cycle.Exists(static pattern => pattern.Timed));
}
