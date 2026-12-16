using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Viewport;

public sealed class NamedViewsTests(Fixtures fixtures) {

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task RestoringWithTheSavedAspectSizesTheViewToTheSavedFrustumAspect() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        StateName name = StateName.Validated(nameof(RestoringWithTheSavedAspectSizesTheViewToTheSavedFrustumAspect)).ThrowIfFail();
        (double saved, double initial, double shown, int height) = await RhinoHost.RunAsync((
            from wide in IO.lift(() => doc.Views.Add("Wide", DefinedViewportProjection.Perspective, new Rectangle(0, 0, 480, 240), floating: true))
            from tall in IO.lift(() => doc.Views.Add("Tall", DefinedViewportProjection.Perspective, new Rectangle(0, 0, 320, 480), floating: true))
            let savedAspect = wide.ActiveViewport.FrustumAspect
            let initialAspect = tall.ActiveViewport.FrustumAspect
            from stored in NamedStates.Apply(doc, [new NamedViewState(name, new ViewportTarget.Serial(wide.RuntimeSerialNumber))])
            from restored in NamedStates.Apply(doc, [
                new NamedViewRestore(name, new ViewportSet.One(new ViewportTarget.Serial(tall.RuntimeSerialNumber)), new RestorePacing.Immediate(MatchAspect: true)),
            ])
            select (savedAspect, initialAspect, tall.ActiveViewport.FrustumAspect, tall.ActiveViewport.Size.Height)).OnMainThread);
        Assert.True(Math.Abs(saved - initial) > saved / height);
        Assert.Equal(saved, shown, saved / height);
    }
}
