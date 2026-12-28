using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Modes;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DisplayModeTests {
    [Fact]
    public Task ATechnicalStyleClearsInheritedLinesWithoutHidingLinesThatUseObjectColors() {
        ViewportLineStyle black = ViewportLineStyle.Of(Color.Black, 1f);
        ViewportLineStyle cleared = new() { Visible = false };
        ViewportStyle strokes = new() {
            Lines = new() { HiddenLines = black, TechnicalEdges = black, Silhouettes = black, Creases = black, Seams = black, Intersections = black },
        };
        ViewportStyle sparse = new() {
            Lines = new() {
                HiddenLines = new() { Visible = true, ColorSource = ViewportLineSource.Object, Pixels = 1f }, Intersections = ViewportLineStyle.Of(Color.Red, 2f),
                TechnicalEdges = cleared, Silhouettes = cleared, Creases = cleared, Seams = cleared,
            },
            Shading = new() { ParallelLinePixels = Some<byte>(2), ParallelLineSeparation = Some<byte>(3), ParallelLineRotation = 23 },
        };

        return RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(new DisplayModeDefinition(nameof(strokes), DisplayModeDescription.TechId) { Style = strokes }, parent =>
            DisplayModes.Temporary(new DisplayModeDefinition(nameof(sparse), parent) { AsRegistered = true, Style = sparse },
                id => from catalog in DisplayModes.Catalog
                      from rows in DisplayModes.Rows(id)
                      from verified in IO.lift(() => {
                          using DisplayModeDescription actual = Assert.IsType<DisplayModeDescription>(DisplayModeDescription.GetDisplayMode(id));
                          using DisplayModeDescription source = Assert.IsType<DisplayModeDescription>(DisplayModeDescription.GetDisplayMode(parent));
                          DisplayModeInfo entry = Assert.Single(catalog, mode => mode.Id == id);
                          Assert.False(entry.InMenu);
                          Assert.Equal(actual.AllowObjectAssignment, entry.AllowObjectAssignment);
                          Assert.True(source.DisplayAttributes.ShowEdges);
                          Assert.Equal(Seq("1", "2", "3", "23"), Seq("ShadingEffect", "ParallelLineWidth", "ParallelLineSeparation", "ParallelLineRotation")
                              .Choose(name => rows.Find(new ModeKey("Shading", name))));
                          DisplayPipelineAttributes lines = actual.DisplayAttributes;
                          Assert.True(lines.ShowHiddenLines);
                          Assert.True(lines.ShowIntersections);
                          Assert.False(lines.ShowEdges);
                          Assert.False(lines.ShowSilhouttes);
                          Assert.False(lines.ShowCreases);
                          Assert.False(lines.ShowSeams);
                      })
                      select verified))));
    }

    [Theory]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public async Task AnInvalidModeValueCannotReachTheDrawingOrLeaveARegisteredMode(float value) {
        string name = Guid.NewGuid().ToString();
        DisplayModeDefinition mode = new(name, DisplayModeDescription.ShadedId) {
            Style = new() { Painting = new() { Enabled = true, Medium = PaintingMedium.Oil, OilBrush = value } },
        };

        await Expect.FailReasonAsync(RhinoHost.Native(DisplayModes.Temporary(mode, static _ => IO.fail<Unit>(Errors.Cancelled))), RhinoReason.Invalid);

        Assert.DoesNotContain(await RhinoHost.RunAsync(DisplayModes.Catalog), held => string.Equals(held.EnglishName, name, StringComparison.Ordinal));
    }

    [Fact]
    public Task AFailedDrawingTakesItsTemporaryModeAwayAndLeavesTheOneAroundItOutOfTheMenu() {
        DisplayModeDefinition outer = new(nameof(DisplayModeTests), DisplayModeDescription.ShadedId);
        return RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(outer, parent =>
            from drawn in IO.liftVAsync(env => DisplayModes.Temporary(outer with { Base = parent, Name = Guid.NewGuid().ToString() },
                static id => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).RunSafeAsync(env))
            from catalog in DisplayModes.Catalog
            from observed in IO.lift(() => {
                Guid removed = Assert.IsType<Guid>(Expect.FailedReason(drawn, RhinoReason.Declined).Subject);
                Assert.DoesNotContain(catalog, mode => mode.Id == removed);
                Assert.False(Assert.Single(catalog, mode => mode.Id == parent).InMenu);
            })
            select unit)));
    }
}
