using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Geometry.Meshes;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;

namespace Rasm.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MeshAtlasRelief {
    extension(MeshAtlas atlas) {
        [Description("The mesh as pictures of the size of this atlas, so stones, distances, water and padding of a texture painted on it cross the borders of its charts")]
        public IO<ReliefMesh> Relief()
            => from extent in IO.lift(PixelExtent.Validated(atlas.Size.Width, atlas.Size.Height))
               from surface in new MeshPlaces.Texels(atlas).Surface(MeshRows.Positions | MeshRows.Normals | MeshRows.Tangents | MeshRows.Charts, MeshSpace.Body)
               from rows in atlas.Continuations()
               from positions in IO.lift(Shown(surface.Positions, extent))
               from normals in IO.lift(Shown(surface.Normals, extent))
               from tangents in IO.lift(Shown(surface.Tangents, extent))
               from charts in IO.lift(PixelFrame.Integers(surface.Charts.AsMemory2D(extent.Height, extent.Width), extent))
               select new ReliefMesh(positions, Picture.Of(charts.As(new PixelContent.Values { Whole = true }))) {
                   Axes = Some((normals, tangents)),
                   Continuations = Some(rows.Continuations).Filter(static held => !held.IsEmpty)
                       .Map(static held => KernelRows.Of(MemoryMarshal.Cast<mesh_continuation, imaging_continuation>(held.Span))),
               };
    }

    private static Fin<Picture> Shown(ReadOnlyMemory<Vector4> texels, PixelExtent extent) => PixelFrame.Row(texels.Span, new PixelContent.Values(), extent.Width).Map(static frame => Picture.Of(frame));
}
