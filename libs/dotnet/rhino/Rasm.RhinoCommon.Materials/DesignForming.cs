using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DesignPicture(UnitsNet.Length Width, PixelExtent Extent) {
    public Option<LightingSetup> Lighting { get; init; }

    public bool Orthographic { get; init; }

    public float Margin { get; init; }

    public Option<uint> Samples { get; init; }

    public Option<object> Subject { get; init; }

    public Func<PixelFrame, IO<Unit>>? Shown { get; init; }

    public IO<PixelFrame> Draw(MaterialDesign design, Option<RhinoDoc> document = default)
        => from found in DesignMaterial.Resolve(design, document)
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from drawn in forming.Picture(found, this).OffMainThread
           select drawn;
}

public sealed class DesignForming {
    public virtual IO<MaterialLibrary> Library(MaterialDesign design) => MaterialLibrary.For(design);

    public virtual IO<MaterialLibrary> Open(Seq<string> shaderLibraries) => MaterialLibrary.Open(shaderLibraries);

    public virtual Option<IO<ISurfacePainter>> Painter(RhinoDoc document) => None;

    public virtual Option<IO<IRenderer>> Renderer => None;

    public virtual IO<PixelFrame> Picture(MaterialDesign design, DesignPicture asked)
        => (from library in Library(design)
            from program in use(library.Compile(design))
            from maps in program.Bake(new MaterialDomain.Tile(asked.Extent) { Width = Some(asked.Width), Edges = (WrapMode.Clamp, WrapMode.Clamp) }, [MaterialProperty.Color, MaterialProperty.CoatSlope])
            from lit in IO.lift(() => Lit(maps, asked.Lighting))
            select lit).Bracket();

    private static Fin<PixelFrame> Lit(MaterialMaps maps, Option<LightingSetup> lighting) {
        LightingSetup rig = lighting.IfNone(LightingSetup.ThreePoint);
        Vector3 sky = rig.Sky.Light;
        (Vector3 Toward, Vector3 Light)[] lamps = [.. rig.Lamps.Map(static lamp => (lamp.Toward, lamp.Light))];
        Vector3 facing = lighting.IsSome ? Vector3.One : Falling(Vector3.UnitZ);
        return maps.Evaluate(new PixelContent.Colors(AlphaConvention.Straight, ColorEncoding.LinearSrgb), MaterialProperty.Color, [MaterialProperty.CoatSlope],
            (texel, color) => new Vector4(color.AsVector3() * Falling(Vector3.Normalize(new Vector3(-texel.coat_slope.X, texel.coat_slope.Y, 1f))) / facing, color.W));

        Vector3 Falling(Vector3 normal) => lamps.Aggregate(sky, (held, lamp) => held + (float.Max(0f, Vector3.Dot(normal, lamp.Toward)) * lamp.Light));
    }
}
