using Rasm.RhinoCommon.UI.Panes;
using Rasm.UI.Editing;
using Rasm.UI.Eto;
using Rasm.UI.Layout;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.UI.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class ViewportAreaTests(Fixtures fixtures) {

    [Fact]
    public async Task FloatingViewTakesARegionStandingInItsOwnWindow() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Option<StageRegion> seated = await RhinoHost.RunAsync(RhinoHost.Native(
            from control in use(static () => new InterfaceControl(TimeProvider.System))
            from view in use(IO.lift(() => doc.Views.Add("Torn", DefinedViewportProjection.Front, new System.Drawing.Rectangle(0, 0, 400, 300), floating: true)), static held => held.Close())
            from area in use(ViewportArea.Open(doc, control.Host, static _ => true, IO.pure(HashMap<Key, Point3d>()), static _ => IO.pure(value: false)))
            from stage in control.Host.Hosted.Stage
            select area.Of(view).Bind(key => stage.Regions.Find(region => region.Key == key))));
        Assert.True(seated.Exists(static region => region.Window.IsSome));
    }
}
