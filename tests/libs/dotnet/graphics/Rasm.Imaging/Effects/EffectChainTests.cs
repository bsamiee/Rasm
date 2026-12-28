using System.Collections.Generic;
using System.Globalization;
using System.Text.Json;
using CsCheck;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Testing;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Imaging.Tests.Effects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EffectChainTests(Fixtures fixtures) {
    private static readonly string s_exposure = EffectSamples.Entry(new SceneExposure()).Kind.Key;

    private static EffectChain Opened(JsonElement rows) => Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));

    private static JsonElement Saved(EffectChain chain) => JsonSerializer.SerializeToElement(chain, EffectCatalog.Standard.Info);

    private static IO<EffectGraph> Drawn(EffectChain chain, EffectContext? context = null) => chain.Graph(new Picture.Frame(), context ?? EffectSamples.Context(), EffectFiles.Create());

    // --- [READING]

    public static TheoryData<Func<Guid, object?>, ImagingReason, object> Unreadable { get; } = new() {
        { static _ => null, ImagingReason.Malformed, 1 },
        { static _ => ImmutableArray.Create(3, 5), ImagingReason.Malformed, 1 },
        { static _ => new { Kind = s_exposure, State = new { Stops = 4f } }, ImagingReason.Malformed, 1 },
        { static _ => new { Id = Guid.NewGuid(), Kind = s_exposure, State = new { Stops = ImmutableArray.Create(2, 4) } }, ImagingReason.Malformed, s_exposure },
        { static _ => new { Id = Guid.NewGuid(), Kind = "unknown", State = new { Weights = ImmutableArray.Create(1, 5, 9) }, Vendor = "unknown" }, ImagingReason.Missing, "unknown" },
        { static taken => new { Id = taken, Kind = s_exposure, State = new { Stops = 3f } }, ImagingReason.Repeated, new Guid(7, 0, 0, new byte[8]) },
    };

    [Theory]
    [MemberData(nameof(Unreadable), DisableDiscoveryEnumeration = true)]
    public void ARowThatCannotBeReadStaysInItsPlaceAsItWasSavedAndIsNamedUntilSomeoneRemovesIt(Func<Guid, object?> row, ImagingReason reason, object subject) {
        Guid first = new(7, 0, 0, new byte[8]);
        Guid last = Guid.NewGuid();
        JsonElement rows = JsonSerializer.SerializeToElement(new object?[] {
            new { Id = first, Kind = s_exposure, State = new { Stops = 2f } },
            row(first),
            new { Id = last, Kind = s_exposure, State = new { Stops = 1f } },
        });

        EffectChain edited = Opened(rows).Applied(new EffectEdit.Replace(EffectSamples.Entry(new SceneExposure(-1f)) with { Id = last })).ThrowIfFail();
        EffectChain repaired = edited.Applied(new EffectEdit.Remove(Assert.Single(edited.Unread).Id)).ThrowIfFail();

        Assert.True(JsonElement.DeepEquals(rows[1], Saved(edited)[1]));
        Assert.Equal(subject, Expect.FailedReason(Drawn(edited).RunSafe(), reason).Subject);
        Assert.Equal(1d, Drawn(repaired).Run().Context.Exposure, 10);
    }

    [Fact]
    public void MissingIdentifiersAreRecoverableEvenWhenBothRowsHaveKnownKinds() {
        JsonElement rows = JsonSerializer.SerializeToElement(new[] { 4f, -3f }.Select(static stops => new { Kind = s_exposure, State = new { Stops = stops } }));
        EffectChain opened = Opened(rows);

        EffectChain repaired = opened.Applied(new EffectEdit.Remove(opened.Unread[0].Id)).ThrowIfFail();

        Assert.True(JsonElement.DeepEquals(rows[1], Assert.Single(Saved(repaired).EnumerateArray())));
    }

    [Fact]
    public void OnlyTheStackRootMustBeAnArray() => Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize("{}", EffectCatalog.Standard.Info));

    [Fact]
    public void ACatalogWhoseInitialStackCouldNotBeReopenedIsRefused()
        => Expect.FailedReason(EffectCatalog.Validated(EffectKind.Of<SceneExposure>("", EffectStage.SceneLight, EffectFamily.Grading) with { Initial = true }), ImagingReason.Missing);

    [Fact]
    public void SettingsASavedEffectLeavesOutAreThoseOfItsKindAtEveryDepth() {
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { Id = Guid.NewGuid(), Kind = "noise-texture", State = new { Seed = 29, Noise = new { DriftY = 0f } } },
            new { Id = Guid.NewGuid(), Kind = "kaleidoscope", State = new { Zoom = 1f } },
        });

        Seq<Effect> read = Opened(rows).Effects;
        NoiseTexture noise = Assert.Single(read.OfType<Effect<NoiseTexture>>()).State;

        Assert.Equal((29, 0f, NoiseTexture.Default.Noise.ScaleX, NoiseTexture.Default.Colors), (noise.Seed, noise.Noise.DriftY, noise.Noise.ScaleX, noise.Colors));
        Assert.Equal(RadialWarp.Kaleidoscope with { Zoom = 1f }, Assert.Single(read.OfType<Effect<RadialWarp>>()).State);
    }

    [Theory]
    [MemberData(nameof(EffectLimitsTests.Kinds), MemberType = typeof(EffectLimitsTests), DisableDiscoveryEnumeration = true)]
    public void EveryLookAnEffectOffersReadsBackAsItWasSaved(EffectKind kind) {
        JsonElement saved = Saved(EffectChain.Validated(kind.First.Cons(kind.Looks.Map(static look => look.Effect with { Id = Guid.NewGuid() }))).ThrowIfFail());
        EffectChain opened = Opened(saved);

        Assert.Empty(opened.Unread.Map(static row => row.Reason));
        Assert.True(JsonElement.DeepEquals(saved, Saved(opened)));
    }

    [Fact]
    public void AColorOfAWideGamutAndTheRowsOfAMaskReadBackWhole() {
        GlareScene bloom = GlareScene.Bloom with { Glare = GlareScene.Bloom.Glare with { Tint = new Unicolour(new Configuration(RgbConfiguration.DisplayP3), ColourSpace.Rgb, 1d, 0d, 0d) } };
        PlayedVideo digits = new() { Path = VideoPath.Vhs, Display = Display.DigitsRed };

        EffectChain opened = Opened(Saved(EffectSamples.Chain(bloom, digits)));

        Assert.Equal(bloom.Glare.Tint.Xyz.Triplet.ToArray(), Assert.Single(opened.Effects.OfType<Effect<GlareScene>>()).State.Glare.Tint.Xyz.Triplet.ToArray(),
            static (expected, actual) => double.Abs(expected - actual) < 1e-9d);
        PlayedVideo read = Assert.Single(opened.Effects.OfType<Effect<PlayedVideo>>()).State;
        Assert.Equal(8, Openings(read).Count);
        Assert.Equal(Openings(digits), Openings(read));

        static Seq<(float Right, float Down, float Corner)> Openings(PlayedVideo video)
            => video.Display.ToSeq().Bind(static display => display.Screen.Layout.Apertures).Map(static hole => (hole.CenterRight, hole.CenterDown, hole.Corner)).Strict();
    }

    // --- [EDITING]

    public static TheoryData<Effect> Mixed { get; } = new() {
        EffectSamples.Entry(new SceneExposure(2f)) with { Where = Coverage.Center },
        EffectSamples.Entry(new SceneExposure(2f)) with { Blend = BlendingMode.Screen },
    };

    [Theory]
    [MemberData(nameof(Mixed), DisableDiscoveryEnumeration = true)]
    public void AStageThatDoesNotMixRefusesTheMaskOrBlendOfTheGradeItReplaces(Effect grade) {
        Effect denoise = EffectSamples.Entry(Denoise.Default).Replacing(grade);

        Assert.Equal(denoise.Kind.Key, Expect.FailedReason(EffectChain.Validated([grade]).ThrowIfFail().Applied(new EffectEdit.Replace(denoise)), ImagingReason.Unsupported).Subject);
    }

    [Fact]
    public void EachMovePutsItsEffectAtTheGivenIndexAndKeepsTheOthersInOrder()
        => Gen.Int[0, 5].Select(Gen.Int[0, 5]).Array[1, 24].Sample(static moves => moves.Aggregate(
            EffectChain.Validated(toSeq(Enumerable.Range(1, 6).Select(static Effect (stop) => EffectSamples.Entry(new SceneExposure(stop))))).ThrowIfFail(),
            static (chain, move) => {
                Guid moved = chain.Effects[move.Item1].Id;
                EffectChain next = chain.Applied(new EffectEdit.Move(moved, move.Item2)).ThrowIfFail();

                Assert.Equal(moved, next.Effects[move.Item2].Id);
                Assert.Equal<Guid>(chain.Effects.Map(static effect => effect.Id).Filter(id => id != moved), next.Effects.Map(static effect => effect.Id).Filter(id => id != moved));
                return next;
            }).Effects.Count is 6);

    [Theory]
    [InlineData(0, 2, new[] { 1, 2, 3, 0 })]
    [InlineData(3, 0, new[] { 3, 0, 1, 2 })]
    [InlineData(0, 0, new[] { 0, 1, 2, 3 })]
    public void AMovedEffectLeavesAnUnreadRowBetweenTheEffectsThatStayed(int moved, int to, int[] saved) {
        Guid[] ids = [Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid()];
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { Id = ids[0], Kind = s_exposure, State = new { Stops = 1f } },
            new { Id = ids[1], Kind = "unknown", State = new { } },
            new { Id = ids[2], Kind = s_exposure, State = new { Stops = 2f } },
            new { Id = ids[3], Kind = s_exposure, State = new { Stops = 3f } },
        });

        Assert.Equal(saved.Select(row => ids[row]), Rows(Opened(rows).Applied(new EffectEdit.Move(ids[moved], to))));
    }

    [Fact]
    public void AnEffectReplacedIntoALaterStageLeavesAnUnreadRowBeforeTheEffectThatStayed() {
        Effect<SceneExposure> moved = EffectSamples.Entry(new SceneExposure(1f));
        Effect<SceneExposure> kept = EffectSamples.Entry(new SceneExposure(-1f));
        Guid unread = Guid.NewGuid();
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { moved.Id, Kind = s_exposure, State = new { Stops = 1f } },
            new { Id = unread, Kind = "unknown", State = new { } },
            new { kept.Id, Kind = s_exposure, State = new { Stops = -1f } },
        });
        EffectKind<SceneExposure> display = EffectKind.Of<SceneExposure>("brightness", EffectStage.Display, EffectFamily.Grading);

        Assert.Equal([unread, kept.Id, moved.Id], Rows(Opened(rows).Applied(new EffectEdit.Replace(moved with { Of = display }))));
    }

    private static IEnumerable<Guid> Rows(Fin<EffectChain> chain) => Saved(chain.ThrowIfFail()).EnumerateArray().Select(static row => row.GetProperty(nameof(Effect.Id)).GetGuid());

    [Theory]
    [InlineData(-1, false)]
    [InlineData(1, true)]
    [InlineData(2, true)]
    [InlineData(3, false)]
    public void ARefusedMoveDistinguishesCrossingFormationFromLeavingTheStack(int destination, bool crossesFormation) {
        Effect grade = EffectSamples.Entry(new SceneExposure(1f));
        EffectChain chain = EffectChain.Validated([grade, EffectSamples.Entry(ImageFormation.Default), EffectSamples.Entry(OutputDither.Default)]).ThrowIfFail();

        Expect.FailedReason(chain.Applied(new EffectEdit.Move(grade.Id, destination)), crossesFormation ? ImagingReason.StageBorder : ImagingReason.Range);
    }

    [Fact]
    public void InsertingWithoutAPositionAppendsInsideItsStageEvenAfterAnExplicitInsertion() {
        Effect early = EffectSamples.Entry(new SceneExposure(2f));
        Effect middle = EffectSamples.Entry(new SceneExposure(-2f));
        Effect late = EffectSamples.Entry(new SceneExposure(1f));
        Effect formation = EffectSamples.Entry(ImageFormation.Default);
        EffectChain result = EffectChain.Empty.Applied(new EffectEdit.Insert(formation), new EffectEdit.Insert(middle),
            new EffectEdit.Insert(early, Some(0)), new EffectEdit.Insert(late)).ThrowIfFail();

        Assert.Equal<Guid>([early.Id, middle.Id, late.Id, formation.Id], result.Effects.Map(static effect => effect.Id));
    }

    [Fact]
    public void AnEditOfADeletedEffectAndASecondOneOfItsIdentityAreRefusedByName() {
        Effect held = EffectSamples.Entry(new SceneExposure(-2f));
        EffectChain chain = EffectChain.Validated([held]).ThrowIfFail();

        Assert.Equal(held.Id, Expect.FailedReason(chain.Applied(new EffectEdit.Remove(held.Id), new EffectEdit.Replace(held), new EffectEdit.Remove(Guid.NewGuid())), ImagingReason.Missing).Subject);
        Assert.Equal(held.Id, Expect.FailedReason(chain.Applied(new EffectEdit.Insert(held)), ImagingReason.Repeated).Subject);
    }

    // --- [RESOLUTION]

    [Fact]
    public void CuttingBeforeFormationDropsLaterInputsAndKeepsEachNestedOwnerOnce() {
        Guid objectId = Guid.NewGuid();
        Guid material = Guid.NewGuid();
        Coverage region = new(new CoverageSource.Objects([objectId]), new CoverageSource.Materials([material]));
        Effect blur = EffectSamples.Entry<Defocus>(new Defocus.Uniform {
            Radius = new Varying<ShortSideLength>(ShortSideLength.Create(0.02f)) { Follows = Some(region) },
        }) with { Where = new CoverageSource.Objects([objectId]) };
        EffectChain scene = EffectChain.Validated([
            EffectSamples.Entry(GeometryOutline.Default), blur, EffectSamples.Entry(Denoise.Default) with { On = false }, EffectSamples.Entry(ImageFormation.Default),
        ]).ThrowIfFail().Through(EffectStage.SceneLight);

        Assert.Equal(blur.Id, Assert.Single(scene.Effects.Filter(static effect => effect.Runs)).Id);
        Assert.Equal(new[] { objectId, material }.Order(), scene.Needs.Owners.Order());
        Assert.Equal(2, scene.Needs.Guides.Count);
        Assert.Contains(PlaneRole.ObjectId, scene.Needs.Guides);
        Assert.Contains(PlaneRole.MaterialId, scene.Needs.Guides);
    }

    [Fact]
    public void TheFirstActiveBadRowWinsBeforeTheResolverTouchesAnyFiles() {
        JsonElement rows = JsonSerializer.SerializeToElement(new[] { "unknown", "later" }.Select(static kind => new { Id = Guid.NewGuid(), Kind = kind, State = new { } }));
        EffectChain damaged = Opened(rows).Applied(new EffectEdit.Insert(EffectSamples.Entry(ColorLut.Default with { Lut = Some("grade.cube") }))).ThrowIfFail();
        EffectFiles files = EffectFiles.Create() with { Resolve = static path => throw new InvalidOperationException(path) };

        Assert.Equal("unknown", Expect.FailedReason(damaged.Graph(new Picture.Frame(), EffectSamples.Context(), files).RunSafe(), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void SpatialBlendedAndAnimatedGradesAreReportedInBakeOrder() {
        Effect local = EffectSamples.Entry(new SceneExposure(3f)) with { Where = Coverage.Highlights };
        Effect screened = EffectSamples.Entry(new SceneExposure(1f)) with { Blend = BlendingMode.Screen };
        Effect animated = EffectSamples.Entry(new SceneExposure(1f)) with {
            Motions = [new Motion(Property.Of(static (SceneExposure state) => state.Stops).Key, MotionCurve.Pulse.Default)],
        };
        EffectGraph graph = Drawn(EffectChain.Validated([
            EffectSamples.Entry(new SceneExposure(-2f)), local, screened, animated, EffectSamples.Entry(GeometryOutline.Default) with { On = false },
        ]).ThrowIfFail()).Run();

        Assert.Equal<Guid>([local.Id, screened.Id, animated.Id], graph.Omitted.Map(static effect => effect.Id));
        Assert.Single(graph.Colors);
    }

    [Fact]
    public void AnimatedExposureUsesSceneTimeBeforeMixingInLight()
        => Gen.Int[0, 64].Select(Gen.Int[1, 7]).Sample(static sample => {
            MotionCurve.Keys curve = new([
                new MotionKey(NodaTime.Duration.FromSeconds(2), 2d, Easing.Linear),
                new MotionKey(NodaTime.Duration.Zero, -2d, Easing.EaseIn),
            ]);
            Effect change = EffectSamples.Entry(new SceneExposure(4f)) with {
                Mix = sample.Item2 / 8f,
                Motions = [new Motion(Property.Of(static (SceneExposure exposure) => exposure.Stops).Key, curve)],
            };
            EffectContext context = EffectSamples.Context() with { Time = Some(NodaTime.Duration.FromMilliseconds(sample.Item1 * 31.25d)) };

            double gain = double.Exp2(sample.Item1 / 16d - 2d);
            Assert.Equal((8d - sample.Item2 + sample.Item2 * gain) / 8d, double.Exp2(Drawn(EffectChain.Validated([change]).ThrowIfFail(), context).Run().Context.Exposure), 5);
        });

    [Fact]
    public void ADeletedMotionTargetIsReportedByItsOriginalPathAfterReopening() {
        Key key = new Key.Named("lost/setting");
        Effect effect = EffectSamples.Entry(new SceneExposure(1f)) with { Motions = [new Motion(key, MotionCurve.Pulse.Default)] };

        Assert.Equal(key.Identifier, Expect.FailedReason(Drawn(Opened(Saved(EffectChain.Validated([effect]).ThrowIfFail()))).RunSafe(), ImagingReason.Missing).Subject);
    }

    [Fact]
    public void AReferenceThatAMotionTurnsOnIsNeededBeforeTheFirstFrame() {
        Effect match = EffectSamples.Entry(new ColorMatch(Some("reference.exr"), Strength: 0f)) with {
            Motions = [new Motion(Property.Of(static (ColorMatch state) => state.Strength).Key, new MotionCurve.Keys([new MotionKey(NodaTime.Duration.Zero, 1d, Easing.Linear)]))],
        };

        Assert.Contains("reference.exr", EffectChain.Validated([match]).ThrowIfFail().Needs.Images, StringComparer.Ordinal);
    }

    [Fact]
    public void LocalExposureNeverChangesTheReferenceForTheRestOfTheScene() {
        Effect local = EffectSamples.Entry(new SceneExposure(4f)) with { Where = Coverage.Highlights };
        Effect global = EffectSamples.Entry(new SceneExposure(-1f));

        EffectGraph result = Drawn(EffectChain.Validated([local, global]).ThrowIfFail(), EffectSamples.Context() with { Exposure = 2d }).Run();

        Assert.Equal<Guid>([local.Id, global.Id], result.Steps.Map(static step => step.Effect.Id));
        Assert.Equal(1d, result.Context.Exposure);
    }

    [Fact]
    public void GraphSortsStagesStablyAndCarriesMixedExposureIntoFormation() {
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(OutputDither.Default),
            EffectSamples.Entry(new SceneExposure(2f)) with { Mix = 0.75f },
            EffectSamples.Entry(new ImageFormation(new ToneMapping.Reinhard(), DisplayDevice.DisplayP3)),
            EffectSamples.Entry(new SceneExposure(2f)) with { Mix = 0.25f }]).ThrowIfFail();

        EffectGraph graph = Drawn(chain, EffectSamples.Context(Some(OutputDepth.UInt10)) with { Exposure = -1d }).Run();

        Assert.Equal<EffectStage>([EffectStage.SceneLight, EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display],
            graph.Steps.Map(static step => step.Effect.Kind.Stage));
        Assert.Equal<float>([0.75f, 0.25f, 1f, 1f], graph.Steps.Map(static step => step.Effect.Mix.Value));
        Assert.Equal(double.Log2(1.625d), graph.Steps[0].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Context.Exposure, 10);
        Assert.Equal(Gamut.DisplayP3, graph.Context.Working);
        Assert.Equal(Transfer.Gamma.Srgb, graph.Context.Signal);
        Assert.Equal(1023f, Assert.IsType<QuantizationScheme.Uniform>(Assert.IsType<Picture.Quantized>(Assert.IsType<Picture.Retained>(graph.Root).Input).Scheme).Levels.MaxCode);

        EffectGraph display = graph.AtStage(EffectStage.Display).ThrowIfFail();
        Assert.Equal(graph.Steps[^1].Effect.Id, Assert.Single(display.Steps).Effect.Id);
        Assert.Equal(graph.Context.Encoding, display.Context.Encoding);
    }

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(3f, 0f)]
    public void ZeroStopsOrZeroMixLeaveBothThePixelsAndExposureUnchanged(float stops, float mix) {
        Picture input = new Picture.Frame();
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(stops)) with { Mix = mix }]).ThrowIfFail();

        EffectGraph graph = chain.Graph(input, EffectSamples.Context() with { Exposure = -2.5d }, EffectFiles.Create()).Run();

        Assert.Empty(graph.Steps);
        Assert.Same(input, graph.Root);
        Assert.Equal(-2.5d, graph.Context.Exposure);
    }

    [Theory]
    [InlineData(false, 1f)]
    [InlineData(true, 0f)]
    public void OnlyAnActiveUnknownEntryCanBlockLaterCorrections(bool on, float mix)
        => Assert.Equal(-3d, Drawn(Opened(JsonSerializer.SerializeToElement(new object[] {
            new { Id = Guid.NewGuid(), Kind = "unknown", On = on, Mix = mix, State = new { } },
            new { Id = Guid.NewGuid(), Kind = s_exposure, State = new { Stops = -3f } },
        }))).Run().Context.Exposure);

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void DitherRequiresBothFormationAndIntegerDepth(bool formed, bool integerDepth) {
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new ImageFormation(new ToneMapping.Reinhard(), DisplayDevice.Srgb)) with { On = formed },
            EffectSamples.Entry(OutputDither.Default),
        ]).ThrowIfFail();

        EffectGraph graph = Drawn(chain, EffectSamples.Context(Some(integerDepth ? OutputDepth.UInt8 : OutputDepth.Float16)) with {
            Signal = formed ? new Transfer.Linear() : Transfer.Log.AcesCc,
        }).Run();

        Assert.Equal<EffectStage>(formed ? [EffectStage.Formation] : [], graph.Steps.Map(static step => step.Effect.Kind.Stage));
    }

    // --- [FILES]

    [Fact]
    public async Task TwoNamesOfOneMovedPictureReadItOnceForEveryChainAtWork() {
        PixelFrame frame = PixelFrame.Row([System.Numerics.Vector4.One], new PixelContent.Values()).ThrowIfFail();
        string moved = await fixtures.PathAsync("matte.png");
        int reads = 0;
        TaskCompletionSource asked = new(TaskCreationOptions.RunContinuationsAsynchronously);
        EffectFiles files = EffectFiles.Create(image: Some<Func<string, IO<PixelFrame>>>(path => IO.liftAsync(async () => {
            Assert.Equal(moved, path);
            Interlocked.Increment(ref reads);
            await asked.Task.WaitAsync(TestContext.Current.CancellationToken);
            return frame;
        }))) with { Resolve = _ => IO.pure(moved) };
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new SceneExposure(-1f)) with { Where = new CoverageSource.Image(Some("old/matte.png")) },
            EffectSamples.Entry(new SceneExposure(2f)) with { Where = new CoverageSource.Image(Some("new/matte.png")) },
        ]).ThrowIfFail();
        Task<EffectGraph> OpenAsync() => chain.Graph(new Picture.Frame(), EffectSamples.Context(), files).RunAsync(TestContext.Current.CancellationToken).AsTask();

        Task<EffectGraph>[] opening = [OpenAsync(), OpenAsync()];
        asked.SetResult();
        EffectGraph[] graphs = await Task.WhenAll(opening);

        Assert.Equal(1, reads);
        Assert.All(graphs, graph => {
            Assert.Same(frame, graph.Context.Image("old/matte.png").ThrowIfFail());
            Assert.Same(frame, graph.Context.Image("new/matte.png").ThrowIfFail());
        });
    }

    public static TheoryData<IEffect> Reading => new() {
        ColorLut.Default with { Lut = Some("looks/lost.cube") },
        new MapDisplacement(MapReading.Gradient) { Source = Some("looks/lost.cube"), Amount = new(0.1f, -0.2f) },
    };

    [Theory]
    [MemberData(nameof(Reading), DisableDiscoveryEnumeration = true)]
    public async Task AMovedFileThatCannotBeReadIsNamedAsSavedAndAsLookedFor(IEffect effect) {
        string path = await fixtures.PathAsync("lost.cube");
        EffectFiles files = EffectFiles.Create() with { Resolve = _ => IO.pure(path) };

        IO<EffectGraph> refused = EffectSamples.Chain(effect).Graph(new Picture.Frame(), EffectSamples.Context(), files);

        Assert.Equal(("looks/lost.cube", path), Assert.IsType<(string, string)>((await Expect.FailReasonAsync(refused, ImagingReason.Unreadable)).Subject));
    }

    [Fact]
    public async Task ALutIsReadAgainOnlyWhenItsTimeOrLengthChangesOrNoChainAskedForIt() {
        string file = await fixtures.PathAsync("curve.spi1d");
        DateTime first = new(2025, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        EffectChain loaded = EffectSamples.Chain(ColorLut.Default with { Lut = Some(file) });
        EffectFiles files = EffectFiles.Create();

        Assert.Equal(0.125f, await WrittenAsync(0.125f, first));
        Assert.Equal(0.25f, await WrittenAsync(0.25f, first.AddMinutes(1)));
        Assert.Equal(0.25f, await WrittenAsync(0.75f, first.AddMinutes(1)));
        _ = await EffectChain.Empty.Graph(new Picture.Frame(), EffectSamples.Context(), files).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(0.75f, await WrittenAsync(0.75f, first.AddMinutes(1)));

        async Task<float> WrittenAsync(float value, DateTime written) {
            await File.WriteAllTextAsync(file, string.Create(CultureInfo.InvariantCulture, $"Version 1\nFrom 0 1\nLength 2\nComponents 1\n{{\n{value:0.000}\n1\n}}\n"),
                TestContext.Current.CancellationToken);
            File.SetLastWriteTimeUtc(file, written);
            EffectGraph graph = await loaded.Graph(new Picture.Frame(), EffectSamples.Context(), files).RunAsync(TestContext.Current.CancellationToken);
            return Assert.IsType<ColorTransform.ChannelCurve>(Assert.Single(graph.Context.Lut(file).ThrowIfFail().Steps)).Table.Data[0];
        }
    }

    // --- [SCENE_TIME]

    [Theory]
    [InlineData(999_999L)]
    [InlineData(8_000_000_001L)]
    public void HoldOutsideOneMillisecondThroughEightSecondsIsRejected(long nanoseconds)
        => Expect.FailedReason(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(nanoseconds), out _, out Fault<ImagingReason>? error), error, ImagingReason.Range);

    [Theory]
    [InlineData(1_000_000L)]
    [InlineData(8_000_000_000L)]
    public void HoldOfExactlyOneMillisecondOrEightSecondsIsAccepted(long nanoseconds) => Assert.True(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(nanoseconds), out _, out _));

    [Fact]
    public void HeldTimeBeginsAtAWholePeriodAndNumbersItEvenWhereTheSeedWraps()
        => Gen.Int[1, 8_000].Select(Gen.Long[-(1L << 42), 1L << 42]).Sample(static sample => {
            NodaTime.Duration interval = NodaTime.Duration.FromMilliseconds(sample.Item1);
            NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(sample.Item2);

            (NodaTime.Duration held, uint period) = Hold.Create(interval).At(time);

            Assert.True(held <= time && time < held + interval);
            Assert.Equal((Int128.Zero, period), (held.ToInt128Nanoseconds() % interval.ToInt128Nanoseconds(), uint.CreateTruncating(held.ToInt128Nanoseconds() / interval.ToInt128Nanoseconds())));
        });

    [Theory]
    [InlineData(16383d, 2f, 2d, 3d)]
    [InlineData(16384d, 0f, 600d, 0d)]
    [InlineData(7d, -2f, 5d, -3d)]
    [InlineData(7.5d, 23f, null, 7.5d)]
    public void AClockScalesTheTimeOfTheSceneBeforeItWrapsAt16384Seconds(double clock, float pace, double? scene, double expected)
        => Assert.Equal(NodaTime.Duration.FromSeconds(expected), new EffectClock(NodaTime.Duration.FromSeconds(clock), pace)
            .At(EffectSamples.Context() with { Time = Optional(scene).Map(static seconds => NodaTime.Duration.FromSeconds(seconds)) }).Held);
}
