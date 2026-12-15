using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProductsTests(Fixtures fixtures) {

    [Fact]
    public async Task ScriptedRefusesAHeadlessDocumentAsUnsupported()
        => Assert.Equal(RhinoReason.Unsupported, (await RhinoHost.Headless(static held => IO.lift(() => Products.Scripted(held))).RequireFailureAsync()).Single<Fault<RhinoReason>>().Reason);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ScriptRunsItsCommandInTheViewedDocumentItNames() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Seq<double> lines = await RhinoHost.RunAsync((
            from view in IO.lift(() => Conversions.Required(doc.Views.Add(nameof(ProductsTests), DefinedViewportProjection.Perspective, new System.Drawing.Rectangle(0, 0, 600, 400), floating: true)))
            from scripted in Products.Script(doc, "-_Line 0,0,0 10,0,0", echo: false, display: None)
            select toSeq(doc.Objects.FindByObjectType(ObjectType.Curve)).Map(static found => ((Curve)found.Geometry).GetLength()).Strict()).OnMainThread);
        Assert.Equal(10d, Assert.Single(lines), RhinoMath.SqrtEpsilon * 10d);
    }
}
