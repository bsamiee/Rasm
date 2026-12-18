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
        (Seq<Step<DisplayModeDescription>> steps, HashMap<ModeKey, ModeValue> keys) =
            TechnicalStyle.Edits(toSeq(TechnicalLine.Items).Map(static line => new TechnicalStyle(line, Some(Color.Black), 1)));
        (Seq<Step<DisplayModeDescription>> sparseSteps, HashMap<ModeKey, ModeValue> sparseKeys) =
            TechnicalStyle.Edits([new(TechnicalLine.Hidden, None, 1), new(TechnicalLine.Intersections, Some(Color.Red), 2)]);
        DisplayModeDefinition basis = new(nameof(TechnicalLine), DisplayModeDescription.TechId) { Steps = steps, Keys = keys };

        return RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(basis, parent =>
            DisplayModes.Temporary(new DisplayModeDefinition(nameof(TechnicalStyle), parent) { Steps = sparseSteps, Keys = sparseKeys },
                id => IO.lift(() => {
                    using DisplayModeDescription actual = DisplayModeDescription.GetDisplayMode(id);
                    Assert.NotNull(actual);
                    DisplayPipelineAttributes lines = actual.DisplayAttributes;
                    Assert.True(lines.ShowHiddenLines);
                    Assert.True(lines.ShowIntersections);
                    Assert.False(lines.ShowEdges);
                    Assert.False(lines.ShowSilhouttes);
                    Assert.False(lines.ShowCreases);
                    Assert.False(lines.ShowSeams);
                })))));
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
