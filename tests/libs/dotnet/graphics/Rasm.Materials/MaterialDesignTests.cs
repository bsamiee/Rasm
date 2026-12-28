using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialDesignTests : IDisposable {
    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    // --- [EDITS]

    [Fact]
    public async Task AWallOfMixedLotsWithAPaintedRepairAndOneWetnessComesBackFromItsFileUnchanged() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = Directory.CreateTempSubdirectory();
        try {
            MaterialDesign wall = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_clinker, _library).ThrowIfFail();
            MaterialRows lots = wall.Rows("wall", static (ref material_fired_clay stage) => ref stage.units.lots);
            MaterialDesign design = wall.Edit(
                lots.Set(("red", new material_lot { share = 6f }), ("pale", new material_lot { share = 3f }), ("burnt", new material_lot { share = 1f })),
                wall.Rows("wall", static (ref material_fired_clay stage) => ref stage.kiln.lots).Set(
                    ("red", new material_fired_lot { temperature = -20f }), ("pale", new material_fired_lot { temperature = -90f }), ("burnt", new material_fired_lot { temperature = 80f })),
                MaterialEdit.Field("repair", new field_stroke()),
                MaterialEdit.Add("render", MaterialPresets.material_plaster_limewash, StageList.Weathered, on: "wall"),
                MaterialEdit.Add("patched", MaterialPresets.material_layer_fill, StageList.Weathered, on: "wall", with: "render"),
                wall.Control("patched", static (ref material_layer stage) => ref stage.share).Follow("repair"),
                wall.Control("patched", static (ref material_layer stage) => ref stage.thickness).Follow("repair", (0d, 0f), (1d, 0.004f)),
                MaterialEdit.Add("leaks", MaterialPresets.material_leaks_rust, StageList.Weathered),
                MaterialEdit.Add("growth", MaterialPresets.material_growth_algae, StageList.Weathered),
                MaterialEdit.Field("wetness", new field_value { value = new(0.4f), most = 1f }),
                wall.Control("leaks", static (ref material_leaks stage) => ref stage.film).Follow("wetness", (0d, 0f), (1d, 0.0004f)),
                wall.Control("growth", static (ref material_growth stage) => ref stage.cover.soaking).Follow("wetness", (0d, 0f), (0.3d, 0.1f), (1d, 0.8f))).ThrowIfFail();
            string file = Path.Combine(folder.FullName, "wall.json");

            _ = await design.Save(file).RunAsync(token);
            MaterialDesign opened = await MaterialDesign.Open(file, _library).RunAsync(token);

            Assert.Empty(opened.At(folder.FullName).Differences(design.At(folder.FullName)).ThrowIfFail().Rows);
            Assert.Equal([0.6, 0.3, 0.1], lots.Weights(opened).Map(static shares => shares.Rows.Map(static row => row.Part)).IfNone([]), static (expected, actual) => double.Abs(expected - actual) < 1e-6);
            Assert.Equal(2, opened.Followers("wetness").Count);
        } finally {
            folder.Delete(recursive: true);
        }
    }

    [Fact]
    public void ARefusedEditNamesItsControlItsReasonAndItsLimitsAndLeavesTheOthersOut() {
        MaterialDesign design = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_clinker, _library).ThrowIfFail();
        MaterialControl<float> heat = design.Control("wall", static (ref material_fired_clay stage) => ref stage.kiln.temperature);
        MaterialControl<float> heart = design.Control("wall", static (ref material_fired_clay stage) => ref stage.kiln.heart);

        Fault<MaterialReason> refused = Expect.FailedReason(design.Edit(heart.Set(0.5f), heat.Set(9000f)), MaterialReason.Outside);

        Assert.Equal(new MaterialRefusal("formed[0].kiln.temperature") { Limits = (800d, 2000d) }, refused.Subject);
    }

    [Fact]
    public void AControlTakenToAFieldAndBackKeepsItsNumberAndTheFieldsPoints() {
        MaterialDesign design = MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_clinker, _library).ThrowIfFail();
        MaterialControl<float> heart = design.Control("wall", static (ref material_fired_clay stage) => ref stage.kiln.heart);

        Driven<float> following = heart.In(design.Edit(heart.Set(0.25f), MaterialEdit.Field("fuel", new field_value { most = 1f }), heart.Follow("fuel", (0d, 0f), (1d, 0.75f))).ThrowIfFail()).IfNone(0f);
        Driven<float> held = heart.In(design.Edit(MaterialEdit.Field("fuel", new field_value { most = 1f }), heart.Set(following), heart.Hold()).ThrowIfFail()).IfNone(0f);

        Assert.Equal((0.25f, true, false), (following.Value, following.Follows, held.Follows));
        Assert.Equal(0.25f, held.Value);
        Assert.Equal<(double, float)>([(0d, 0f), (1d, 0.75f)], held.Followed.Bind(static field => field.Response.Knots).Map(static knot => (knot.At, knot.Value)));
    }

    [Fact]
    public void AFieldDrivesTheOneMemberItWasGivenAndNoneBesideIt() {
        MaterialDesign skin = MaterialDesign.Of("skin", new material_texture { film = 0.42f, film_ior = 1.33f }, _library).ThrowIfFail();

        MaterialStep driven = skin.Edit(
            MaterialEdit.Field("drying", new field_value { most = 1f }),
            skin.Control("skin", static (ref material_texture stage) => ref stage.film).Follow("drying", (0d, 0.25f), (1d, 0.75f))).ThrowIfFail().Step("skin").IfNone(static () => throw new InvalidOperationException());

        Assert.Equal(["film"], driven.Following("drying"));
        Assert.Equal(Some<Seq<double>>([1.33f]), driven.Lanes("film_ior"));
        Assert.Equal(Some(((int)Marshal.OffsetOf<material_texture>(nameof(material_texture.film)), 1, parameter_scalar.float32)),
            MaterialListing.Current.Place(driven.Stage, "film").Map(static place => (place.Offset, place.Parameter.Lanes, ((MaterialParameter.Valued)place.Parameter).Scalar)));
    }

    // --- [SURFACES]

    [Fact]
    public void ASurfaceUsedTwiceIsLaidOnceAndBeforeWhatReadsIt() {
        MaterialSurface stone = MaterialSurface.Of(new material_texture { ior = 1.5f }).Named("stone");
        MaterialSurface wet = stone.Then(new material_texture { ior = 1.33f }).Named("wet");

        MaterialDesign design = MaterialDesign.Of(stone.Joined(wet, new material_mixture { share = 0.5f }).Named("joined"), _library).ThrowIfFail();

        Assert.Equal(["stone", "wet", "joined"], design.Steps.Map(static step => step.Key));
        Assert.Equal((Some("stone"), Some("wet")), design.Step("joined").Map(static step => (step.Before.Map(static prior => prior.Key), step.Second.Map(static prior => prior.Key))).IfNone(default((Option<string>, Option<string>))));
    }
}
