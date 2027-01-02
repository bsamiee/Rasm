using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using System.Text.Json.Nodes;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Testing;
using Xunit;

namespace Rasm.Materials.Tests.Designs;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class MaterialSheets : IDisposable {
    internal MaterialLibrary Library { get; } = MaterialLibrary.Open().Run();
    internal material_texture Texture { get; } = new() { color = Vector128.Create(0.5f, 0.25f, 0.125f, 1f), roughness = 0.25f, ior = 1.75f, film_ior = 1.375f };

    internal MaterialDesign Halved(material_texture texture, Func<MaterialDesign, MaterialEdit> edit)
        => (from sheet in MaterialDesign.Of("sheet", texture, Library)
            from picture in PixelFrame.Row([new Vector4(0.25f), new Vector4(0.75f)], new PixelContent.Values())
            from design in sheet.Edit(MaterialEdit.Field("halves", new field_picture { sampling = field_sampling.nearest }),
                MaterialEdit.Set($"halves.{nameof(field_picture.picture)}", picture), edit(sheet))
            select design).ThrowIfFail();

    public void Dispose() => Library.Dispose();
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MaterialDesignTests(Fixtures fixtures, MaterialSheets sheets) : IClassFixture<MaterialSheets> {
    private const string Measured = "ink.measured";

    private MaterialDesign Printed(double measured)
        => MaterialDesign.Of(MaterialEdit.Add("paper", sheets.Texture) + MaterialEdit.Add("print", MaterialListing.Current.Preset(nameof(material_impression), "offset"), on: "paper"), sheets.Library)
            .Bind(design => design.Edit(MaterialEdit.Set($"print.{Measured}", measured))).ThrowIfFail();

    private static MaterialStep Print(MaterialDesign design) => design.Step("print").IfNone(static () => throw new InvalidOperationException());

    [Fact]
    public async Task ClosingTheDefaultLeavesOtherOwnersAndTheirDesignsUsable() {
        using MaterialLibrary first = await MaterialLibrary.Default.RunTestAsync();
        using MaterialLibrary second = await MaterialLibrary.Default.RunTestAsync();

        first.Dispose();

        MaterialDesign design = MaterialDesign.Of("sheet", sheets.Texture, second).ThrowIfFail();
        using MaterialLibrary sibling = await MaterialLibrary.For(design).RunTestAsync();
        second.Dispose();
        Assert.True(second.IsClosed);
        string text = design.To();
        Assert.All([first, second], closed => Assert.True(closed.Design(text).RequireFailure().HasException<ObjectDisposedException>()));
        using MaterialLibrary retained = await MaterialLibrary.For(design).RunTestAsync();
        Assert.All([sibling, retained, sheets.Library], library => Assert.Equal(design, library.Design(text).ThrowIfFail()));
    }

    [Fact]
    public async Task ClosedLibrariesRefuseNewCallsWhileTheirDesignsAndProgramsAcceptForeignStages() {
        using MaterialLibrary owner = await MaterialLibrary.Open().RunTestAsync();
        MaterialDesign sheet = MaterialDesign.Of("sheet", sheets.Texture, owner).ThrowIfFail();
        MaterialDesign coat = MaterialDesign.Of("coat", sheets.Texture with { roughness = 0.75f }, sheets.Library).ThrowIfFail();
        IO<MaterialProgram> compile = owner.Compile(sheet);
        using MaterialProgram program = await compile.RunTestAsync();

        owner.Dispose();

        Assert.True((await compile.RequireFailureAsync()).HasException<ObjectDisposedException>());
        Assert.True((await owner.Texture(PixelExtent.Validated(1, 1).ThrowIfFail()).RequireFailureAsync()).HasException<ObjectDisposedException>());
        Assert.True(sheet.Lifted(["sheet"]).ThrowIfFail().With(coat).ThrowIfFail().Step("coat").IsSome);
        using MaterialProgram revised = await program.With(coat).RunTestAsync();
        Assert.Equal(coat, revised.Design);
    }

    // --- [CONTROLS]

    [Fact]
    public void ControlsOutsideTheirLimitsAreRefusedByName() {
        Fault<MaterialReason> refused = Expect.FailedReason(MaterialDesign.Of("sheet", sheets.Texture with { ior = 9f }, sheets.Library), MaterialReason.Outside);

        Assert.Equal("formed[0].ior", Assert.IsType<MaterialRefusal>(refused.Subject).Place);
    }

    [Fact]
    public void AControlOfOneLaneStatesItsPlaceItsScalarAndItsEnds() {
        MaterialDesign sheet = MaterialDesign.Of("sheet", sheets.Texture, sheets.Library).ThrowIfFail();
        MaterialControl<float> film = sheet.Control("sheet", static (ref material_texture stage) => ref stage.film);

        MaterialDesign design = sheet.Edit(MaterialEdit.Field("drying", new field_value { most = 1f }), film.Follow("drying", (0d, 0.25f), (1d, 0.75f))).ThrowIfFail();
        MaterialStep driven = design.Step("sheet").IfNone(static () => throw new InvalidOperationException());
        Driven<float> control = film.In(design).IfNone(0f);

        Assert.Equal(["film"], driven.Following("drying"));
        Assert.Equal(Some(((int)Marshal.OffsetOf<material_texture>(nameof(material_texture.film)), 1, parameter_scalar.float32)),
            MaterialListing.Current.Place(driven.Stage, "film").Map(static place => (place.Offset, place.Parameter.Lanes, ((MaterialParameter.Valued)place.Parameter).Scalar)));
        Assert.Equal<(double, float)>([(0d, 0.25f), (1d, 0.75f)], control.Followed.Bind(static field => field.Response.Knots).Map(static knot => (knot.At, knot.Value)));
    }

    // --- [CHOICES]

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void InkMeasurementsSwitchOneAtATimeAndKeepWhatDrivesThem(bool live) {
        MaterialDesign driven = Printed(33d).Edit(MaterialEdit.Field("wear", new field_value { most = 1f }), MaterialEdit.Stated($"print.{Measured}",
            ("field", JsonValue.Create("wear")), ("knots", new JsonArray(new JsonArray(0d, 33d), new JsonArray(1d, 32d))), ("follows", JsonValue.Create(live)))).ThrowIfFail();

        MaterialDesign metal = Switched(driven, "reflectance", on: false).ThrowIfFail();
        MaterialDesign none = Switched(metal, "metal", on: false).ThrowIfFail();
        Seq<Driven<double>> held = Seq(driven, metal, none).Map(static design =>
            Assert.IsType<Field<MaterialDesign, Driven<double>>>(MaterialEditor.Field(Print(design), Measured).ValueUnsafe()).Member.Read(design).IfNone(double.NaN)).Strict();

        Assert.Equal([33d, 32d, 0d], held.Map(static value => value.Value));
        Assert.All(held, value => Assert.Equal((live, held[0].Followed), (value.Follows, value.Followed)));
        Assert.NotEmpty(held[0].Followed);
        _ = Expect.FailedReason(driven.Edit(MaterialEdit.Remove("print")).Bind(bare => Switched(bare, "metal", on: true)), MaterialReason.Absent);

        Fin<MaterialDesign> Switched(MaterialDesign design, string name, bool on)
            => Assert.Single(MaterialEditor.Fields<imaging_ink>(driven, Print(driven), "ink", []).Choose(static row => Optional(row as Field<MaterialDesign, bool>)),
                row => row.Property.Key == MaterialPath.KeyOf("print", $"{Measured}.{name}")).Member.Written(design, on).Bind(changed => MaterialDesign.Read(changed.To(), sheets.Library));
    }

    [Fact]
    public void InkMeasurementsReadByNameAndChangeWhole() {
        MaterialParameter.Choice inks = Assert.IsType<MaterialParameter.Choice>(Print(Printed(33d)).Placed(Measured).ValueUnsafe()?.Parameter);
        string Title(string name) => Assert.Single(inks.Cases, held => string.Equals(held.Name, name, StringComparison.Ordinal)).Title;

        Assert.Equal([$"{Title("reflectance")}, {Title("metal")}", Title("metal"), Title("none"), "64"], Seq(33L, 32L, 0L, 64L).Map(inks.Named));
        Assert.Equal([62L, 1L], Seq(63L, 0L).Map(inks.Next));
        Assert.False(Assert.Single(Printed(1d).Differences(Printed(32d)).ThrowIfFail().Rows).Divides);
    }

    // --- [STAGES]

    [Fact]
    public void ASurfaceUsedTwiceIsFormedOnceAndBeforeWhatReadsIt() {
        MaterialDesign design = MaterialDesign.Of(
            MaterialEdit.Add("stone", sheets.Texture) + MaterialEdit.Add("joined", default(material_mixture)) + MaterialEdit.Add("wet", sheets.Texture, StageList.With("joined"), on: "stone"),
            sheets.Library).ThrowIfFail();

        Assert.Equal(["stone", "wet", "joined"], design.Steps.Choose(static step => step.Name));
    }

    [Fact]
    public async Task ADesignKeepsItsNumberWhereverItsPicturesLieAndANamedStateHasItsOwn() {
        MaterialDesign held = sheets.Halved(sheets.Texture, static _ => MaterialEdit.Set("sheet.roughness", 0.75d).In("worn"));

        MaterialDesign saved = await held.Save(await fixtures.PathAsync("sheet.json")).RunTestAsync();
        UInt128 number = await held.Identity.RunTestAsync();

        Assert.Equal(number, await saved.Identity.RunTestAsync());
        Assert.NotEqual(number, await held.In("worn").ThrowIfFail().Identity.RunTestAsync());
    }
}
