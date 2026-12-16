using System.Text.Json;
using CsCheck;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Testing;
using Rasm.UI.Editing;
using Rasm.UI.Styling;
using Xunit;

[assembly: AssemblyFixture(typeof(Fixtures))]

namespace Rasm.Imaging.Tests.Effects;


public sealed class EffectChainTests(Fixtures fixtures) {

    [Fact]
    public void RepeatedIdentifiersCannotSilentlyApplyTheSameCorrectionTwice() {
        Effect first = Entry(new SceneExposure(1f));
        Effect last = Entry(new SceneExposure(-1f));
        JsonElement rows = JsonSerializer.SerializeToElement(new[] {
            new { first.Id, Kind = first.Kind.Id, State = new { Stops = 1f } },
            new { first.Id, Kind = first.Kind.Id, State = new { Stops = 3f } },
            new { last.Id, Kind = last.Kind.Id, State = new { Stops = -1f } },
        });

        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        StoredEffect conflict = Assert.Single(loaded.Unread);
        Assert.Equal(Some(ImagingReason.Repeated), conflict.Reason.Single<Fault<ImagingReason>>().Reason);
        Assert.True(JsonElement.DeepEquals(rows[1], JsonSerializer.SerializeToElement(loaded, EffectCatalog.Standard.Info)[1]));
        EffectChain repaired = loaded.Applied(new EffectEdit.Remove(conflict.Id)).ThrowIfFail();
        Assert.Equal<Guid>([first.Id, last.Id], repaired.Effects.Map(static effect => effect.Id));
        Assert.Equal(0d, repaired.Graph(new PixelPass.Frame(), Context(), EffectFiles.Create()).Run().Context.Exposure, 10);
    }

    [Fact]
    public void AnUnreadEntryKeepsItsPayloadBetweenEditedNeighboursAfterReopening() {
        Effect start = Entry(new SceneExposure(1f));
        Effect end = Entry(new SceneExposure(2f));
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { start.Id, Kind = start.Kind.Id, State = new { Stops = 1f } },
            new { Kind = Guid.NewGuid(), On = false, State = new { Weights = new[] { 1, 5, 9 } }, Vendor = "unknown" },
            new { end.Id, Kind = end.Kind.Id, State = new { Stops = 2f } },
        });
        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        EffectChain changed = loaded.Applied(new EffectEdit.Replace(Entry(new SceneExposure(-2f)) with { Id = end.Id })).ThrowIfFail();
        JsonElement saved = JsonSerializer.SerializeToElement(changed, EffectCatalog.Standard.Info);
        EffectChain reopened = Assert.IsType<EffectChain>(saved.Deserialize(EffectCatalog.Standard.Info));

        Assert.True(JsonElement.DeepEquals(rows[1], saved[1]));
        Assert.Equal(-1d, reopened.Graph(new PixelPass.Frame(), Context(), EffectFiles.Create()).Run().Context.Exposure, 10);
    }

    [Fact]
    public void ASequenceOfMovesUsesEachNewPositionInTheShortenedStack()
        => Gen.Int[0, 5].Select(Gen.Int[0, 5]).Array[1, 24].Sample(static moves => {
            Seq<Effect> initial = toSeq(Enumerable.Range(1, 6).Select(static stop => Entry(new SceneExposure(stop)))).Strict();
            Seq<Guid> ids = initial.Map(static effect => effect.Id);
            Seq<EffectEdit> edits = toSeq(moves).Map(EffectEdit (move) => new EffectEdit.Move(ids[move.Item1], move.Item2));
            ImmutableList<Guid> expected = moves.Aggregate(ids.ToImmutableList(), (order, move) => order.Remove(ids[move.Item1]).Insert(move.Item2, ids[move.Item1]));

            Assert.Equal<Guid>(expected, Chain(initial).Applied(edits).ThrowIfFail().Effects.Map(static effect => effect.Id));
        });

    [Fact]
    public void AStageBoundaryIsDistinctFromAnIndexOutsideTheStack() {
        Effect grade = Entry(new SceneExposure(1f));
        EffectChain chain = Chain(grade, Entry(ImageFormation.Default), Entry(OutputDither.Default));
        Expect.FailedReason(chain.Applied(new EffectEdit.Move(grade.Id, 1)), ImagingReason.StageBorder);
        Expect.FailedReason(chain.Applied(new EffectEdit.Move(grade.Id, 3)), ImagingReason.Range);
    }

    [Fact]
    public void CuttingBeforeFormationDropsLaterInputsAndKeepsEachNestedOwnerOnce() {
        Guid objectId = Guid.NewGuid();
        Guid material = Guid.NewGuid();
        Coverage region = new(new CoverageSource.Objects([objectId]), new CoverageSource.Materials([material]));
        Effect blur = Entry<Defocus>(new Defocus.Uniform {
            Radius = new Varying<ShortSideLength>(ShortSideLength.Create(0.02f)) { Follows = Some(region) },
        }) with { Where = new CoverageSource.Objects([objectId]) };
        EffectChain scene = Chain(Entry(GeometryOutline.Default), blur, Entry(Denoise.Default, on: false), Entry(ImageFormation.Default)).Through(EffectStage.SceneLight);

        Assert.Equal(blur.Id, Assert.Single(scene.Effects.Filter(static effect => effect.Runs)).Id);
        Assert.Equal(new[] { objectId, material }.Order(), scene.Needs.Owners.Order());
        Assert.Equal<string>([GuideRole.MaterialId.Key, GuideRole.ObjectId.Key], scene.Needs.Guides.Map(static role => role.Key).Order(StringComparer.Ordinal));
    }

    [Fact]
    public void SpatialAndBlendedGradesAreReportedInBakeOrder() {
        Effect local = Entry(new SceneExposure(3f)) with { Where = Coverage.Highlights };
        Effect screened = Entry(new SceneExposure(1f)) with { Blend = BlendingMode.Screen };
        EffectGraph graph = Chain(Entry(new SceneExposure(-2f)), local, screened, Entry(GeometryOutline.Default, on: false))
            .Graph(new PixelPass.Frame(), Context(), EffectFiles.Create()).Run();
        Assert.Equal<Guid>([local.Id, screened.Id], graph.Omitted.Map(static effect => effect.Id));
        Assert.Single(graph.Colors);
    }

    [Fact]
    public void AnimatedExposureUsesSceneTimeBeforeMixingInLight()
        => Gen.Int[0, 64].Select(Gen.Int[1, 7]).Sample(static sample => {
            MotionCurve.Keys curve = new([
                new MotionKey(NodaTime.Duration.FromSeconds(2), 2d, Easing.Linear),
                new MotionKey(NodaTime.Duration.Zero, -2d, Easing.EaseIn),
            ]);
            Effect change = Entry(new SceneExposure(4f), sample.Item2 / 8f) with {
                Motions = [new Motion(Assert.Single(Motion.Settings(SceneExposure.Default)).Setting, curve)],
            };
            EffectContext context = Context() with { Time = Some(NodaTime.Duration.FromMilliseconds(sample.Item1 * 31.25d)) };
            EffectGraph graph = Chain(change).Graph(new PixelPass.Frame(), context, EffectFiles.Create()).Run();

            double gain = double.Exp2(sample.Item1 / 16d - 2d);
            Assert.Equal((8d - sample.Item2 + sample.Item2 * gain) / 8d, double.Exp2(graph.Context.Exposure), 5);
        });

    [Fact]
    public void ADeletedMotionTargetIsReportedByItsOriginalPathAfterReopening() {
        Key key = new Key.Named("lost/setting");
        Effect effect = Entry(new SceneExposure(1f)) with { Motions = [new Motion(key, MotionCurve.Pulse.Default)] };
        string saved = JsonSerializer.Serialize(Chain(effect), EffectCatalog.Standard.Info);
        EffectChain reopened = Assert.IsType<EffectChain>(JsonSerializer.Deserialize(saved, EffectCatalog.Standard.Info));

        Assert.Equal<object>(key.Identifier, Expect.FailedReason(reopened.Graph(new PixelPass.Frame(), Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Missing).Subject);
    }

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


    [Fact]
    public async Task GraphCachesLutByTimestampAndEvictsUnrequestedPaths() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string file = Path.Combine(folder.FullName, "curve.spi1d");
        DateTime first = new(2025, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        string relative = Path.GetFileName(file);
        EffectChain loaded = Chain(Entry(ColorLut.Default with { Lut = Some(relative) }));
        EffectFiles files = EffectFiles.Create() with { Resolve = path => IO.pure(Path.Combine(folder.FullName, path)) };
        PixelPass input = new PixelPass.Frame();
        EffectContext context = Context();

        WriteCurve(file, "0.125 0.25 0.5", first);
        Assert.Equal([0.125f, 0.25f, 0.5f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
        WriteCurve(file, "0.25 0.5 0.75", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
        WriteCurve(file, "0.5 0.125 0.25", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));

        _ = await EffectChain.Empty.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([0.5f, 0.125f, 0.25f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
    }

    private static Seq<float> ReadCurve(EffectGraph graph, string path)
        => toSeq(Assert.IsType<ColorTransform.ChannelCurve>(Assert.Single(graph.Context.Luts[path].Steps)).Table.Data.ToArray());

    private static void WriteCurve(string path, string first, DateTime written) {
        File.WriteAllText(path, $"Version 1\nFrom 0 1\nLength 2\nComponents 3\n{{\n{first}\n1 1 1\n}}\n");
        File.SetLastWriteTimeUtc(path, written);
    }


    [Theory]
    [InlineData(999_999L)]
    [InlineData(8_000_000_001L)]
    [InlineData(0L)]
    [InlineData(-1L)]
    public void HoldOutsideOneMillisecondThroughEightSecondsIsRejected(long nanoseconds) {
        Assert.False(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(nanoseconds), out _, out Fault<ImagingReason>? error));
        Assert.Equal(Some(ImagingReason.Range), Assert.IsType<Fault<ImagingReason>>(error).Reason);
    }

    [Fact]
    public void HeldTimeAlwaysBracketsTheInputWithinOnePeriod()
        => Gen.Int[1, 8_000].Select(Gen.Int[-20_000, 20_000]).Sample(static sample => {
            NodaTime.Duration interval = NodaTime.Duration.FromMilliseconds(sample.Item1);
            NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(sample.Item2);
            Hold hold = Hold.Create(interval);
            NodaTime.Duration held = hold.Held(time);

            Assert.True(held <= time && time < held + interval);
            Assert.Equal(unchecked((uint)(long)double.Floor((double)sample.Item2 / sample.Item1)), hold.Period(time));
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
