using Rasm.Materials;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeasuredColors {
    extension(Seq<MeasuredObject> walls) {
        public IO<ColorScale> Show(RhinoDoc document, material_property property, ColorScale colors, int lane = 0, float radius = 0f)
            => from drawn in walls.Colored(property, colors, lane, radius)
               from shown in new ViewConduit {
                   Binding = new ConduitBinding(document, new ViewportSet.Every(ViewTypeFilter.All, Details: true)),
                   PostDrawObjects = [new StageDrawing(Seq(drawn.Figure))],
               }.Enable(new Redraw.AllViews(Deferred: true))
               select drawn.Colors;

        public IO<(ColorScale Colors, Figure Figure)> Colored(material_property property, ColorScale colors, int lane = 0, float radius = 0f)
            => MaterialBake.InBackground(
                from plain in IO.lift(() => walls.Map((wall, index) => wall.Surface.Lane(property, lane, radius)
                    .ToFin(Fault.Of(RhinoReason.Missing, (property, lane, radius), index)).Map(values => new MeasuredTexture(values, colors))).Traverse(identity).As())
                let fitted = colors.Fitted(plain.Choose(static texture => texture.Domain).Strict())
                from figures in walls.Zip(plain).Strict().MapM(row =>
                    from mesh in Scopes.Acquired(Calls.Copied(row.First.Mesh, static copy => ignore(copy.Faces.DeleteFaces(
                        [.. Enumerable.Range(0, copy.Faces.Count).Where(face => copy.TextureCoordinates[copy.Faces[face].A].X < 0f)]))))
                    from shaded in (row.Second with { Colors = fitted }).On(mesh)
                    select (Figure)new Figure.Held(new DrawState { ModelTransform = row.First.Placement }, [shaded]))
                select (fitted, (Figure)new Figure.Held(new DrawState { ZBiasMode = ZBiasMode.TowardsCamera }, figures)));
    }
}
