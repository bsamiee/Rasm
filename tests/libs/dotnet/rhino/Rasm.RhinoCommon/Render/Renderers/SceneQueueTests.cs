using System.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Renderers;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Renderers;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class SceneQueueTests(Fixtures fixtures) {
    [Fact(Timeout = 30_000)]
    public async Task EditingTheAssignedEnvironmentPublishesItsNewColorWithoutReassigningIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        const RenderSettings.EnvironmentUsage Usage = RenderSettings.EnvironmentUsage.Background;
        Atom<int> updates = Atom(0);
        IO<Unit> wake = updates.SwapIO(static count => count + 1).Map(unit);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from sky in use(static () => new SimulatedEnvironment { BackgroundColor = Color.DarkRed })
            from environment in use(() => RenderEnvironment.NewBasicEnvironment(sky, doc))
            from added in IO.lift(() => Assert.True(doc.RenderEnvironments.Add(environment)))
            from settings in use(() => doc.RenderSettings)
            from assigned in IO.lift(() => {
                settings.BackgroundStyle = BackgroundStyle.Environment;
                settings.SetRenderEnvironmentOverride(Usage, @on: true);
                settings.SetRenderEnvironmentId(Usage, environment.Id);
                doc.RenderSettings = settings;
            })
            from active in Calls.Of(() => doc.Views.ActiveView)
            from view in use(() => new ViewInfo(active.ActiveViewport))
            from queue in SceneQueue.Of(doc, view, new QueuePolicy(RespectDisplayAttributes: true, NotifyChanges: true), wake: Some(wake))
            from created in queue.World
            from initial in queue.Take
            let original = Assert.Single(initial.Environments[Usage].ToSeq())
            let colors = new HostEvent<(SceneEnvironment Environment, Color Color)>(nameof(RenderSettings.EnvironmentUsage.Background), publish => HostEvent.Of(updates).Within(_ =>
                from batch in queue.Take
                from received in batch.Environments.Find(Usage).Bind(identity).Traverse(changed => queue.Content(changed.Id).Map(content => {
                    RenderEnvironment held = Assert.Single(content.Environment.ToSeq());
                    using SimulatedEnvironment current = held.SimulateEnvironment(isForDataOnly: false);
                    publish((changed, current.BackgroundColor));
                    return unit;
                })).As()
                select unit))
            from visible in RhinoHost.Observed(colors, IO.lift(() => {
                Assert.Equal(environment.Id, original.Id);
                Field color = Assert.Single(environment.Fields.Cast<Field>(), static field => field.ValueAsObject() is Color4f { R: > 0, G: 0, B: 0 });
                environment.BeginChange(RenderContent.ChangeContexts.Program);
                try {
                    Assert.True(environment.SetParameter(color.Name, new Color4f(0f, 1f, 0f, 1f)));
                } finally {
                    environment.EndChange();
                }
            }))
            from observed in IO.lift(() => {
                Assert.Equal(original.Id, visible.Environment.Id);
                Assert.NotEqual(original.RenderHash, visible.Environment.RenderHash);
                Assert.True(visible.Color.G > visible.Color.R && visible.Color.G > visible.Color.B, visible.Color.ToString());
            })
            select unit)).WaitAsync(TestContext.Current.CancellationToken);
    }
}
