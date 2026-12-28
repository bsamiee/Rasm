using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Designs;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialDesignTests(Fixtures fixtures) : IDisposable {
    private static readonly material_texture s_authored = new() { color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), roughness = 0.25f, ior = 1.75f, film_ior = 1.375f };

    private readonly MaterialLibrary _library = MaterialLibrary.Open().Run();

    public void Dispose() => _library.Dispose();

    [Fact]
    public void ControlsOutsideTheirLimitsAreRefusedByName() {
        Fault<MaterialReason> refused = Expect.FailedReason(MaterialDesign.Of("sheet", s_authored with { ior = 9f }, _library), MaterialReason.Outside);

        Assert.Equal("formed[0].ior", Assert.IsType<MaterialRefusal>(refused.Subject).Place);
    }

    [Fact]
    public void AControlOfOneLaneStatesItsPlaceItsScalarAndItsEnds() {
        MaterialDesign sheet = MaterialDesign.Of("sheet", s_authored, _library).ThrowIfFail();
        MaterialControl<float> film = sheet.Control("sheet", static (ref material_texture stage) => ref stage.film);

        MaterialDesign design = sheet.Edit(MaterialEdit.Field("drying", new field_value { most = 1f }), film.Follow("drying", (0d, 0.25f), (1d, 0.75f))).ThrowIfFail();
        MaterialStep driven = design.Step("sheet").IfNone(static () => throw new InvalidOperationException());
        Driven<float> control = film.In(design).IfNone(0f);

        Assert.Equal(["film"], driven.Following("drying"));
        Assert.Equal(Some(((int)Marshal.OffsetOf<material_texture>(nameof(material_texture.film)), 1, parameter_scalar.float32)),
            MaterialListing.Current.Place(driven.Stage, "film").Map(static place => (place.Offset, place.Parameter.Lanes, ((MaterialParameter.Valued)place.Parameter).Scalar)));
        Assert.Equal<(double, float)>([(0d, 0.25f), (1d, 0.75f)], control.Followed.Bind(static field => field.Response.Knots).Map(static knot => (knot.At, knot.Value)));
    }

    [Fact]
    public void ASurfaceUsedTwiceIsFormedOnceAndBeforeWhatReadsIt() {
        MaterialDesign design = MaterialDesign.Of(
            MaterialEdit.Add("stone", s_authored) + MaterialEdit.Add("joined", default(material_mixture)) + MaterialEdit.Add("wet", s_authored, StageList.With("joined"), on: "stone"),
            _library).ThrowIfFail();

        Assert.Equal(["stone", "wet", "joined"], design.Steps.Choose(static step => step.Name));
    }

    [Fact]
    public async Task ADesignKeepsItsNumberWhereverItsPicturesLieAndANamedStateHasItsOwn() {
        CancellationToken token = TestContext.Current.CancellationToken;
        MaterialDesign held = MaterialDesign.Of("sheet", s_authored, _library).Bind(static sheet => sheet.Edit(
            MaterialEdit.Field("halves", new field_picture { sampling = field_sampling.nearest }),
            MaterialEdit.Set($"halves.{nameof(field_picture.picture)}", PixelFrame.Row([new Vector4(0.25f), new Vector4(0.75f)], new PixelContent.Values()).ThrowIfFail()),
            MaterialEdit.Set("sheet.roughness", 0.75d).In("worn"))).ThrowIfFail();

        MaterialDesign saved = await held.Save(await fixtures.PathAsync("sheet.json")).RunAsync(token);
        UInt128 number = await held.Identity.RunAsync(token);

        Assert.Equal(number, await saved.Identity.RunAsync(token));
        Assert.NotEqual(number, await held.In("worn").ThrowIfFail().Identity.RunAsync(token));
    }
}
