using System.Drawing;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class HostTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task FloatingViewsUseTheRequestedPixelExtentWithoutAnExistingSession() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        Size size = new(480, 320);
        Size port = await RhinoHost.RunAsync(RhinoHost.View(doc, nameof(HostTests), DefinedViewportProjection.Top, size)
            .Map(static view => view.MainViewport.Size).OnMainThread);
        Assert.Equal(size, port);
    }

    [Fact]
    public async Task ASelectionWrittenByTheCommandsPlugInRetainsItsMembersWhenReopened() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        string path = await fixtures.PathAsync("selection.3dm");
        const string Name = "Origin";
        await RhinoHost.RunAsync((
            from point in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from saved in Calls.Accepted(() => doc.NamedSelections.Save(Name, [point]))
            from written in RhinoHost.Write(doc, path)
            from file in IO.lift(FilePath.From(path))
            from restored in new DocumentSource.Read(file).Use(open => IO.lift(() => {
                using ObjRef member = Assert.Single(open.NamedSelections.Objects(Name));
                Assert.Equal(point, member.ObjectId);
            }).OnMainThread)
            select unit).OnMainThread);
    }
}
