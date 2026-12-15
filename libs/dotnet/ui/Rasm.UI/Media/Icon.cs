using System.Diagnostics.CodeAnalysis;
using System.Reflection;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.UI.Media;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Icon {

    // --- [RESOURCES]

    private static readonly Seq<string> s_kinds = ["svg", "json"];

    public static Fin<Icon> Embedded(Assembly assembly, string name)
        => s_kinds.Map(kind => (Light: $"icons/{name}.{kind}", Dark: $"icons/{name}.dark.{kind}"))
            .Choose(resources => Read(assembly, resources.Light).Map(light => (Resources: resources, Light: light)))
            .Head
            .ToFin(Fault.Of(UIReason.Missing, s_kinds.Map(kind => $"icons/{name}.{kind}")))
            .Map(found => Made(assembly, found.Resources, found.Light, Read(assembly, found.Resources.Dark)));

    private static Icon Made(Assembly assembly, (string Light, string Dark) resources, SKData light, Option<SKData> dark)
        => new Art(string.Join('/', [assembly.GetName().Name, resources.Light, .. dark.Map(_ => resources.Dark).ToSeq()]), light) { Dark = dark };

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
