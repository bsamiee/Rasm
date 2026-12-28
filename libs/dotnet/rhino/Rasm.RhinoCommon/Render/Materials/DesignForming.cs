using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FinishMaps(UInt128 Identity, Func<PixelExtent, Seq<material_property>, IO<MaterialMaps>> Read);

[Description("A flat sample of a design seen straight on, which fills the picture at a real width")]
public sealed record DesignPicture(UnitsNet.Length Width, PixelExtent Extent) {
    [Description("Without perspective, as for a scale drawing")]
    public bool Orthographic { get; init; }

    [Description("Share of the picture the surface goes on past each edge, so light and shadow there are those of a larger wall")]
    public float Margin { get; init; }

    [Description("Rays through each pixel. Omit for the usual count of a picture on screen. A print shows grain that a screen hides")]
    public Option<uint> Samples { get; init; }

    [Description("One picture on screen. A newer call for the same subject ends this one, which then answers none")]
    public Option<object> Subject { get; init; }
}

[Description("What a graphics processor adds to designs: their maps, pictures and a preview. Everything else about a design works without it")]
public interface IDesignForming {
    IO<FinishMaps> Maps(MaterialFinish finish);

    [Description("The finish on one object, with what stands around it. Read answers a picture of the whole object at the sizes its Extent gives")]
    [SupportedOSPlatform("macos")]
    IO<FinishMaps> Maps(MaterialFinish finish, LaidObject surface);

    [Description("Linear light with coverage in alpha")]
    IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked);

    [Description("Writes one repeat to an EXR while it forms, for repeats too large to hold")]
    IO<Unit> Write(MaterialFinish finish, int texels, Stream stream);

    [Description("What a preview hands surfaces to. It draws a design from the pixels each view shows")]
    IO<ISurfacePainter> Painter(RhinoDoc document);
}
