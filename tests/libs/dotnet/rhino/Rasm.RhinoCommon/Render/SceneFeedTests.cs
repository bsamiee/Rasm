using System.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Engines;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render;

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class SceneFeedTests(Fixtures fixtures) {
    [Fact(Timeout = 30_000)]
    public async Task EditingTheAssignedEnvironmentPublishesItsNewColorWithoutReassigningIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        RenderSettings.EnvironmentUsage usage = RenderSettings.EnvironmentUsage.Background;
        await RhinoHost.RunAsync(RhinoHost.Native(
            from sky in use(static () => new SimulatedEnvironment { BackgroundColor = Color.DarkRed })
            from environment in use(() => RenderEnvironment.NewBasicEnvironment(sky, doc))
            from added in IO.lift(() => Assert.True(doc.RenderEnvironments.Add(environment)))
            from settings in use(() => doc.RenderSettings)
            from assigned in IO.lift(() => {
                settings.SetRenderEnvironmentOverride(usage, true);
                settings.SetRenderEnvironmentId(usage, environment.Id);
                doc.RenderSettings = settings;
            })
            from view in use(() => new ViewInfo(doc.Views.ActiveView.ActiveViewport))
            from updates in atomIO(0)
            from feed in SceneFeed.Of(new FeedSource.Document(doc, view), FeedPolicy.Viewport, Some(updates.SwapIO(static count => count + 1).Map(unit)))
            from created in feed.World
            from initial in feed.Take
            let colors = new HostEvent<Color>(nameof(RenderSettings.EnvironmentUsage.Background), publish => HostEvent.Of(updates).Within(_ =>
                from batch in feed.Take
                from received in batch.Environments.Find(usage).Bind(static id => id).Traverse(id =>
                    from content in feed.Content(id)
                    from read in IO.lift(() => {
                        RenderEnvironment changed = Assert.Single(content.Environment.ToSeq());
                        using SimulatedEnvironment current = changed.SimulateEnvironment(false);
                        publish(current.BackgroundColor);
                    })
                    select unit).As()
                select unit))
            from visible in RhinoHost.Observed(colors, IO.lift(() => {
                Assert.Equal(Some(environment.Id), initial.Environments[usage]);
                Field color = Assert.Single(environment.Fields.Cast<Field>(), static field => field.ValueAsObject() is Color4f { R: > 0, G: 0, B: 0 });
                environment.BeginChange(RenderContent.ChangeContexts.Program);
                try {
                    Assert.True(environment.SetParameter(color.Name, new Color4f(0f, 1f, 0f, 1f)));
                } finally {
                    environment.EndChange();
                }
            }), TimeSpan.FromSeconds(10))
            from observed in IO.lift(() => Assert.True(visible.G > visible.R && visible.G > visible.B, visible.ToString()))
            select unit));
    }
}
