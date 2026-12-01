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

    public static virtual PassContext Continued(TSelf state, float mix, PassContext context) => context;
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record PassContext(
    PixelExtent Extent, Gamut Working, DisplayDevice Display, Option<OutputDepth> Depth, Transfer Signal, double Exposure,
    Option<Camera> Camera, HashMap<GuideRole, PixelPass> Planes, Option<Duration> Time, Option<SceneLights> Lights, GaussLegendreRule Integration) {
    public bool Rendering { get; init; }
    public bool Formed => Signal is not Transfer.Linear;

    public Option<PixelPass> Guide(GuideRole role) => Planes.Find(role);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PassReads {
    extension(PixelPass pass) {
        public IO<PixelFrame> Unassociated(PixelExtent extent) =>
            PassEncoder.Rendered(new PixelPass.Positional(pass, new PositionalOperation.Unpremultiply()), extent, DarkroomPlugIn.Reported(None));
    }
}
