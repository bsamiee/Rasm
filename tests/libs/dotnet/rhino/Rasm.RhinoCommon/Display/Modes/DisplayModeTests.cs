using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.Traversals;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Modes;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DisplayModeTests {
    private static readonly ModeKey s_shadowMap = new("Lighting", "ShadowMapType");

    [Fact]
    public Task AStyleReadFromAModeAndLaidBackOnItLeavesEveryStoredRowAsItWas()
        => RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(
            new DisplayModeDefinition(nameof(DisplayModeTests), DisplayModeDescription.RenderedId) { Rows = HashMap<ModeKey, ModeValue>((s_shadowMap, 3)) },
            static id => from before in DisplayModes.Keys(id)
                         from style in DisplayModes.Style(id)
                         from edited in DisplayModes.Edit([id], style)
                         from after in DisplayModes.Keys(id)
                         from verified in IO.lift(() => {
                             Assert.Equal(Some("3"), before.Rows.Find(s_shadowMap));
                             Assert.Equal(before.Rows, after.Rows);
                         })
                         select verified)));

    [Fact]
    public Task AWholeStyleLaidOnAnotherModeReadsBackAsItWas() {
        return RhinoHost.RunAsync(RhinoHost.Native(Seq(
            (Style: DisplayModeDescription.TechId, Base: DisplayModeDescription.WireframeId), (Style: DisplayModeDescription.WireframeId, Base: DisplayModeDescription.TechId),
            (Style: DisplayModeDescription.PenId, Base: DisplayModeDescription.WireframeId), (Style: DisplayModeDescription.AmbientOcclusionId, Base: DisplayModeDescription.WireframeId))
            .IterM(static pair => Compared(pair.Style, pair.Base))));

        static IO<Unit> Compared(Guid source, Guid basis)
            => from style in DisplayModes.Style(source)
               from read in DisplayModes.Temporary(new DisplayModeDefinition(source.ToString("D"), basis) { Style = style }, static id => DisplayModes.Style(id))
               from verified in IO.lift(() => Assert.Empty(Differences.Between(style, read).Rows))
               select verified;
    }

    [Fact]
    public async Task AValueRhinoCannotStoreIsRefusedBeforeAModeIsRegistered() {
        string name = Guid.NewGuid().ToString();

        await Expect.FailReasonAsync(RhinoHost.Native(DisplayModes.Temporary(
            new DisplayModeDefinition(name, DisplayModeDescription.ShadedId) { Rows = HashMap<ModeKey, ModeValue>((s_shadowMap, float.NaN)) }, static _ => unitIO)), RhinoReason.Invalid);

        Assert.DoesNotContain(await RhinoHost.RunAsync(DisplayModes.Catalog), mode => string.Equals(mode.EnglishName, name, StringComparison.Ordinal));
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
