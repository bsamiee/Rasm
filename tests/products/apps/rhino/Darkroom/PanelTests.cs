using Darkroom.Interface;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing.Values;
using Rasm.UI.Mounting;
using Rhino;
using Xunit;

namespace Darkroom.Tests;

[Collection<RenderCollection>]
[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class PanelTests(Fixtures fixtures) {
    [Fact]
    public async Task TheDarkroomCommandFoldsAndReopensTheSameSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        var shown = await RhinoHost.RunAsync(DarkroomPanel.Interface.Show(doc, expand: true).OnMainThread);
        IO<Unit> toggle = Macro.Of(DarkroomPanel.Open).Run(doc);
        HostEvent<SessionState> changes = HostEvent.Of(shown.Session.Changed);

        _ = await RhinoHost.RunAsync(RhinoHost.Observed(
            changes.Choose(static state => state.Layout.Panel == PanelState.Collapsed ? Some(state) : None), toggle, TimeSpan.FromSeconds(10)));
        var folded = await RhinoHost.RunAsync(DarkroomPanel.Interface.Show(doc, expand: false).OnMainThread);
        SessionState resting = await RhinoHost.RunAsync(folded.Session.Shown);
        _ = await RhinoHost.RunAsync(RhinoHost.Observed(
            changes.Choose(static state => state.Layout.Panel == PanelState.Docked ? Some(state) : None), toggle, TimeSpan.FromSeconds(10)));

        Assert.Same(shown.Session, folded.Session);
        Assert.Equal(PanelState.Collapsed, resting.Layout.Panel);
        Assert.Equal(PanelState.Docked, (await RhinoHost.RunAsync(shown.Session.Shown)).Layout.Panel);
    }

    public static TheoryData<float, float> BloomStrengths => new() {
        { 0f, Bloom.Default.Strength },
        { 0.23f, 0.23f },
    };

    [Theory]
    [MemberData(nameof(BloomStrengths))]
    public async Task GlowChangesTheMixAndRevivesOnlyAZeroStrength(float prior, float expected) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        DarkroomState room = Assert.Single(await RhinoHost.RunAsync(DarkroomState.Of(doc).Read.OnMainThread));
        EffectKind<Bloom> kind = Assert.Single(EffectCatalog.Standard.Kinds.OfType<EffectKind<Bloom>>());
        Effect<Bloom> whole = new(Guid.NewGuid(), kind, Bloom.Default with { Strength = prior }) { Mix = 0f };
        Effect<Bloom> local = whole with { Id = Guid.NewGuid(), Where = Coverage.Shadows, Mix = 0.8f };
        EffectChain stack = EffectCatalog.Standard.Initial.Applied(new EffectEdit.Insert(local), new EffectEdit.Insert(whole)).ThrowIfFail();

        DarkroomState changed = LightPoint.Glow.Written(room with { Stack = stack }, Fraction.Half).ThrowIfFail();

        Assert.Equal(Seq(local, whole with { Mix = 0.5f, State = whole.State with { Strength = expected } }),
            toSeq(changed.Stack.Effects.OfType<Effect<Bloom>>()));
    }
}
