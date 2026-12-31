using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using UnitsNet;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class ChannelSource {
    public static readonly ChannelSource InputRed = new(0);
    public static readonly ChannelSource InputGreen = new(1);
    public static readonly ChannelSource InputBlue = new(2);
    public static readonly ChannelSource InputAlpha = new(3);
    public static readonly ChannelSource SourceRed = new(4);
    public static readonly ChannelSource SourceGreen = new(5);
    public static readonly ChannelSource SourceBlue = new(6);
    public static readonly ChannelSource SourceAlpha = new(7);
}

public sealed record DifferenceGain(float Low, float High) {
    public float Target { get; init; }
    public float Floor { get; init; }

    public static DifferenceGain Fixed(float gain) => new(gain, gain);

    public float Of(PictureDifference measured)
        => float.Clamp(float.Max(measured.Quantile, Floor) switch {
            > 0f and var reach => float.Round(Target / reach, MidpointRounding.ToEven),
            _ => Target > 0f ? High : Low,
        }, Low, High);
}

public sealed record DifferenceAlpha(float Base, float Limit, float Slope) {
    public static DifferenceAlpha Opaque { get; } = new(1f, 1f, 0f);
}

public sealed record OverlayHatch(SignalLight Color, float From, float Pitch, float Opacity) {
    public Angle Normal { get; init; } = Angle.FromDegrees(45d);
    public Fraction Duty { get; init; } = Fraction.Half;
    public Fraction Phase { get; init; }
    public float FilterWidth { get; init; }
}

public closed record PositionalOperation {
    public sealed record Difference(Measurement.Difference From, DifferenceGain Gain) : PositionalOperation {
        public float Midpoint { get; init; } = 0.5f;
        public DifferenceAlpha Alpha { get; init; } = DifferenceAlpha.Opaque;
    }

    public sealed record Overlay(Picture Field, SignalLight Line, Gamut Working) : PositionalOperation {
        public PixelMeasure Of { get; init; } = PixelMeasure.Light;
        public Option<float> Reference { get; init; }
        public float Origin { get; init; }
        public float Spacing { get; init; }
        public float OriginWidth { get; init; } = 1f;
        public float LineWidth { get; init; } = 1f;
        public Option<SignalLight> Above { get; init; }
        public float LineOpacity { get; init; } = 1f;
        public float KeptFrom { get; init; } = float.PositiveInfinity;
        public float Saturation { get; init; } = 1f;
        public float Dim { get; init; } = 1f;
        public Option<OverlayHatch> Hatch { get; init; }
    }

    public sealed record Matte(Picture Table) : PositionalOperation {
        public static Fin<Picture> Of(Picture ids, Map<ushort, Vector3> colors)
            => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(Picture (size) => {
                Vector4[] entries = new Vector4[size.Width * size.Height];
                foreach ((ushort id, Vector3 color) in colors) entries[id] = new Vector4(color, 1f);
                return new Picture.Positional(ids, new Matte(Picture.Of(new PixelFrame(default, size, size, new PixelContent.Values(), entries))));
            });
    }

    public sealed record ColorFill(Vector4 Color, BlendingMode Mode, BlendingSpace Space, uint Seed = 0u) : PositionalOperation;
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record Channels(Picture Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    public sealed record AlphaConversion(AlphaConvention Convention) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}
