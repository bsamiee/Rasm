using System.IO.Hashing;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Maps;
using Rasm.Materials.Metal;
using Rasm.Storage.Digests;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialForming {
    public static IO<FinishMaps> Read(MaterialFinish finish)
        => from library in IO.lift(finish.Design.Library)
           from assets in finish.Design.AssetDigest
           select new FinishMaps(
               new XxHash128().Id(typeof(MaterialLibrary).Assembly.ManifestModule.ModuleVersionId).Integer(library.ShaderDigest)
                   .Text(finish.Design.To()).Number(finish.Formed.Meters.ToDouble()).Integer(assets).GetCurrentHashAsUInt128(),
               (texels, properties) => Formed(library, finish, texels, properties));

    private static IO<MaterialMaps> Formed(MaterialLibrary library, MaterialFinish finish, int texels, Seq<material_property> properties)
        => (from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(library.Compile(finish.Design))
            from maps in program.Bake(new MaterialDomain.Tile(extent) { Width = Some(finish.Formed) }, properties)
            select maps).Bracket();
}
