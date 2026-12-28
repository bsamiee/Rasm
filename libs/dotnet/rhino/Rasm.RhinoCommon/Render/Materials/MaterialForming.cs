using System.IO.Hashing;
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
               (texels, properties) => library.Baked(finish.Design, Some(finish.Formed), texels, properties));
}
