using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Skia.Rendering;
using SkiaSharp;
using Svg;
using Svg.Skia;

namespace Rasm.Skia.Media;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<SkiaReason>>]
public sealed partial class IconGrid {
    public static IconGrid Lucide { get; } = new(24f, 2f);
    public static IconGrid Tabler { get; } = new(24f, 2f);
    public static IconGrid Fluent { get; } = new(20f, 1f);
    public static IconGrid MaterialCommunity { get; } = new(24f, 2f);

    public float Size { get; }
    public float Stem { get; }

    internal SKRect Box => SKRect.Create(Size, Size);

    [MethodShape]
    public static Fin<IconGrid> Validated(float size, float stem) => TryCreate(size, stem, out IconGrid? made, out Fault<SkiaReason>? fault) ? made : fault;

    static partial void ValidateFactoryArguments(ref Fault<SkiaReason>? validationError, ref float size, ref float stem)
        => validationError = size is > 0f and < float.PositiveInfinity && stem is >= 0f and < float.PositiveInfinity
            ? null : Fault.Of(SkiaReason.Range, (size, stem));
}

public closed record Icon {
    public sealed record Outlined(Shape.Icon Shape) : Icon;

    public sealed record Art(string Key, SKData Light) : Icon {
        private const double Flare = 0.05d;

        private static readonly double s_crossover = double.Sqrt((Flare + 1d) * Flare) - Flare;
        private static readonly ConditionalWeakTable<SKData, Lazy<bool>> s_animated = [];

        public Option<SKData> Dark { get; init; }
        public bool Tinted { get; init; }
        public HashMap<(string Name, SKPaintStyle Style), ColorValue> Classes { get; init; }

        internal bool AnimatedIn(SKColorF background) => MayAnimate(Shown(Shaded(background)));

        internal static bool IsLottie(SKData data) {
            ReadOnlySpan<byte> bytes = data.AsSpan();
            ReadOnlySpan<byte> preamble = Encoding.UTF8.Preamble;
            return (bytes.StartsWith(preamble) ? bytes[preamble.Length..] : bytes).TrimStart(" \t\r\n"u8) is [(byte)'{', ..];
        }

        internal bool Shaded(SKColorF under) => Dark.IsSome && under.ToUnicolour().RelativeLuminance < s_crossover;
        internal SKData Shown(bool shaded) => shaded ? Dark.IfNone(Light) : Light;

        public bool Equals([NotNullWhen(true)] Art? other)
            => ReferenceEquals(this, other) || (other is not null && string.Equals(Key, other.Key, StringComparison.Ordinal) && Tinted == other.Tinted && Classes == other.Classes
                && Same(Light, other.Light) && Dark.Match(Some: one => other.Dark.Exists(shade => Same(one, shade)), None: () => other.Dark.IsNone));

        public override int GetHashCode() => HashCode.Combine(StringComparer.Ordinal.GetHashCode(Key), Dark.IsSome, Tinted, Classes.Count);

        private static bool MayAnimate(SKData data)
            => s_animated.GetValue(data, static held => new(() => IsLottie(held)
                || Try.lift(() => {
                    using Stream stream = held.AsStream();
                    using SvgAnimationController animation = new(SvgDocument.Open<SvgDocument>(stream), DateTimeOffset.UnixEpoch);
                    return animation.HasAnimations;
                }).Run().IfFail(alternative: false))).Value;

        private static bool Same(SKData one, SKData other) => ReferenceEquals(one, other) || one.AsSpan().SequenceEqual(other.AsSpan());
    }

    private static readonly Seq<string> s_kinds = ["svg", "json"];

    public static Fin<Icon> Embedded(Assembly assembly, string name) {
        Seq<(string Light, string Dark)> tried = s_kinds.Map(kind => (Light: $"icons/{name}.{kind}", Dark: $"icons/{name}.dark.{kind}"))
            .Add(($"{name}.svg", $"{name}_darkmode.svg")).Strict();
        return tried
            .Choose(resources => from light in Read(assembly, resources.Light)
                                 let dark = Read(assembly, resources.Dark)
                                 select (Icon)new Art(string.Join('/', [assembly.GetName().Name, resources.Light, .. dark.Map(_ => resources.Dark).ToSeq()]), light) {
                                     Dark = dark,
                                 })
            .Head
            .ToFin(Fault.Of(SkiaReason.Missing, tried.Map(static resources => resources.Light)));
    }

    private static Option<SKData> Read(Assembly assembly, string resource)
        => Optional(assembly.GetManifestResourceStream(resource)).Bind(static stream => stream.Using(static held => Optional(SKData.Create(held))));
}
