using System.Drawing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Capture;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class SteppedScene {
    internal static Point3d OnBlock { get; } = new(3, 2, 4);

    internal static Point3d OnSlab { get; } = new(-3, -2, 1);

    internal static IO<(Brep Block, Brep Slab)> Solids
        => from block in use(static () => Brep.CreateFromBox(new BoundingBox(1, 1, 2, 5, 3, 4)))
           from slab in use(static () => Brep.CreateFromBox(new BoundingBox(-8, -6, 0, 8, 6, 1)))
           select (block, slab);

    internal static IO<RhinoView> Shown(RhinoDoc doc, Size size)
        => from solids in Solids
           from clay in use(static () => new Material { DiffuseColor = Color.FromArgb(110, 110, 110) })
           from view in RhinoHost.View(doc, nameof(SteppedScene), DefinedViewportProjection.Top, size)
           let port = view.ActiveViewport
           from shaded in use(Calls.Of(static () => DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId)))
           from drawn in IO.lift(() => {
               using ObjectAttributes painted = new() { MaterialSource = ObjectMaterialSource.MaterialFromObject, MaterialIndex = doc.Materials.Add(clay) };
               Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(solids.Block, painted));
               Assert.NotEqual(Guid.Empty, doc.Objects.AddBrep(solids.Slab, painted));
               port.DisplayMode = shaded;
               port.ConstructionGridVisible = false;
               port.ConstructionAxesVisible = false;
               port.WorldAxesVisible = false;
               Assert.True(port.ZoomBoundingBox(new BoundingBox(-8, -6, 0, 8, 6, 4)));
               view.Redraw();
           })
           from settled in MainLoop.Turn
           select view;
}
