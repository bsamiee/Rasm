using MathNet.Numerics.Integration;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;
using Rasm.Imaging.Tone;
using Rasm.Metal.Encoding;

namespace Darkroom.Chain;

// --- [TYPES] ---------------------------------------------------------------------------

internal interface IPixelStage<TSelf> where TSelf : IPixelStage<TSelf> {
    public static abstract TSelf Default { get; }

    public static abstract Fin<Option<PixelPass>> Pass(TSelf state, PixelPass input, PassContext context);

    public static virtual Seq<(string Name, Func<TSelf, TSelf> Look)> Looks => [];

    public static virtual Seq<GuideRole> Guides(TSelf state) => [];

    public static virtual StageFiles Files(TSelf state) => new();

    public static virtual PassContext Continued(TSelf state, float mix, PassContext context) => context;
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record StageFiles {
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
}

internal sealed record PassContext(
    PixelExtent Extent, Gamut Working, DisplayDevice Display, Option<OutputDepth> Depth, Transfer Signal, double Exposure,
    Option<Camera> Camera, HashMap<GuideRole, PixelPass> Planes, Option<Duration> Time, Option<SceneLights> Lights, GaussLegendreRule Integration) {
    public bool Rendering { get; init; }
    public HashMap<string, PixelFrame> Images { get; init; }
    public HashMap<string, ColorTransform> Luts { get; init; }
    public bool Formed => Signal is not Transfer.Linear;

    public Option<PixelPass> Guide(GuideRole role) => Planes.Find(role);

    public Fin<PixelFrame> Image(string path) => Images.Find(path).ToFin(Fault.Of(DarkroomReason.Missing, path));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PassReads {
    extension(PixelPass pass) {
        public IO<PixelFrame> Unassociated(PixelExtent extent) =>
            PassEncoder.Rendered(new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()), extent, DarkroomPlugIn.Reported(None));
    }
}
