using System.Numerics;
using Darkroom.Catalog;
using Darkroom.Chain;
using MathNet.Numerics.Integration;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Quantization;
using Rasm.Rhino.Persistence;
using Rhino.Render.PostEffects;
using UnitsNet;
using Xunit;

namespace Darkroom.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ChainStateTests {
    // --- [CATALOG]

    [Fact]
    public void RegisteredEffectsHaveUniquePersistentIdentitiesAndFormationIsTheOnlyToneStage() {
        Seq<EffectKind> kinds = EffectKinds.Ordered;

        Assert.DoesNotContain(kinds, static kind => kind.Id == Guid.Empty);
        Assert.Equal(kinds.Count, kinds.Map(static kind => kind.Id).Distinct().Count);
        Assert.Equal(nameof(ImageFormation), Assert.Single(kinds.Filter(static kind => kind.Stage is PostEffectType.ToneMapping)).Name);
        Assert.Equal<EffectKind>(kinds.OrderBy(static kind => kind.Stage), kinds);
        Assert.Equal<Guid>([EffectKinds.s_imageFormation.Id, Kind(nameof(OutputDither), PostEffectType.Late).Id], ChainState.Default.Entries.Map(static entry => entry.Kind));
        Assert.All(ChainState.Default.Entries, static entry => Assert.Equal((true, 1f), (entry.On, entry.Mix)));
    }

    [Fact]
    public void GraphSortsStagesStablyAndCarriesMixedExposureIntoFormation() {
        EffectKind exposure = Kind(nameof(SceneExposure));
        ChainState state = new([
            new(Kind(nameof(OutputDither), PostEffectType.Late).Id, On: true, 1f),
            new(exposure.Id, On: true, 0.75f),
            new(EffectKinds.s_imageFormation.Id, On: true, 1f),
            new(exposure.Id, On: true, 0.25f),
        ], ValueSet.Of([
            ValueSet.Fields(EntryKey.TypeOwner(exposure.Id), new SceneExposure(2f)),
            ValueSet.Fields(EntryKey.TypeOwner(EffectKinds.s_imageFormation.Id), new ImageFormation(new ToneMapping.Reinhard(), Display.DisplayP3)),
        ]));
        PixelPass input = new PixelPass.Frame();

        ChainGraph graph = state.Graph(input, Context(Some(OutputDepth.UInt10)) with { Exposure = -1d }).Run();

        Assert.Equal<PostEffectType>([PostEffectType.Early, PostEffectType.Early, PostEffectType.ToneMapping, PostEffectType.Late], graph.Steps.Map(static step => step.Stage));
        Assert.Equal<float>([0.75f, 0.25f, 1f, 1f], graph.Steps.Map(static step => step.Mix));
        Assert.Same(input, graph.Steps[0].Input);
        Assert.Same(graph.Steps[0].Mixed, graph.Steps[1].Input);
        Assert.Same(graph.Steps[1].Mixed, graph.Steps[2].Input);
        Assert.Same(graph.Steps[2].Mixed, graph.Steps[3].Input);
        Assert.Same(graph.Steps[3].Mixed, graph.Root);
        Assert.Equal(double.Log2(1.625d), graph.Steps[0].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Steps[2].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Context.Exposure, 10);
        Assert.Equal(Gamut.DisplayP3, graph.Context.Working);
        Assert.Equal(Transfer.Gamma.Srgb, graph.Context.Signal);
        QuantizationScheme.Uniform dither = Assert.IsType<QuantizationScheme.Uniform>(Assert.IsType<PixelPass.Quantized>(graph.Root).Scheme);
        Assert.Equal(1023f, dither.Levels.MaxCode);
    }

    [Fact]
    public void DisabledUnknownKindsDoNotRunButEnabledUnknownKindsNameTheirRefusal() {
        Guid missing = Guid.NewGuid();
        PixelPass input = new PixelPass.Frame();
        ChainState disabled = new([new(missing, On: false, 1f)], ValueSet.Empty);
        ChainState enabled = disabled with { Entries = [new(missing, On: true, 1f)] };

        ChainGraph untouched = disabled.Graph(input, Context(None)).Run();
        Fin<ChainGraph> rejected = enabled.Graph(input, Context(None)).RunSafe();

        Assert.Empty(untouched.Steps);
        Assert.Same(input, untouched.Root);
        Fault<DarkroomReason> fault = Assert.IsType<Fault<DarkroomReason>>(Assert.IsType<Fin<ChainGraph>.Fail>(rejected).Error);
        Assert.Equal(Some(DarkroomReason.Unlisted), fault.Reason);
        Assert.Equal(missing, fault.Subject);
    }

    [Fact]
    public void GuidesAreTheUnionOfEnabledRequirementsAndExcludeDisabledEffects() {
        EffectKind denoise = Kind(nameof(Denoise));
        EffectKind outline = Kind(nameof(GeometryOutline), PostEffectType.Late);
        ChainState both = new([new(denoise.Id, On: true, 1f), new(outline.Id, On: true, 1f)], ValueSet.Empty);
        ChainState contourOnly = both with { Entries = [new(denoise.Id, On: false, 1f), new(outline.Id, On: true, 1f)] };

        Assert.Equal(4, both.Needs.Count);
        Assert.Equal(["albedo", "depth", "normal", "object-id"], both.Needs.Map(static role => role.Key).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Equal(3, contourOnly.Needs.Count);
        Assert.Equal(["depth", "normal", "object-id"], contourOnly.Needs.Map(static role => role.Key).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void DitherRequiresBothFormationAndIntegerDepth(bool formed, bool integerDepth) {
        ChainState state = new([new(EffectKinds.s_imageFormation.Id, formed, 1f), new(Kind(nameof(OutputDither), PostEffectType.Late).Id, On: true, 1f)],
            ValueSet.Fields(EntryKey.TypeOwner(EffectKinds.s_imageFormation.Id), new ImageFormation(new ToneMapping.Reinhard(), Display.Srgb)));
        PixelPass input = new PixelPass.Frame();

        ChainGraph graph = state.Graph(input, Context(Some(integerDepth ? OutputDepth.UInt8 : OutputDepth.Float16))).Run();

        Assert.DoesNotContain(graph.Steps, static step => step.Stage is PostEffectType.Late);
        Assert.Equal(formed, graph.Context.Formed);
        Assert.Equal(formed ? 1 : 0, graph.Steps.Count);
    }

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(3f, 0f)]
    public void ZeroStopsOrZeroMixLeaveBothThePixelsAndExposureUnchanged(float stops, float mix) {
        EffectKind exposure = Kind(nameof(SceneExposure));
        ChainState state = new([new(exposure.Id, On: true, mix)], ValueSet.Fields(EntryKey.TypeOwner(exposure.Id), new SceneExposure(stops)));
        PixelPass input = new PixelPass.Frame();

        ChainGraph graph = state.Graph(input, Context(None) with { Exposure = -2.5d }).Run();

        Assert.Empty(graph.Steps);
        Assert.Same(input, graph.Root);
        Assert.Equal(-2.5d, graph.Context.Exposure);
    }

    // --- [STORED_STATES]

    [Theory]
    [InlineData("0", DenoiseQuality.High)]
    [InlineData("\"Default\"", DenoiseQuality.High)]
    [InlineData("4", DenoiseQuality.Fast)]
    [InlineData("5", DenoiseQuality.Balanced)]
    [InlineData("6", DenoiseQuality.High)]
    [InlineData("\"Fast\"", DenoiseQuality.Fast)]
    [InlineData("\"Balanced\"", DenoiseQuality.Balanced)]
    public void LegacyQualityMapsToItsSemanticSuccessorWithoutResettingOtherFields(string stored, DenoiseQuality expected) {
        ValueSet values = ValueSet.Read($$$"""{"effect":{"Quality":{{{stored}}},"Prefilter":"off"}}""").ThrowIfFail();

        Denoise migrated = values.State("effect", Denoise.Default).ThrowIfFail();

        Assert.Equal(Denoise.Default with { Quality = expected, Prefilter = GuidePrefilter.Off }, migrated);
    }

    [Theory]
    [InlineData("simplex", "Menlo-Regular")]
    [InlineData("plain", "Menlo-Regular")]
    [InlineData("duplex", "Menlo-Regular")]
    [InlineData("complex", "TimesNewRomanPSMT")]
    [InlineData("triplex", "TimesNewRomanPSMT")]
    [InlineData("complex-small", "TimesNewRomanPSMT")]
    [InlineData("script-simplex", "SnellRoundhand")]
    [InlineData("script-complex", "Zapfino")]
    [InlineData("Courier", "Courier")]
    public void LegacyHersheyFontsMigrateToTheDocumentedTypeface(string stored, string expected) {
        ValueSet values = ValueSet.Read($$$"""{"effect":{"Font":"{{{stored}}}","Characters":" 0123"}}""").ThrowIfFail();

        GlyphCells migrated = values.State("effect", GlyphCells.Default).ThrowIfFail();

        Assert.Equal(expected, migrated.Font.Key);
        Assert.Equal(" 0123", migrated.Characters);
    }

    [Fact]
    public void RemovedMeterDoesNotObscureExposureAndLegacyBayerRetainsItsAmount() {
        ValueSet values = ValueSet.Read("""
            {"exposure":{"Stops":-1.75,"Meter":{"$type":"obsolete"}},"finish":{"Method":"bayer","Amount":0.375}}
            """).ThrowIfFail();

        Assert.Equal(new SceneExposure(-1.75f), values.State("exposure", SceneExposure.Default).ThrowIfFail());
        Assert.Equal(new OutputDither(Dither.Bayer8, 0.375f), values.State("finish", OutputDither.Default).ThrowIfFail());
    }

    [Fact]
    public void FormerlyFlatNoiseVariantsRecallEveryParameterUnderTheirNewWrapper() {
        Seq<NoiseBasis> choices = [
            new NoiseBasis.Perlin(PerlinNoise.Create(NoiseDimensions.Two, Octaves.Create(3f, 0.4f, 2.5f), 0.3f, Fractal.HybridMultifractal, 0.2f, 0.8f)),
            new NoiseBasis.Voronoi(VoronoiNoise.Create(NoiseDimensions.Two, Octaves.Create(4f, 0.7f, 1.9f), VoronoiFeature.F2, 1.5f, 0.4f, 0.2f)),
            new NoiseBasis.Wave(WaveNoise.Create(NoiseDimensions.Three, Octaves.Create(3f, 0.6f, 2.4f), 0.7f, WaveType.Rings, WaveProfile.Saw, Angle.FromRadians(0.5d), 1.7f)),
            new NoiseBasis.Gabor(GaborNoise.Create(NoiseDimensions.Two, 2.5f, 0.3f, Angle.FromRadians(0.4d))),
        ];

        Assert.All(choices, static choice => {
            ValueSet current = ValueSet.Fields("effect", choice, ["Basis"]);
            ValueSet legacy = new(toHashMap(toSeq(current.Entries.AsIterable()).Map(static entry => (
                entry.Key.Path[1] is "Noise" ? entry.Key with { Path = entry.Key.Path.Take(1) + entry.Key.Path.Skip(2) } : entry.Key, entry.Value))));

            NoiseBasis restored = legacy.State<NoiseBasis>("effect", NoiseBasis.White.Default, ["Basis"]).ThrowIfFail();

            Assert.Equal(choice, restored);
        });
    }

    [Fact]
    public void CurrentWrappedParameterTakesPrecedenceOverLegacyFlatParameter() {
        ValueSet values = ValueSet.Read("""
            {"effect":{"Basis":{"$type":"Perlin","Distortion":0.125,"Noise":{"Distortion":0.75}}}}
            """).ThrowIfFail();

        NoiseBasis.Perlin restored = Assert.IsType<NoiseBasis.Perlin>(values.State<NoiseBasis>("effect", NoiseBasis.Perlin.Default, ["Basis"]).ThrowIfFail());

        Assert.Equal(0.75f, restored.Noise.Distortion);
        Assert.Equal(NoiseBasis.Perlin.Default.Noise.Octaves, restored.Noise.Octaves);
    }

    // --- [FILES]

    [Fact]
    public void GraphCachesLutByTimestampAndEvictsUnrequestedPaths() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            string file = Path.Combine(folder.FullName, "curve.spi1d");
            DateTime first = new(2025, 1, 2, 3, 4, 5, DateTimeKind.Utc);
            EffectKind lut = Kind(nameof(ColorLut));
            ChainState loaded = new([new(lut.Id, On: true, 1f)], ValueSet.Fields(EntryKey.TypeOwner(lut.Id), ColorLut.Default with { Lut = Some(file) }));
            ChainState empty = loaded with { Entries = [] };
            PixelPass input = new PixelPass.Frame();
            PassContext context = Context(None);

            WriteCurve(file, "0.125 0.25 0.5", first);
            Assert.Equal<float>([0.125f, 0.25f, 0.5f, 1f, 1f, 1f], ReadCurve(loaded.Graph(input, context).Run(), file));
            WriteCurve(file, "0.25 0.5 0.75", first.AddMinutes(1));
            Assert.Equal<float>([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(loaded.Graph(input, context).Run(), file));
            WriteCurve(file, "0.5 0.125 0.25", first.AddMinutes(1));
            Assert.Equal<float>([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(loaded.Graph(input, context).Run(), file));

            Assert.True(empty.Graph(input, context).Run().Context.Luts.IsEmpty);
            Assert.Equal<float>([0.5f, 0.125f, 0.25f, 1f, 1f, 1f], ReadCurve(loaded.Graph(input, context).Run(), file));
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void AZeroDisplacementDoesNotReadItsImageButAnActiveDisplacementReportsTheMissingFile() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            string file = Path.Combine(folder.FullName, "missing.png");
            EffectKind displacement = Kind(nameof(MapDisplacement));
            string owner = EntryKey.TypeOwner(displacement.Id);
            MapDisplacement still = MapDisplacement.Default with { Source = Some(file) };
            ChainState state = new([new(displacement.Id, On: true, 1f)], ValueSet.Fields(owner, still));
            ChainState active = state with { Values = ValueSet.Fields(owner, still with { Amount = new Vector2(0.1f, -0.2f) }) };
            PixelPass input = new PixelPass.Frame();

            ChainGraph inactive = state.Graph(input, Context(None)).Run();
            Assert.Empty(inactive.Steps);
            Assert.Same(input, inactive.Root);
            Assert.True(inactive.Context.Images.IsEmpty);

            Fin<ChainGraph> missing = active.Graph(input, Context(None)).RunSafe();
            Fault<ImagingReason> error = Assert.IsType<Fault<ImagingReason>>(Assert.IsType<Fin<ChainGraph>.Fail>(missing).Error);
            Assert.Equal(Some(ImagingReason.Unreadable), error.Reason);
            Assert.Equal(file, error.Subject);
        } finally {
            folder.Delete(recursive: true);
        }
    }

    private static float[] ReadCurve(ChainGraph graph, string path) => Assert.IsType<ColorTransform.ChannelCurve>(Assert.Single(graph.Context.Luts[path].Steps)).Table.Data.ToArray();

    private static void WriteCurve(string path, string first, DateTime written) {
        File.WriteAllText(path, $"Version 1\nFrom 0 1\nLength 2\nComponents 3\n{{\n{first}\n1 1 1\n}}\n");
        File.SetLastWriteTimeUtc(path, written);
    }

    // --- [ARRANGEMENT]

    private static EffectKind Kind(string name, PostEffectType stage = PostEffectType.Early) => Assert.Single(EffectKinds.Ordered.Filter(kind => string.Equals(kind.Name, name, StringComparison.Ordinal) && kind.Stage == stage));

    private static PassContext Context(Option<OutputDepth> depth) => ChainScene.Empty.Context(PixelExtent.Validated(320, 180).ThrowIfFail(), [], depth, new GaussLegendreRule(-1d, 1d, 4));
}
