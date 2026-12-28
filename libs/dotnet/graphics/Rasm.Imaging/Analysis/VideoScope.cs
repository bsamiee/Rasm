using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;

namespace Rasm.Imaging.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record VideoScope {
    public sealed record Waveform(PixelExtent Plot, Gamut Working) : VideoScope(Plot, planes: 4);

    public sealed record Vectorscope : VideoScope {
        public YbrConfiguration Ybr { get; }
        public float Magnification { get; }

        public Matrix4x4 ToYpbpr { get; }

        private Vectorscope(PixelExtent plot, YbrConfiguration ybr, float magnification) : base(plot, planes: 1) {
            Configuration signal = new(ybrConfig: ybr);
            (Ybr, Magnification, ToYpbpr) = (ybr, magnification, Gamut.Columns(signal, ColourSpace.Rgb, signal, ColourSpace.Ypbpr));
        }

        public float Reach => 0.5f / Magnification;

        [MethodShape]
        public static Fin<Vectorscope> Validated(PixelExtent plot, YbrConfiguration ybr, float magnification)
            => Fault.Unless(magnification is > 0f and <= float.MaxValue, ImagingReason.Range, magnification).Map(_ => new Vectorscope(plot, ybr, magnification));
    }

    public sealed record Chromaticity(PixelExtent Plot, ColorEncoding Signal) : VideoScope(Plot, planes: 1);

    public PixelExtent Plot { get; init; }
    public int Planes { get; }

    private VideoScope(PixelExtent plot, int planes) => (Plot, Planes) = (plot, planes);
}
