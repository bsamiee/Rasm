using System.Text.Json;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Imaging.Tests.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EffectChainTests(Fixtures fixtures) {

    // --- [CATALOG]

    [Fact]
    public void RegisteredEffectsHaveUniquePersistentIdentitiesAndFormationIsTheOnlyToneStage() {
        Seq<EffectKind> kinds = EffectCatalog.Standard.Kinds;

        Assert.DoesNotContain(kinds, static kind => kind.Id == Guid.Empty);
        Assert.Equal(kinds, EffectCatalog.Validated(kinds).ThrowIfFail().Kinds);
        Assert.Equal(typeof(ImageFormation), Assert.Single(kinds.Filter(static kind => kind.Stage == EffectStage.Formation)).StateType);
    }

    [Fact]
    public void CatalogRepeatingAKindIdIsRefusedAndAValidCatalogHoldsItsInitialChain() {
        EffectKind formation = Assert.Single(EffectCatalog.Standard.Kinds.Filter(static kind => kind.Stage == EffectStage.Formation));

        Assert.Equal<object>(formation.Id, Expect.FailedReason(EffectCatalog.Validated(formation, formation), ImagingReason.Repeated).Subject);
        Assert.Equal(EffectCatalog.Standard.Kinds.Filter(static kind => kind.Initial).Map(static kind => kind.Id), EffectCatalog.Standard.Initial.Effects.Map(static effect => effect.Id));
    }

    [Fact]
    public void GuidesAreTheUnionOfEnabledRequirementsAndExcludeDisabledEffects() {
        EffectChain both = Chain(Entry(Denoise.Default), Entry(GeometryOutline.Default));
        EffectChain contourOnly = Chain(Entry(Denoise.Default, on: false), Entry(GeometryOutline.Default));

        Assert.Equal(4, both.Needs.Guides.Count);
        Assert.Equal(["albedo", "depth", "normal", "object-id"], both.Needs.Guides.Map(static role => role.Key).Order(StringComparer.Ordinal), StringComparer.Ordinal);
        Assert.Equal(3, contourOnly.Needs.Guides.Count);
        Assert.Equal(["depth", "normal", "object-id"], contourOnly.Needs.Guides.Map(static role => role.Key).Order(StringComparer.Ordinal), StringComparer.Ordinal);
    }

    // --- [GRAPH]

    [Fact]
    public void GraphSortsStagesStablyAndCarriesMixedExposureIntoFormation() {
        EffectChain chain = Chain(
            Entry(OutputDither.Default),
            Entry(new SceneExposure(2f), mix: 0.75f),
            Entry(new ImageFormation(new ToneMapping.Reinhard(), DisplayDevice.DisplayP3)),
            Entry(new SceneExposure(2f), mix: 0.25f));
        PixelPass input = new PixelPass.Frame();

        EffectGraph graph = chain.Graph(input, Context(Some(OutputDepth.UInt10)) with { Exposure = -1d }, EffectFiles.Create()).Run();

        Assert.Equal<EffectStage>([EffectStage.SceneLight, EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display], graph.Steps.Map(static step => step.Effect.Kind.Stage));
        Assert.Equal<float>([0.75f, 0.25f, 1f, 1f], graph.Steps.Map(static step => step.Effect.Mix));
        Assert.Same(input, graph.Steps[0].Input);
        Assert.Same(graph.Steps[0].Mixed, graph.Steps[1].Input);
        Assert.Same(graph.Steps[1].Mixed, graph.Steps[2].Input);
        Assert.Same(graph.Steps[2].Mixed, graph.Steps[3].Input);
        Assert.Same(graph.Steps[3].Mixed, graph.Root);
        Assert.Equal(double.Log2(1.625d), graph.Steps[0].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Steps[2].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Context.Exposure, 10);
        Assert.Equal(Gamut.DisplayP3, graph.Context.Working);
        Assert.Equal<Transfer>(Transfer.Gamma.Srgb, graph.Context.Signal);
        QuantizationScheme.Uniform dither = Assert.IsType<QuantizationScheme.Uniform>(Assert.IsType<PixelPass.Quantized>(graph.Root).Scheme);
        Assert.Equal(1023f, dither.Levels.MaxCode);
    }

    [Fact]
    public void DisabledUnknownKindsDoNotRunButEnabledUnknownKindsNameTheirRefusal() {
        Guid missing = Guid.NewGuid();
        PixelPass input = new PixelPass.Frame();
        EffectChain disabled = Stored(missing, on: false);
        EffectChain enabled = Stored(missing, on: true);

        EffectGraph untouched = disabled.Graph(input, Context(), EffectFiles.Create()).Run();
        Fin<EffectGraph> rejected = enabled.Graph(input, Context(), EffectFiles.Create()).RunSafe();

        Assert.Equal(missing, Assert.Single(disabled.Unread).Entry.GetProperty("Kind").GetGuid());
        Assert.Empty(untouched.Steps);
        Assert.Same(input, untouched.Root);
        Assert.Equal<object>(missing, Expect.FailedReason(rejected, ImagingReason.Missing).Subject);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void DitherRequiresBothFormationAndIntegerDepth(bool formed, bool integerDepth) {
        EffectChain chain = Chain(Entry(new ImageFormation(new ToneMapping.Reinhard(), DisplayDevice.Srgb), on: formed), Entry(OutputDither.Default));
        PixelPass input = new PixelPass.Frame();

        EffectGraph graph = chain.Graph(input, Context(Some(integerDepth ? OutputDepth.UInt8 : OutputDepth.Float16)), EffectFiles.Create()).Run();

        Assert.DoesNotContain(graph.Steps, static step => step.Effect.Kind.Stage == EffectStage.Display);
        Assert.Equal(formed, graph.Context.Formed);
        Assert.Equal(formed ? 1 : 0, graph.Steps.Count);
    }

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(3f, 0f)]
    public void ZeroStopsOrZeroMixLeaveBothThePixelsAndExposureUnchanged(float stops, float mix) {
        EffectChain chain = Chain(Entry(new SceneExposure(stops), mix: mix));
        PixelPass input = new PixelPass.Frame();

        EffectGraph graph = chain.Graph(input, Context() with { Exposure = -2.5d }, EffectFiles.Create()).Run();

        Assert.Empty(graph.Steps);
        Assert.Same(input, graph.Root);
        Assert.Equal(-2.5d, graph.Context.Exposure);
    }

    // --- [FILES]

    [Fact]
    public async Task GraphCachesLutByTimestampAndEvictsUnrequestedPaths() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string file = Path.Combine(folder.FullName, "curve.spi1d");
        DateTime first = new(2025, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        EffectChain loaded = Chain(Entry(ColorLut.Default with { Lut = Some(file) }));
        EffectFiles files = EffectFiles.Create();
        PixelPass input = new PixelPass.Frame();
        EffectContext context = Context();

        WriteCurve(file, "0.125 0.25 0.5", first);
        Assert.Equal([0.125f, 0.25f, 0.5f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), file));
        WriteCurve(file, "0.25 0.5 0.75", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), file));
        WriteCurve(file, "0.5 0.125 0.25", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), file));

        Assert.True((await EffectChain.Empty.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken)).Context.Luts.IsEmpty);
        Assert.Equal([0.5f, 0.125f, 0.25f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), file));
    }

    private static Seq<float> ReadCurve(EffectGraph graph, string path)
        => toSeq(Assert.IsType<ColorTransform.ChannelCurve>(Assert.Single(graph.Context.Luts[path].Steps)).Table.Data.ToArray());

    private static void WriteCurve(string path, string first, DateTime written) {
        File.WriteAllText(path, $"Version 1\nFrom 0 1\nLength 2\nComponents 3\n{{\n{first}\n1 1 1\n}}\n");
        File.SetLastWriteTimeUtc(path, written);
    }

    // --- [CLOCKS]

    [Theory]
    [InlineData(999_999L)]
    [InlineData(8_000_000_001L)]
    [InlineData(0L)]
    [InlineData(-1L)]
    public void HoldOutsideOneMillisecondThroughEightSecondsIsRejected(long nanoseconds) {
        Assert.False(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(nanoseconds), out _, out Fault<ImagingReason>? error));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(error).Reason);
    }

    [Theory]
    [InlineData(1_000_000L)]
    [InlineData(8_000_000_000L)]
    public void InclusiveHoldLimitsAreAccepted(long nanoseconds)
        => Assert.Equal(NodaTime.Duration.FromNanoseconds(nanoseconds), Hold.Create(NodaTime.Duration.FromNanoseconds(nanoseconds)).Held(NodaTime.Duration.FromNanoseconds(nanoseconds)));

    [Theory]
    [InlineData(-201L, 4294967293u, -300L)]
    [InlineData(-200L, 4294967294u, -200L)]
    [InlineData(-1L, 4294967295u, -100L)]
    [InlineData(0L, 0u, 0L)]
    [InlineData(99L, 0u, 0L)]
    [InlineData(100L, 1u, 100L)]
    [InlineData(201L, 2u, 200L)]
    public void HoldUsesFloorRatherThanTruncationBeforeTheClockOrigin(long milliseconds, uint shot, long floor) {
        Hold hold = Hold.Create(NodaTime.Duration.FromMilliseconds(100));
        NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(milliseconds);

        Assert.Equal(shot, hold.Period(time));
        Assert.Equal(NodaTime.Duration.FromMilliseconds(floor), hold.Held(time));
    }

    [Fact]
    public void HeldTimeAlwaysBracketsTheInputWithinOnePeriod()
        => Gen.Int[1, 8_000].Select(Gen.Int[-20_000, 20_000]).Sample(static sample => {
            NodaTime.Duration interval = NodaTime.Duration.FromMilliseconds(sample.Item1);
            NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(sample.Item2);
            Hold hold = Hold.Create(interval);
            NodaTime.Duration held = hold.Held(time);

            Assert.True(held <= time && time < held + interval);
            Assert.Equal(held, hold.Held(held));
            Assert.Equal(held + interval, hold.Held(time + interval));
        });

    [Theory]
    [InlineData(5d, 2f, 3d, 11d)]
    [InlineData(16383d, 2f, 2d, 3d)]
    [InlineData(16384d, 0f, 600d, 0d)]
    [InlineData(-16385d, 1f, 0d, -1d)]
    [InlineData(7d, -2f, 5d, -3d)]
    public void ClockScalesSceneTimeBeforeWrappingAt16384Seconds(double clock, float pace, double scene, double expected)
        => Assert.Equal(NodaTime.Duration.FromSeconds(expected), new EffectClock(NodaTime.Duration.FromSeconds(clock), pace).At(Context() with { Time = Some(NodaTime.Duration.FromSeconds(scene)) }));

    [Fact]
    public void MissingSceneTimeUsesOnlyTheClockOffset()
        => Assert.Equal(NodaTime.Duration.FromSeconds(7.5d), new EffectClock(NodaTime.Duration.FromSeconds(7.5d), 23f).At(Context()));

    // --- [ARRANGEMENT]

    internal static EffectContext Context(Option<OutputDepth> depth = default)
        => new(PixelExtent.Validated(320, 180).ThrowIfFail(), Gamut.StandardRgb, DisplayDevice.Srgb) { Depth = depth, Samples = 4 };

    internal static Effect Entry<T>(T state, float mix = 1f, bool on = true) where T : class, IEffect<T>
        => toSeq(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>()).Head
            .Map(Effect (kind) => new Effect<T>(Guid.NewGuid(), kind, state) { On = on, Mix = mix })
            .IfNone(static () => throw new InvalidOperationException($"{typeof(T).Name} has no kind in the standard catalog"));

    internal static EffectChain Chain(params Seq<Effect> effects) => EffectChain.Validated(effects).ThrowIfFail();

    private static EffectChain Stored(Guid kind, bool on)
        => Assert.IsType<EffectChain>(JsonSerializer.SerializeToElement(new[] { new { Id = Guid.NewGuid(), Kind = kind, On = on, Mix = 1f, State = new { } } })
            .Deserialize(EffectCatalog.Standard.Info));
}
