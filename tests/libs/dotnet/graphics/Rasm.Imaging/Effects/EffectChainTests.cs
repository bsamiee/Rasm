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
using Rasm.Imaging.Files;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Media;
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

    // --- [READING]

    [Fact]
    public void AStackWithNonObjectRowsCanBeRepairedWithoutLosingTheSurroundingGrades() {
        Effect first = EffectSamples.Entry(new SceneExposure(2f));
        Effect last = EffectSamples.Entry(new SceneExposure(-1f));
        JsonElement rows = JsonSerializer.SerializeToElement(new object?[] {
            new { first.Id, Kind = first.Kind.Key, State = new { Stops = 2f } },
            null,
            ImmutableArray.Create(3, 5),
            new { last.Id, Kind = last.Kind.Key, State = new { Stops = -1f } },
        });
        EffectChain opened = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        Assert.Equal<int>([1, 2], opened.Unread.Map(static entry => entry.At));
        Assert.Equal(1, Expect.FailedReason(opened.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Malformed).Subject);
        EffectChain repaired = opened.Applied(opened.Unread.Map(static EffectEdit (entry) => new EffectEdit.Remove(entry.Id))).ThrowIfFail();

        Assert.Equal(1d, repaired.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run().Context.Exposure, 10);
    }

    [Fact]
    public void RepeatedIdentifiersCannotSilentlyApplyTheSameCorrectionTwice() {
        Effect first = EffectSamples.Entry(new SceneExposure(1f));
        Effect last = EffectSamples.Entry(new SceneExposure(-1f));
        JsonElement rows = JsonSerializer.SerializeToElement(new[] {
            new { first.Id, Kind = first.Kind.Key, State = new { Stops = 1f } },
            new { first.Id, Kind = first.Kind.Key, State = new { Stops = 3f } },
            new { last.Id, Kind = last.Kind.Key, State = new { Stops = -1f } },
        });

        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        StoredEffect conflict = Assert.Single(loaded.Unread);
        Fault<ImagingReason> rejected = Expect.FailedReason(loaded.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Repeated);
        Assert.Equal(first.Id, Assert.IsType<Guid>(rejected.Subject));
        Assert.True(JsonElement.DeepEquals(rows[1], JsonSerializer.SerializeToElement(loaded, EffectCatalog.Standard.Info)[1]));
        EffectChain repaired = loaded.Applied(new EffectEdit.Remove(conflict.Id)).ThrowIfFail();
        Assert.Equal<Guid>([first.Id, last.Id], repaired.Effects.Map(static effect => effect.Id));
        Assert.Equal(0d, repaired.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run().Context.Exposure, 10);
    }

    [Fact]
    public void MissingIdentifiersAreRecoverableEvenWhenBothRowsHaveKnownKinds() {
        Effect entry = EffectSamples.Entry(new SceneExposure(1f));
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { Kind = entry.Kind.Key, State = new { Stops = 4f } },
            new { entry.Id, Kind = entry.Kind.Key, State = new { Stops = 1f } },
            new { Kind = entry.Kind.Key, State = new { Stops = -3f } },
        });

        EffectChain opened = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        Assert.Equal<int>([0, 2], opened.Unread.Map(static item => item.At));
        Assert.DoesNotContain(opened.Unread, static item => item.Id == Guid.Empty);
        EffectChain repaired = opened.Applied(new EffectEdit.Remove(opened.Unread[0].Id)).ThrowIfFail();
        Assert.True(JsonElement.DeepEquals(rows[2], Assert.Single(repaired.Unread).Entry));
        Assert.Equal(entry.Id, Assert.Single(repaired.Effects).Id);
    }

    [Fact]
    public void BrokenStateIsQuarantinedEvenWhenItsKindIsInstalled() {
        Effect entry = EffectSamples.Entry(new SceneExposure(2f));
        JsonElement rows = JsonSerializer.SerializeToElement(new[] { new { entry.Id, Kind = entry.Kind.Key, State = new { Stops = ImmutableArray.Create(2, 4) } } });
        EffectChain opened = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));

        Assert.Equal(entry.Kind.Key, Assert.IsType<string>(Expect.FailedReason(
            opened.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Malformed).Subject));
        Assert.True(JsonElement.DeepEquals(rows, JsonSerializer.SerializeToElement(opened, EffectCatalog.Standard.Info)));
    }

    [Fact]
    public void OnlyTheStackRootMustBeAnArray() => Assert.Throws<JsonException>(static () => JsonSerializer.Deserialize("{}", EffectCatalog.Standard.Info));

    [Fact]
    public void AnUnreadEntryKeepsItsPayloadBetweenEditedNeighboursAfterReopening() {
        Effect start = EffectSamples.Entry(new SceneExposure(1f));
        Effect end = EffectSamples.Entry(new SceneExposure(2f));
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { start.Id, Kind = start.Kind.Key, State = new { Stops = 1f } },
            new { Id = Guid.NewGuid(), Kind = "unknown", On = false, State = new { Weights = ImmutableArray.Create(1, 5, 9) }, Vendor = "unknown" },
            new { end.Id, Kind = end.Kind.Key, State = new { Stops = 2f } },
        });
        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        EffectChain changed = loaded.Applied(new EffectEdit.Replace(EffectSamples.Entry(new SceneExposure(-2f)) with { Id = end.Id })).ThrowIfFail();
        JsonElement saved = JsonSerializer.SerializeToElement(changed, EffectCatalog.Standard.Info);
        EffectChain reopened = Assert.IsType<EffectChain>(saved.Deserialize(EffectCatalog.Standard.Info));

        Assert.True(JsonElement.DeepEquals(rows[1], saved[1]));
        Assert.Equal(-1d, reopened.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run().Context.Exposure, 10);
    }

    [Fact]
    public void ACatalogWhoseInitialStackCouldNotBeReopenedIsRefused()
        => _ = Expect.FailedReason(EffectCatalog.Validated(EffectKind.Of<SceneExposure>("", EffectStage.SceneLight, EffectFamily.Grading) with { Initial = true }),
            ImagingReason.Missing);

    [Fact]
    public void ChangingAnInstalledKindsDefaultsAffectsOnlyOmittedSettings() {
        EffectKind<SceneExposure> kind = EffectKind.Of<SceneExposure>("brightness", EffectStage.SceneLight, EffectFamily.Grading) with {
            State = new SceneExposure(1f),
        };
        Effect<SceneExposure> omitted = EffectSamples.Entry(kind);
        Effect<SceneExposure> reset = EffectSamples.Entry(kind, new SceneExposure(0f));
        EffectCatalog updated = EffectCatalog.Validated(kind with { State = new SceneExposure(3f) }).ThrowIfFail();
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { omitted.Id, Kind = omitted.Kind.Key, State = new { } },
            new { reset.Id, Kind = reset.Kind.Key, reset.State },
        });

        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(updated.Info));

        Assert.Empty(loaded.Unread);
        Assert.Equal<(Guid Id, float Stops)>([(omitted.Id, 3f), (reset.Id, 0f)],
            loaded.Effects.Select(static effect => (effect.Id, Assert.IsType<Effect<SceneExposure>>(effect).State.Stops)));
        Assert.Equal(3d, loaded.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run().Context.Exposure);
    }

    [Fact]
    public void AnUnnamedEffectAndItsNamedPresetFillOmittedSettingsFromTheirOwnDefaults() {
        const string noiseKind = "noise-texture";
        const string fireKind = "fire";
        Effect<NoiseTexture> noise = EffectSamples.Entry<NoiseTexture>();
        Effect<NoiseTexture> fire = EffectSamples.Entry<NoiseTexture>(stage: EffectStage.SceneLight, preset: nameof(NoiseTexture.Fire));
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { noise.Id, Kind = noiseKind, State = new { Seed = 17 } },
            new { fire.Id, Kind = fireKind, State = new { Seed = 29, Noise = new { DriftY = 0f } } },
        });

        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));

        Assert.Empty(loaded.Unread);
        Assert.Equal((noiseKind, fireKind), (noise.Kind.Key, fire.Kind.Key));
        Assert.True(fire.State.Flame.IsSome);
        Assert.Collection(loaded.Effects,
            entry => {
                NoiseTexture state = Assert.IsType<Effect<NoiseTexture>>(entry).State;
                Assert.Equal((noise.Id, 17, false), (entry.Id, state.Seed, state.Flame.IsSome));
            },
            entry => {
                NoiseTexture state = Assert.IsType<Effect<NoiseTexture>>(entry).State;
                Assert.Equal((fire.Id, 29, NoiseTexture.Fire.Flame, 0f, NoiseTexture.Fire.Noise.ScaleX),
                    (entry.Id, state.Seed, state.Flame, state.Noise.DriftY, state.Noise.ScaleX));
            });
    }

    [Fact]
    public void ABloomReopensWithItsOriginalThresholdAndLight() {
        Unicolour picked = new(new Configuration(RgbConfiguration.DisplayP3), ColourSpace.Rgb, 1d, 0d, 0d);
        Bloom bloom = Bloom.Default with { Threshold = Some(0.75f), Tint = picked };
        string saved = JsonSerializer.Serialize(EffectChain.Validated([EffectSamples.Entry(bloom)]).ThrowIfFail(), EffectCatalog.Standard.Info);
        EffectChain reopened = Assert.IsType<EffectChain>(JsonSerializer.Deserialize(saved, EffectCatalog.Standard.Info));

        Bloom actual = Assert.IsType<Effect<Bloom>>(Assert.Single(reopened.Effects)).State;
        Assert.Equal(bloom.Threshold, actual.Threshold);
        Assert.Equal(picked.Xyz.Triplet.ToArray(), actual.Tint.Xyz.Triplet.ToArray(),
            static (expected, actual) => double.Abs(expected - actual) < 1e-9d);
    }

    [Fact]
    public void ADisplayOpensWithEveryOpeningOfItsMask() {
        ScreenDisplay tube = ScreenDisplay.Of(DisplayTypes.display_tube_1084s);
        string saved = JsonSerializer.Serialize(EffectSamples.Chain(tube), EffectCatalog.Standard.Info);
        EffectChain opened = Assert.IsType<EffectChain>(JsonSerializer.Deserialize(saved, EffectCatalog.Standard.Info));

        Assert.NotEqual(ScreenDisplay.Default, tube);
        Assert.Equal(tube, Assert.IsType<Effect<ScreenDisplay>>(Assert.Single(opened.Effects)).State);
    }

    [Theory]
    [MemberData(nameof(EffectLimitsTests.Kinds), MemberType = typeof(EffectLimitsTests), DisableDiscoveryEnumeration = true)]
    public void EveryLookAnEffectOffersCanBeSavedAndOpened(EffectKind kind) {
        Seq<Effect> looks = kind.First.Cons(kind.Looks.Map(static look => look.Effect with { Id = Guid.NewGuid() })).Strict();
        string saved = JsonSerializer.Serialize(EffectChain.Validated(looks).ThrowIfFail(), EffectCatalog.Standard.Info);
        EffectChain opened = Assert.IsType<EffectChain>(JsonSerializer.Deserialize(saved, EffectCatalog.Standard.Info));

        Assert.Empty(opened.Unread.Map(static row => row.Reason));
        Assert.Equal<Guid>(looks.Map(static look => look.Id), opened.Effects.Map(static look => look.Id));
    }

    // --- [EDITING]

    [Fact]
    public void ReplacingAGradeWithANonMixingStageCannotSilentlyDropItsMask() {
        Effect grade = EffectSamples.Entry(new SceneExposure(2f)) with { Where = Coverage.Center };
        EffectChain chain = EffectChain.Validated([grade]).ThrowIfFail();
        Effect denoise = EffectSamples.Entry(Denoise.Default).Replacing(grade);

        Assert.Equal(denoise.Kind.Key, Expect.FailedReason(chain.Applied(new EffectEdit.Replace(denoise)), ImagingReason.Unsupported).Subject);
    }

    [Fact]
    public void ReplacingAScreenedGradeWithANonMixingStageCannotSilentlyDropItsBlend() {
        Effect grade = EffectSamples.Entry(new SceneExposure(2f)) with { Blend = BlendingMode.Screen };
        EffectChain chain = EffectChain.Validated([grade]).ThrowIfFail();
        Effect denoise = EffectSamples.Entry(Denoise.Default).Replacing(grade);

        Assert.Equal(denoise.Kind.Key, Expect.FailedReason(chain.Applied(new EffectEdit.Replace(denoise)), ImagingReason.Unsupported).Subject);
    }

    [Fact]
    public void ReplacingAnEffectsKindMovesItToThatKindsStage() {
        Effect<SceneExposure> scene = EffectSamples.Entry(new SceneExposure(1f));
        EffectKind<SceneExposure> display = EffectKind.Of<SceneExposure>("brightness", EffectStage.Display, EffectFamily.Grading);

        Assert.Equal(EffectStage.Display, (scene with { Of = display }).Kind.Stage);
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
        Effect sample = EffectSamples.Entry(new SceneExposure(1f));
        Guid[] ids = [Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid()];
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { Id = ids[0], Kind = sample.Kind.Key, State = new { Stops = 1f } },
            new { Id = ids[1], Kind = "unknown", State = new { } },
            new { Id = ids[2], Kind = sample.Kind.Key, State = new { Stops = 2f } },
            new { Id = ids[3], Kind = sample.Kind.Key, State = new { Stops = 3f } },
        });
        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        JsonElement written = JsonSerializer.SerializeToElement(loaded.Applied(new EffectEdit.Move(ids[moved], to)).ThrowIfFail(), EffectCatalog.Standard.Info);

        Assert.Equal(saved.Select(row => ids[row]), written.EnumerateArray().Select(static row => row.GetProperty(nameof(Effect.Id)).GetGuid()));
    }

    [Fact]
    public void AnEffectReplacedIntoALaterStageLeavesAnUnreadRowBeforeTheEffectThatStayed() {
        Effect<SceneExposure> moved = EffectSamples.Entry(new SceneExposure(1f));
        Effect<SceneExposure> kept = EffectSamples.Entry(new SceneExposure(-1f));
        Guid unread = Guid.NewGuid();
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { moved.Id, Kind = moved.Kind.Key, State = new { Stops = 1f } },
            new { Id = unread, Kind = "unknown", State = new { } },
            new { kept.Id, Kind = kept.Kind.Key, State = new { Stops = -1f } },
        });
        EffectChain loaded = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        EffectKind<SceneExposure> display = EffectKind.Of<SceneExposure>("brightness", EffectStage.Display, EffectFamily.Grading);
        JsonElement written = JsonSerializer.SerializeToElement(loaded.Applied(new EffectEdit.Replace(moved with { Of = display })).ThrowIfFail(), EffectCatalog.Standard.Info);

        Assert.Equal([unread, kept.Id, moved.Id], written.EnumerateArray().Select(static row => row.GetProperty(nameof(Effect.Id)).GetGuid()));
    }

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
    public void ARefusedEditBatchNamesTheFirstDeletedTarget() {
        Effect exposure = EffectSamples.Entry(new SceneExposure(-2f));
        Effect replacement = EffectSamples.Entry(new SceneExposure(3f));
        EffectChain original = EffectChain.Validated([exposure]).ThrowIfFail();

        Fin<EffectChain> rejected = original.Applied(new EffectEdit.Remove(exposure.Id), new EffectEdit.Replace(replacement.Replacing(exposure)),
            new EffectEdit.Remove(replacement.Id));

        Assert.Equal(exposure.Id, Assert.IsType<Guid>(Expect.FailedReason(rejected, ImagingReason.Missing).Subject));
    }

    [Fact]
    public void ASecondEntryCannotTakeTheIdentityOfALiveEffect() {
        Effect first = EffectSamples.Entry(new SceneExposure(2f));
        Effect second = EffectSamples.Entry(new SceneExposure(-1f)) with { Id = first.Id };

        Assert.Equal(first.Id, Assert.IsType<Guid>(Expect.FailedReason(EffectChain.Empty.Applied(
            new EffectEdit.Insert(first), new EffectEdit.Insert(second)), ImagingReason.Repeated).Subject));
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
        const string missing = "missing";
        JsonElement rows = JsonSerializer.SerializeToElement(new object[] {
            new { Id = Guid.NewGuid(), Kind = missing, State = new { } },
            new { Id = Guid.NewGuid(), Kind = "unknown", State = new { } },
        });
        EffectChain damaged = Assert.IsType<EffectChain>(rows.Deserialize(EffectCatalog.Standard.Info));
        Effect file = EffectSamples.Entry(ColorLut.Default with { Lut = Some("grade.cube") }, EffectStage.SceneLight);
        EffectFiles files = EffectFiles.Create() with { Resolve = static path => throw new InvalidOperationException(path) };

        Fin<EffectGraph> refused = damaged.Applied(new EffectEdit.Insert(file)).ThrowIfFail().Graph(new Picture.Frame(), EffectSamples.Context(), files).RunSafe();
        Assert.Equal(missing, Assert.IsType<string>(Expect.FailedReason(refused, ImagingReason.Missing).Subject));
    }

    [Fact]
    public void SpatialBlendedAndAnimatedGradesAreReportedInBakeOrder() {
        Effect local = EffectSamples.Entry(new SceneExposure(3f)) with { Where = Coverage.Highlights };
        Effect screened = EffectSamples.Entry(new SceneExposure(1f)) with { Blend = BlendingMode.Screen };
        Effect animated = EffectSamples.Entry(new SceneExposure(1f)) with {
            Motions = [new Motion(Property.Of(static (SceneExposure state) => state.Stops).Key, MotionCurve.Pulse.Default)],
        };
        EffectGraph graph = EffectChain.Validated([
            EffectSamples.Entry(new SceneExposure(-2f)), local, screened, animated, EffectSamples.Entry(GeometryOutline.Default) with { On = false },
        ]).ThrowIfFail().Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run();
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
            EffectGraph graph = EffectChain.Validated([change]).ThrowIfFail().Graph(new Picture.Frame(), context, EffectFiles.Create()).Run();

            double gain = double.Exp2(sample.Item1 / 16d - 2d);
            Assert.Equal((8d - sample.Item2 + sample.Item2 * gain) / 8d, double.Exp2(graph.Context.Exposure), 5);
        });

    [Fact]
    public void ADeletedMotionTargetIsReportedByItsOriginalPathAfterReopening() {
        Key key = new Key.Named("lost/setting");
        Effect effect = EffectSamples.Entry(new SceneExposure(1f)) with { Motions = [new Motion(key, MotionCurve.Pulse.Default)] };
        string saved = JsonSerializer.Serialize(EffectChain.Validated([effect]).ThrowIfFail(), EffectCatalog.Standard.Info);
        EffectChain reopened = Assert.IsType<EffectChain>(JsonSerializer.Deserialize(saved, EffectCatalog.Standard.Info));

        Assert.Equal(key.Identifier,
            Expect.FailedReason(reopened.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).RunSafe(), ImagingReason.Missing).Subject);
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
        EffectChain chain = EffectChain.Validated([local, global]).ThrowIfFail();

        EffectGraph result = chain.Graph(new Picture.Frame(), EffectSamples.Context() with { Exposure = 2d }, EffectFiles.Create()).Run();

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
        Picture input = new Picture.Frame();

        EffectGraph graph = chain.Graph(input, EffectSamples.Context(Some(OutputDepth.UInt10)) with { Exposure = -1d }, EffectFiles.Create()).Run();

        Assert.Equal<EffectStage>([EffectStage.SceneLight, EffectStage.SceneLight, EffectStage.Formation, EffectStage.Display],
            graph.Steps.Map(static step => step.Effect.Kind.Stage));
        Assert.Equal<float>([0.75f, 0.25f, 1f, 1f], graph.Steps.Map(static step => step.Effect.Mix.Value));
        Assert.Equal(double.Log2(1.625d), graph.Steps[0].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Steps[2].Context.Exposure, 10);
        Assert.Equal(double.Log2(2.84375d), graph.Context.Exposure, 10);
        Assert.Equal(Gamut.DisplayP3, graph.Context.Working);
        Assert.Equal(Transfer.Gamma.Srgb, graph.Context.Signal);

        EffectGraph display = graph.AtStage(EffectStage.Display).ThrowIfFail();
        Assert.Equal(graph.Steps[^1].Effect.Id, Assert.Single(display.Steps).Effect.Id);
        Assert.Equal(graph.Context.Encoding, display.Context.Encoding);
    }

    [Theory]
    [InlineData(false, 1f)]
    [InlineData(true, 0f)]
    public void OnlyAnActiveUnknownEntryCanBlockLaterCorrections(bool on, float mix) {
        Effect next = EffectSamples.Entry(new SceneExposure(-3f));
        EffectChain read = Assert.IsType<EffectChain>(JsonSerializer.SerializeToElement(new object[] {
            new { Id = Guid.NewGuid(), Kind = "unknown", On = on, Mix = mix, State = new { } },
            new { next.Id, Kind = next.Kind.Key, State = new { Stops = -3f } },
        }).Deserialize(EffectCatalog.Standard.Info));

        Assert.Equal(-3d, read.Graph(new Picture.Frame(), EffectSamples.Context(), EffectFiles.Create()).Run().Context.Exposure);
    }

    [Theory]
    [InlineData(false, false)]
    [InlineData(false, true)]
    [InlineData(true, false)]
    public void DitherRequiresBothFormationAndIntegerDepth(bool formed, bool integerDepth) {
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new ImageFormation(new ToneMapping.Reinhard(), DisplayDevice.Srgb)) with { On = formed },
            EffectSamples.Entry(OutputDither.Default),
        ]).ThrowIfFail();
        Picture input = new Picture.Frame();

        EffectContext context = EffectSamples.Context(Some(integerDepth ? OutputDepth.UInt8 : OutputDepth.Float16)) with {
            Signal = formed ? new Transfer.Linear() : new Transfer.AcesCc(),
        };
        EffectGraph graph = chain.Graph(input, context, EffectFiles.Create()).Run();

        Assert.DoesNotContain(graph.Steps, static step => step.Effect.Kind.Stage == EffectStage.Display);
        Assert.Equal(formed, graph.Context.DisplayReferred);
        Assert.Equal(formed ? 1 : 0, graph.Steps.Count);
    }

    [Theory]
    [InlineData(0f, 1f)]
    [InlineData(3f, 0f)]
    public void ZeroStopsOrZeroMixLeaveBothThePixelsAndExposureUnchanged(float stops, float mix) {
        EffectChain chain = EffectChain.Validated([EffectSamples.Entry(new SceneExposure(stops)) with { Mix = mix }]).ThrowIfFail();
        Picture input = new Picture.Frame();

        EffectGraph graph = chain.Graph(input, EffectSamples.Context() with { Exposure = -2.5d }, EffectFiles.Create()).Run();

        Assert.Empty(graph.Steps);
        Assert.Same(input, graph.Root);
        Assert.Equal(-2.5d, graph.Context.Exposure);
    }

    // --- [FILES]

    [Fact]
    public async Task RelocatedImageAliasesShareOneReadButEachGradeKeepsItsOwnReference() {
        string resolved = await fixtures.PathAsync("matte.png");
        PixelFrame frame = PixelFrame.Row([System.Numerics.Vector4.One], new PixelContent.Values()).ThrowIfFail();
        string first = Path.Join("old", Path.GetFileName(resolved));
        string second = Path.Join("new", Path.GetFileName(resolved));
        const int Openings = 2;
        int resolutions = 0;
        int reads = 0;
        TaskCompletionSource settled = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<PixelFrame> Read(string path)
            => IO.liftAsync(async () => {
                Assert.Equal(resolved, path);
                Interlocked.Increment(ref reads);
                await settled.Task.WaitAsync(TestContext.Current.CancellationToken);
                return frame;
            });
        IO<string> Resolve(string stored)
            => IO.lift(() => {
                Assert.Contains(stored, [first, second], StringComparer.Ordinal);
                _ = Interlocked.Increment(ref resolutions) == Openings * 2 && settled.TrySetResult();
                return resolved;
            });
        EffectFiles files = EffectFiles.Create(image: Some(Read)) with { Resolve = Resolve };
        EffectChain chain = EffectChain.Validated([
            EffectSamples.Entry(new SceneExposure(-1f)) with { Where = new CoverageSource.Image(Some(first)) },
            EffectSamples.Entry(new SceneExposure(2f)) with { Where = new CoverageSource.Image(Some(second)) },
        ]).ThrowIfFail();

        Task<EffectGraph> OpenAsync() => chain.Graph(new Picture.Frame(), EffectSamples.Context(), files).RunAsync(TestContext.Current.CancellationToken).AsTask();
        EffectGraph[] graphs = await Fixtures.TogetherAsync([.. Enumerable.Repeat(OpenAsync, Openings)]);

        Assert.Equal(1, reads);
        Assert.All(graphs, graph => {
            Assert.Same(frame, graph.Context.Image(first).ThrowIfFail());
            Assert.Same(frame, graph.Context.Image(second).ThrowIfFail());
        });
    }

    public static TheoryData<string, Func<string, IEffect>> Readers { get; } = new() {
        { LutFormat.Cube.Extension, static path => ColorLut.Default with { Lut = Some(path) } },
        { ".png", static path => new MapDisplacement(MapReading.Gradient) { Source = Some(path), Amount = new(0.1f, -0.2f) } },
    };

    [Theory]
    [MemberData(nameof(Readers), DisableDiscoveryEnumeration = true)]
    public async Task AMovedFileThatCannotBeReadIsNamedAsSavedAndAsLookedFor(string extension, Func<string, IEffect> reader) {
        string path = await fixtures.PathAsync($"lost{extension}");
        string reference = Path.Join("looks", Path.GetFileName(path));
        EffectFiles files = EffectFiles.Create() with { Resolve = _ => IO.pure(path) };

        IO<EffectGraph> refused = EffectSamples.Chain(reader(reference)).Graph(new Picture.Frame(), EffectSamples.Context(), files);
        Assert.Equal((reference, path), Assert.IsType<(string, string)>((await Expect.FailReasonAsync(refused, ImagingReason.Unreadable)).Subject));
    }

    [Fact]
    public async Task ALutIsReadAgainOnlyWhenItsTimeOrLengthChangesOrNoChainAskedForIt() {
        string file = await fixtures.PathAsync("curve.spi1d");
        DateTime first = new(2025, 1, 2, 3, 4, 5, DateTimeKind.Utc);
        string relative = Path.GetFileName(file);
        EffectChain loaded = EffectChain.Validated([EffectSamples.Entry(ColorLut.Default with { Lut = Some(relative) }, EffectStage.SceneLight)]).ThrowIfFail();
        EffectFiles files = EffectFiles.Create() with { Resolve = path => IO.pure(Path.Join(Path.GetDirectoryName(file), path)) };
        Picture input = new Picture.Frame();
        EffectContext context = EffectSamples.Context();

        WriteCurve(file, "0.125 0.25 0.5", first);
        Assert.Equal([0.125f, 0.25f, 0.5f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
        WriteCurve(file, "0.25 0.5 0.75", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
        WriteCurve(file, "0.75 0.5 0.25", first.AddMinutes(1));
        Assert.Equal([0.25f, 0.5f, 0.75f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));

        _ = await EffectChain.Empty.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal([0.75f, 0.5f, 0.25f, 1f, 1f, 1f], ReadCurve(await loaded.Graph(input, context, files).RunAsync(TestContext.Current.CancellationToken), relative));
    }

    private static Seq<float> ReadCurve(EffectGraph graph, string path)
        => toSeq(Assert.IsType<ColorTransform.ChannelCurve>(Assert.Single(graph.Context.Lut(path).ThrowIfFail().Steps)).Table.Data.ToArray());

    private static void WriteCurve(string path, string first, DateTime written) {
        File.WriteAllText(path, $"Version 1\nFrom 0 1\nLength 2\nComponents 3\n{{\n{first}\n1 1 1\n}}\n");
        File.SetLastWriteTimeUtc(path, written);
    }

    // --- [SCENE_TIME]

    [Theory]
    [InlineData(1_000_000L, 999_999L)]
    [InlineData(8_000_000_000L, 8_000_000_001L)]
    public void AHoldLastsFromOneMillisecondToEightSeconds(long within, long beyond) {
        Assert.True(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(within), out _, out _));
        _ = Expect.FailedReason(Hold.TryCreate(NodaTime.Duration.FromNanoseconds(beyond), out _, out Fault<ImagingReason>? error), error, ImagingReason.Range);
    }

    [Theory]
    [InlineData(-1L, -1L, 4_294_967_295u)]
    [InlineData(-1_000_000L, -1L, 4_294_967_295u)]
    [InlineData(-1_000_001L, -2L, 4_294_967_294u)]
    [InlineData(4_294_967_296_000_001L, 4_294_967_296L, 0u)]
    public void HeldTimeKeepsWholePeriodsEvenWhenTheSeedWraps(long nanoseconds, long period, uint seed) {
        Hold hold = Hold.Create(NodaTime.Duration.FromMilliseconds(1));
        NodaTime.Duration clock = NodaTime.Duration.FromNanoseconds(nanoseconds);

        Assert.Equal((NodaTime.Duration.FromNanoseconds(period * 1_000_000L), seed), hold.At(clock));
    }

    [Fact]
    public void HeldTimeAlwaysBracketsTheInputWithinOnePeriod()
        => Gen.Int[1, 8_000].Select(Gen.Int[-20_000, 20_000]).Sample(static sample => {
            NodaTime.Duration interval = NodaTime.Duration.FromMilliseconds(sample.Item1);
            NodaTime.Duration time = NodaTime.Duration.FromMilliseconds(sample.Item2);
            Assert.True(Hold.TryCreate(interval, out Hold? hold));
            NodaTime.Duration held = hold.At(time).Held;

            Assert.True(held <= time && time < held + interval);
            Assert.Equal(held + interval, hold.At(time + interval).Held);
        });

    [Theory]
    [InlineData(5d, 2f, 3d, 11d)]
    [InlineData(16383d, 2f, 2d, 3d)]
    [InlineData(16384d, 0f, 600d, 0d)]
    [InlineData(7d, -2f, 5d, -3d)]
    public void ClockScalesSceneTimeBeforeWrappingAt16384Seconds(double clock, float pace, double scene, double expected)
        => Assert.Equal(NodaTime.Duration.FromSeconds(expected), new EffectClock(NodaTime.Duration.FromSeconds(clock), pace)
            .At(EffectSamples.Context() with { Time = Some(NodaTime.Duration.FromSeconds(scene)) }).Held);

    [Fact]
    public void MissingSceneTimeUsesOnlyTheClockOffset()
        => Assert.Equal(NodaTime.Duration.FromSeconds(7.5d), new EffectClock(NodaTime.Duration.FromSeconds(7.5d), 23f).At(EffectSamples.Context()).Held);

    // --- [DIFFERENCES]

    [Fact]
    public void EffectsThatCameWentAndMovedReturnToTheirPlacesBothWays() {
        Effect first = EffectSamples.Entry(new SceneExposure(1f));
        Effect gone = EffectSamples.Entry(new SceneExposure(2f));
        Effect last = EffectSamples.Entry(new SceneExposure(3f));
        Effect added = EffectSamples.Entry(new SceneExposure(4f)) with { Mix = 0.8f };
        EffectChain from = EffectChain.Validated([first, gone, last]).ThrowIfFail();
        EffectChain to = EffectChain.Validated([last, added, first]).ThrowIfFail();

        Differences<EffectChain> change = from.Differences(to);

        Assert.Equal<Effect>(to.Effects, change.Over(from).ThrowIfFail().Effects);
        Assert.Equal<Effect>(from.Effects, change.Without(to).ThrowIfFail().Effects);
    }

    [Fact]
    public void SettingsInsideTheCaseAnEffectIsInReachAThirdGradeByHalf() {
        Effect<Vignette> plain = EffectSamples.Entry<Vignette>(new Vignette.Natural { Reach = 1f });
        EffectChain from = EffectChain.Validated([plain]).ThrowIfFail();
        EffectChain to = EffectChain.Validated([plain with { State = new Vignette.Natural { Reach = 2f }, Mix = 0.5f }]).ThrowIfFail();
        EffectChain third = EffectChain.Validated([plain with { State = new Vignette.Natural { Reach = 3f }, Mix = 0.75f, Blend = BlendingMode.Multiply }]).ThrowIfFail();

        Effect<Vignette> moved = Assert.IsType<Effect<Vignette>>(Assert.Single(from.Differences(to).Over(third, 0.5d).ThrowIfFail().Effects));

        Assert.Equal(new Vignette.Natural { Reach = 3.5f }, moved.State);
        Assert.Equal((0.5f, BlendingMode.Multiply), (moved.Mix.Value, moved.Blend));
    }

    [Fact]
    public void AnUpdateToALookSkipsTheSettingsAPersonChanged() {
        Effect<SceneExposure> light = EffectSamples.Entry(new SceneExposure(1f));
        EffectChain started = EffectChain.Validated([light]).ThrowIfFail();
        EffectChain updated = EffectChain.Validated([light with { State = new SceneExposure(2f), Mix = 0.5f, Blend = BlendingMode.Screen }]).ThrowIfFail();
        EffectChain own = EffectChain.Validated([light with { State = new SceneExposure(-3f), Blend = BlendingMode.Multiply }]).ThrowIfFail();

        EffectChain taken = started.Differences(updated).Except(started.Differences(own)).Over(own).ThrowIfFail();

        Assert.Equal<Effect>([light with { State = new SceneExposure(-3f), Mix = 0.5f, Blend = BlendingMode.Multiply }], taken.Effects);
    }

    [Fact]
    public void FadingAnAddedEffectToNothingKeepsItOnlyWhereSomeoneChangedIt() {
        Effect<SceneExposure> added = EffectSamples.Entry(new SceneExposure(1f)) with { Mix = 0.8f };
        Differences<EffectChain> look = EffectChain.Empty.Differences(EffectChain.Validated([added]).ThrowIfFail());
        EffectChain faded = look.Moved(look.Over(EffectChain.Empty).ThrowIfFail(), 1d, 0.25d).ThrowIfFail();
        EffectChain changed = EffectChain.Validated([added with { State = new SceneExposure(5f) }]).ThrowIfFail();

        Assert.Equal(0.2f, Assert.Single(faded.Effects).Mix.Value);
        Assert.Empty(look.Moved(faded, 0.25d, 0d).ThrowIfFail().Effects);
        Assert.Equal<Effect>([added with { State = new SceneExposure(5f), Mix = 0f }], look.Moved(changed, 1d, 0d).ThrowIfFail().Effects);
    }
}
