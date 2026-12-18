using System.Drawing;
using Rasm.RhinoCommon.Documents.Events;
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
    private const RenderSettings.EnvironmentUsage Usage = RenderSettings.EnvironmentUsage.Background;

    private static HostEvent<(SceneEnvironment Environment, Color Color)> Colors(SceneFeed feed, HostEvent<int> changes)
        => new(nameof(RenderSettings.EnvironmentUsage.Background), publish => changes.Within(_ =>
            from batch in feed.Take
            from received in batch.Environments.Find(Usage).Bind(identity).Traverse(changed =>
                feed.Content(changed.Id).Map(content => {
                    RenderEnvironment held = Assert.Single(content.Environment.ToSeq());
                    using SimulatedEnvironment current = held.SimulateEnvironment(isForDataOnly: false);
                    publish((changed, current.BackgroundColor));
                    return unit;
                })).As()
            select unit));

    [Fact(Timeout = 30_000)]
    public async Task EditingTheAssignedEnvironmentPublishesItsNewColorWithoutReassigningIt() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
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
            from view in use(() => new ViewInfo(doc.Views.ActiveView.ActiveViewport))
            from updates in atomIO(0)
            let changes = HostEvent.Of(updates)
            from feed in SceneFeed.Of(new FeedSource.Document(doc, view), FeedPolicy.Viewport, Some(updates.SwapIO(static count => count + 1).Map(unit)))
            from created in feed.World
            from initial in feed.Take
            let original = Assert.Single(initial.Environments[Usage].ToSeq())
            let colors = Colors(feed, changes)
            from visible in RhinoHost.Observed(colors, IO.lift(() => {
                Assert.Equal(environment.Id, original.Id);
                Field color = Assert.Single(environment.Fields.Cast<Field>(), static field => field.ValueAsObject() is Color4f { R: > 0, G: 0, B: 0 });
                environment.BeginChange(RenderContent.ChangeContexts.Program);
                try {
                    Assert.True(environment.SetParameter(color.Name, new Color4f(0f, 1f, 0f, 1f)));
                } finally {
                    environment.EndChange();
                }
            }), TimeSpan.FromSeconds(10))
            from observed in IO.lift(() => {
                Assert.Equal(original.Id, visible.Environment.Id);
                Assert.NotEqual(original.RenderHash, visible.Environment.RenderHash);
                Assert.True(visible.Color.G > visible.Color.R && visible.Color.G > visible.Color.B, visible.Color.ToString());
            })
            select unit)).WaitAsync(TestContext.Current.CancellationToken);
    }
}
