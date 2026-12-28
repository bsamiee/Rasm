using System.ComponentModel;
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

[Description("A flat sample of a design seen straight on, which fills the picture at a real width")]
public sealed record DesignPicture(UnitsNet.Length Width, PixelExtent Extent) {
    [Description("Lamps around the middle of the sample, measured in meters with +z toward the camera. Omit for studio lighting")]
    public Option<LightingSetup> Lighting { get; init; }

    [Description("Without perspective, as for a scale drawing")]
    public bool Orthographic { get; init; }

    [Description("Share of the picture the surface goes on past each edge, so light and shadow there are those of a larger wall")]
    public float Margin { get; init; }

    [Description("Rays through each pixel. Omit for the usual count of a picture on screen. A print shows grain that a screen hides")]
    public Option<uint> Samples { get; init; }

    [Description("One picture on screen. A newer call for the same subject cancels this one")]
    public Option<object> Subject { get; init; }

    [Description("Receives each earlier picture as the samples gather. Draw returns the finished one")]
    public Func<PixelFrame, IO<Unit>>? Shown { get; init; }

    [Description("Linear light with coverage in alpha, drawn by what forms designs on this machine. The images of the design are found beside the model or in it")]
    public IO<PixelFrame> Draw(MaterialDesign design, Option<RhinoDoc> document = default)
        => from found in DesignMaterial.Resolve(design, document)
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from drawn in forming.Picture(found, this).OffMainThread
           select drawn;
}

[Description("What forms designs on this machine. It is the processor, as every system can, and one that forms on a graphics processor derives from it")]
public sealed class DesignForming {
    [Description("The library that forms this design here")]
    public virtual IO<MaterialLibrary> Library(MaterialDesign design) => MaterialLibrary.For(design);

    [Description("A library with stages, presets and chains of a caller's own, from the files that hold them")]
    public virtual IO<MaterialLibrary> Open(Seq<string> shaderLibraries) => MaterialLibrary.Open(shaderLibraries);

    [Description("Opens what draws a design in a preview at the pixels each view shows. None without a graphics processor, and a preview then shows formed maps")]
    public virtual Option<IO<ISurfacePainter>> Painter(RhinoDoc document) => None;

    [Description("Draws the pictures and prints a design is to show, for as long as the scope it is opened in. None without a graphics processor")]
    public virtual Option<IO<IRenderer>> Renderer => None;

    [Description("The processor forms a texel for each pixel and shows the color of the surface as its relief turns it to and from the lamps, without shadows, shine or perspective")]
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
