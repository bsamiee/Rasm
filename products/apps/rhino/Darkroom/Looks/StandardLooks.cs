using Rasm.Data;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;

namespace Darkroom.Looks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StandardLooks {
    public static Seq<Look> All { get; } = [
        .. Named<NoiseTexture>([
            (nameof(NoiseTexture.TurbulentNoise), NoiseTexture.TurbulentNoise), (nameof(NoiseTexture.BlockNoise), NoiseTexture.BlockNoise),
            (nameof(NoiseTexture.Diamonds), NoiseTexture.Diamonds), (nameof(NoiseTexture.VoronoiNoise), NoiseTexture.VoronoiNoise),
            (nameof(NoiseTexture.Sparkle), NoiseTexture.Sparkle), (nameof(NoiseTexture.VoronoiCells), NoiseTexture.VoronoiCells),
            (nameof(NoiseTexture.Waves), NoiseTexture.Waves), (nameof(NoiseTexture.LightLeak), NoiseTexture.LightLeak),
            (nameof(NoiseTexture.Flow), NoiseTexture.Flow), (nameof(NoiseTexture.Vortex), NoiseTexture.Vortex), (nameof(NoiseTexture.Fire), NoiseTexture.Fire),
            (nameof(NoiseTexture.Smoke), NoiseTexture.Smoke), (nameof(NoiseTexture.Mist), NoiseTexture.Mist),
        ]),
        .. Named<ParticleField>([
            (nameof(ParticleField.Rain), ParticleField.Rain), (nameof(ParticleField.Snow), ParticleField.Snow), (nameof(ParticleField.Sparks), ParticleField.Sparks),
            (nameof(ParticleField.CellRain), ParticleField.CellRain), (nameof(ParticleField.Starfield), ParticleField.Starfield),
        ]),
        .. Named<Fog>([(nameof(Fog.Haze), Fog.Haze)]),
        .. Named<LensFlare>([
            (nameof(LensFlare.TriangleLens), LensFlare.TriangleLens), (nameof(LensFlare.RingLens), LensFlare.RingLens),
            (nameof(LensFlare.HexLens), LensFlare.HexLens), (nameof(LensFlare.RoundLens), LensFlare.RoundLens),
        ]),
        .. Named<CrtDisplay>([(nameof(CrtDisplay.CathodeRayTube), CrtDisplay.CathodeRayTube), (nameof(CrtDisplay.Scanlines), CrtDisplay.Scanlines)]),
        .. Named<AnalogVideo>([(nameof(AnalogVideo.ChromaBlur), AnalogVideo.ChromaBlur)]),
        .. Named<CodecDamage>([(nameof(CodecDamage.Jpeg), CodecDamage.Jpeg)]),
        .. Named<Glitch>([(nameof(Glitch.Corruption), Glitch.Corruption), (nameof(Glitch.BlockGlitch), Glitch.BlockGlitch)]),
        .. Named<GlyphCells>([
            (nameof(GlyphCells.Binary), GlyphCells.Binary), (nameof(GlyphCells.Numbers), GlyphCells.Numbers), (nameof(GlyphCells.Arithmetic), GlyphCells.Arithmetic),
            (nameof(GlyphCells.Latin), GlyphCells.Latin), (nameof(GlyphCells.Mixed), GlyphCells.Mixed),
        ]),
        .. Named<Letterbox>([(nameof(Letterbox.FilmGate), Letterbox.FilmGate)]),
        .. Named(StandardObserver.Illuminants.Map(static illuminant => (illuminant.Name, WhiteBalance.Of(illuminant)))),
        .. Named(ImageFormation.Looks),
    ];

    private static Seq<Look> Named<T>(Seq<(string Name, T State)> states) where T : class, IEffect<T>
        => toSeq(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>()).Head.ToSeq().Bind(kind => states.Map(Look (state) => new Look.Single(
            ContentKeys.Of(nameof(StandardLooks), hash => hash.Id(kind.Id).Text(state.Name)).Id, state.Name, LookPlace.Included, new Effect<T>(kind.Id, kind, state.State))));
}
