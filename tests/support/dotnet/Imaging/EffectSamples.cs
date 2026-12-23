using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Xunit;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectSamples {
    private static readonly EffectContext s_context = new(PixelExtent.Validated(320, 180).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);

    public static EffectContext Context(Option<OutputDepth> depth = default) => depth.IsNone ? s_context : s_context with { Depth = depth };

    public static Effect<T> Entry<T>(T? state = null, Option<EffectStage> stage = default, Option<string> preset = default) where T : class, IEffect<T>
        => Entry(Assert.Single(Templates<T>.Entries, entry => entry.Of.Preset == preset && (stage.IsNone || stage == Some(entry.Of.Stage))), state);

    public static Effect<T> Entry<T>(EffectKind<T> kind, T? state = null) where T : class, IEffect<T>
        => Entry(kind.First, state);

    private static Effect<T> Entry<T>(Effect<T> template, T? state) where T : class, IEffect<T>
        => template with { Id = Guid.NewGuid(), State = state ?? template.State };

    private static class Templates<T> where T : class, IEffect<T> {
        public static ImmutableArray<Effect<T>> Entries { get; } = [.. EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().Select(static kind => kind.First)];
    }
}
