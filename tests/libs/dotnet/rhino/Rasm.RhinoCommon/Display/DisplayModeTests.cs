using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DisplayModeTests {
    [Fact]
    public Task ATechnicalStyleClearsInheritedLinesWithoutHidingLinesThatUseObjectColors() {
        (Seq<Step<DisplayModeDescription>> strokes, HashMap<ModeKey, ModeValue> settings) =
            TechnicalStyle.Edits(toSeq(TechnicalLine.Items).Map(static line => new TechnicalStyle(line, Some(Color.Black), 1)));
        (Seq<Step<DisplayModeDescription>> sparse, HashMap<ModeKey, ModeValue> sparseSettings) =
            TechnicalStyle.Edits([new(TechnicalLine.Hidden, None, 1), new(TechnicalLine.Intersections, Some(Color.Red), 2)]);
        DisplayModeAppearance parallel = new ParallelLineShading(WidthInPixels: 2, SeparationInLines: 3, RotationInDegrees: 23).Appearance;
        DisplayModeAppearance appearance = new DisplayModeAppearance(sparse, sparseSettings) + parallel;
        DisplayModeDefinition basis = new DisplayModeDefinition(nameof(TechnicalLine), DisplayModeDescription.TechId).Styled(new(strokes, settings));

        return RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(basis, parent =>
            DisplayModes.Temporary(new DisplayModeDefinition(nameof(TechnicalStyle), parent) { Basis = Some(DisplayModeBasis.Registered) }.Styled(appearance),
                id => from catalog in DisplayModes.Catalog
                      from keys in DisplayModes.Keys(id)
                      from verified in IO.lift(() => {
                          using DisplayModeDescription actual = DisplayModeDescription.GetDisplayMode(id);
                          using DisplayModeDescription source = DisplayModeDescription.GetDisplayMode(parent);
                          Assert.NotNull(actual);
                          Assert.NotNull(source);
                          DisplayModeInfo entry = Assert.Single(catalog.Filter(mode => mode.Id == id));
                          Assert.False(entry.InMenu);
                          Assert.Equal(actual.AllowObjectAssignment, entry.AllowObjectAssignment);
                          Assert.True(source.DisplayAttributes.ShowEdges);
                          Assert.All(parallel.Keys.Keys.ToArray(), key => Assert.Equal(Some(Assert.IsType<ModeValue.Whole>(parallel.Keys[key]).Value),
                              keys.Rows.Find(key).Bind(ModeValue.Number<int>)));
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
            Keys = HashMap<ModeKey, ModeValue>((new(None, nameof(value)), new ModeValue.Real(value))),
        };
        await Expect.FailReasonAsync(RhinoHost.Native(DisplayModes.Temporary(mode, static _ => IO.fail<Unit>(Errors.Cancelled))), RhinoReason.Invalid);
        await RhinoHost.RunAsync(IO.lift(() => {
            using DisplayModeDescription? leaked = DisplayModeDescription.FindByName(name);
            Assert.Null(leaked);
        }).OnMainThread);
    }

    [Fact]
    public async Task AFailedDrawingReleasesItsTemporaryModeWithoutRemovingTheOuterMode() {
        DisplayModeDefinition outer = new(nameof(DisplayModeTests), DisplayModeDescription.ShadedId);
        await RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(outer, parent =>
            from child in IO.liftVAsync(async env => Expect.FailedReason(await DisplayModes.Temporary(
                outer with { Base = parent, Name = Guid.NewGuid().ToString() },
                id => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).RunSafeAsync(env), RhinoReason.Declined))
            let removed = Assert.IsType<Guid>(child.Subject)
            from observed in IO.lift(() => {
                Assert.NotEqual(parent, removed);
                using DisplayModeDescription held = DisplayModeDescription.GetDisplayMode(parent);
                Assert.NotNull(held);
                using DisplayModeDescription? dropped = DisplayModeDescription.GetDisplayMode(removed);
                Assert.Null(dropped);
            })
            select unit)));
    }
}
