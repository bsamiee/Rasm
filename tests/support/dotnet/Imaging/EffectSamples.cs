using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Testing;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EffectSamples {
    private static readonly EffectContext s_context = new(PixelExtent.Validated(320, 180).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb);

    public static EffectContext Context(Option<OutputDepth> depth = default) => depth.IsNone ? s_context : s_context with { Depth = depth };

    public static Effect<T> Entry<T>(T? state = null, Option<EffectStage> stage = default, Option<string> preset = default) where T : class, IEffect<T>
        => Entry(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>().First(kind => (preset.IsNone || kind.Preset == preset) && (stage.IsNone || stage == Some(kind.Stage))), state);

    public static Effect<T> Entry<T>(EffectKind<T> kind, T? state = null) where T : class, IEffect<T>
        => kind.First with { Id = Guid.NewGuid(), State = state ?? kind.First.State };

    public static EffectChain Chain(params Seq<IEffect> states)
        => EffectCatalog.Standard.Chain(states).ThrowIfFail();
}
