using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Tone;

public closed record DisplayMapping {
    public sealed record Color(Option<ViewTransform> Formation, float Exposure = 0f) : DisplayMapping {
        public Option<ColorEncoding> Unstated { get; init; }
    }

    public sealed record Distance(bool Reciprocal = false, bool Logarithmic = true, Option<LevelRange> Interval = default) : DisplayMapping;

    public sealed record Normal : DisplayMapping;

    public sealed record Coordinates(Option<(Vector3 Low, Vector3 High)> Interval = default) : DisplayMapping {
        public bool UseAlpha { get; init; }
    }

    public sealed record Scalar(ChannelSource Component, Option<LevelRange> Interval = default) : DisplayMapping;

    public sealed record Identifiers : DisplayMapping;

    private static readonly ColorEncoding s_linear = ColorEncoding.Srgb with { Transfer = new Transfer.Linear() };
    private static readonly PixelContent s_signal = new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Srgb));
    private static readonly PixelExtent s_sampleGrid = PixelExtent.Validated(96, 96).ThrowIfFail();

    public static DisplayMapping For(PixelFrame frame) => frame.Content switch {
        PixelContent.Colors { Stated: var encoding } => new Color(encoding.Bind(static source => source.Transfer is Transfer.Linear or Transfer.Pq or Transfer.Hlg
            ? Some(ViewTransform.PbrNeutral) : None)),
        PixelContent.Values => new Coordinates(),
    };

    public IO<PixelPass> Preview(PixelFrame frame, PixelExtent bound) {
        PixelExtent extent = frame.Extent.Fitted(bound);
        return this switch {
            Color image => IO.pure(Picture(image, frame, extent)),
            _ => from display in PixelFrame.Filled(extent, s_signal, into => IO.lift(() =>
                 ParallelHelper.For2D(..extent.Height, ..extent.Width, new Raster(frame, extent, Signal(frame), into))))
                 select PixelPass.Of(display),
        };
    }

    private static PixelPass Picture(Color image, PixelFrame frame, PixelExtent extent) {
        ColorEncoding source = (frame.Content.Encoding || image.Unstated).IfNone(ColorEncoding.Srgb);
        ColorEncoding linear = source with { Transfer = s_linear.Transfer };
        bool same = frame.Extent == extent && image.Exposure is 0f && image.Formation.IsNone;
        PixelPass pixels = PixelPass.Of(frame);
        return same ? pixels.Converted(source, ColorEncoding.Srgb)
            : Extent(pixels.Converted(source, linear), frame.Extent, extent).Exposed(image.Exposure).Graded(image.Formation
                .Map(view => view.Formed(linear, ColorEncoding.Srgb)).IfNone(() => linear.To(ColorEncoding.Srgb)));
    }

    private static PixelPass Extent(PixelPass pass, PixelExtent source, PixelExtent target)
        => source == target ? pass : new PixelPass.Filtered(pass, new ImageFilter.Scale(target, Sampling.Lanczos));

    private Func<Vector4, Vector4> Signal(PixelFrame frame) => this switch {
        Color => throw new InvalidOperationException(),
        Distance distance => DistanceSignal(distance, frame),
        Normal => static sample => NormalSignal(sample.AsVector3()),
        Coordinates coordinates => PositionSignal(coordinates, frame),
        Scalar scalar => ScalarSignal(scalar, frame),
        Identifiers => static sample => Identity(sample.X),
    };

    private static Vector4 NormalSignal(Vector3 normal)
        => Finite(normal) && normal != Vector3.Zero
            ? new Vector4(Vector3.Clamp(normal * 0.5f + new Vector3(0.5f), Vector3.Zero, Vector3.One), 1f) : Vector4.Zero;

    private static Func<Vector4, Vector4> DistanceSignal(Distance distance, PixelFrame frame) {
        double Metric(double sample) => distance.Logarithmic ? double.Log2(sample) : sample;
        double DistanceOf(Vector4 sample) => sample.X is > 0f and < float.MaxValue
            ? Metric(distance.Reciprocal ? 1d / sample.X : sample.X) : double.NaN;

        (double Low, double High) interval = distance.Interval.Filter(static held => held.Low > 0f && held.Low < held.High && float.IsFinite(held.High))
            .Map(held => (Metric(held.Low), Metric(held.High))).IfNone(() => RangeOf(Samples(frame).Select(DistanceOf)));
        return sample => DistanceOf(sample) switch {
            var value when double.IsFinite(value) => Gray(1f - Level(value, interval)),
            _ => Vector4.Zero,
        };
    }

    private static Func<Vector4, Vector4> PositionSignal(Coordinates coordinates, PixelFrame frame) {
        bool Valid(Vector4 sample) => Finite(sample.AsVector3()) && (!coordinates.UseAlpha || sample.W > 0f);
        (double Low, double High)[] ranges = coordinates.Interval.Match(
            Some: static held => [.. Enumerable.Range(0, 3).Select(axis => ((double)held.Low[axis], (double)held.High[axis]))],
            None: () => {
                Vector3[] valid = [.. Samples(frame).Where(Valid).Select(static sample => sample.AsVector3())];
                return [.. Enumerable.Range(0, 3).Select(axis => RangeOf(valid.Select(value => (double)value[axis])))];
            });
        return sample => Valid(sample) ? new Vector4(Level(sample.X, ranges[0]), Level(sample.Y, ranges[1]), Level(sample.Z, ranges[2]), 1f) : Vector4.Zero;
    }

    private static Func<Vector4, Vector4> ScalarSignal(Scalar scalar, PixelFrame frame) {
        int component = scalar.Component == ChannelSource.InputGreen || scalar.Component == ChannelSource.SourceGreen ? 1
            : scalar.Component == ChannelSource.InputBlue || scalar.Component == ChannelSource.SourceBlue ? 2
            : scalar.Component == ChannelSource.InputAlpha || scalar.Component == ChannelSource.SourceAlpha ? 3 : 0;
        (double, double) interval = scalar.Interval.Filter(static held => float.IsFinite(held.Low) && held.Low < held.High && float.IsFinite(held.High))
            .Map(static held => ((double)held.Low, (double)held.High)).IfNone(() => RangeOf(Samples(frame).Select(sample => (double)sample[component])));
        return sample => sample[component] switch {
            var value when float.IsFinite(value) => Gray(Level(value, interval)),
            _ => Vector4.Zero,
        };
    }

    private static Vector4 Identity(float value) => value switch {
        0f => new Vector4(0f, 0f, 0f, 1f),
        > 0f and < float.PositiveInfinity when float.IsInteger(value) => IdColor(BitConverter.SingleToUInt32Bits(value)),
        _ => Vector4.Zero,
    };

    private static Vector4 IdColor(uint code) {
        uint mixed = unchecked((code ^ (code >> 16)) * 0x7FEB352Du);
        uint color = unchecked((mixed ^ (mixed >> 15)) * 0x846CA68Bu);
        Vector3 rgb = new(color & byte.MaxValue, (color >> 8) & byte.MaxValue, (color >> 16) & byte.MaxValue);
        return new Vector4(new Vector3(0.25f) + rgb * (0.75f / byte.MaxValue), 1f);
    }

    private static bool Finite(Vector3 value) => float.IsFinite(value.X) && float.IsFinite(value.Y) && float.IsFinite(value.Z);

    private static Vector4 Gray(float value) => new(value, value, value, 1f);

    private static float Level(double value, (double Low, double High) interval)
        => interval.High > interval.Low ? (float)double.Clamp((value - interval.Low) / (interval.High - interval.Low), 0d, 1d) : 0.5f;

    private static (double Low, double High) RangeOf(IEnumerable<double> values)
        => values.Where(double.IsFinite).Order().ToArray() switch {
            [] => (0d, 0d),
            var ranked => (ranked[ranked.Length / 50], ranked[^(ranked.Length / 50 + 1)]),
        };

    private static IEnumerable<Vector4> Samples(PixelFrame frame) {
        int left = (int)long.Clamp(-(long)frame.Origin.X, 0, frame.Size.Width);
        int top = (int)long.Clamp(-(long)frame.Origin.Y, 0, frame.Size.Height);
        int right = (int)long.Clamp((long)frame.Extent.Width - frame.Origin.X, left, frame.Size.Width);
        int bottom = (int)long.Clamp((long)frame.Extent.Height - frame.Origin.Y, top, frame.Size.Height);
        return PixelExtent.Validated(right - left, bottom - top).Match(
            Succ: visible => {
                PixelExtent grid = visible.Fitted(s_sampleGrid);
                return Enumerable.Range(0, grid.Height).SelectMany(row => Enumerable.Range(0, grid.Width).Select(column =>
                    frame.View.Span[top + At(row, grid.Height, visible.Height), left + At(column, grid.Width, visible.Width)]));
            },
            Fail: static _ => Enumerable.Empty<Vector4>());
    }

    private static int At(int index, int count, int size) => (int)((2L * index + 1L) * size / (2L * count));

    private readonly struct Raster(PixelFrame frame, PixelExtent extent, Func<Vector4, Vector4> map, Memory2D<Vector4> output) : IAction2D {
        public void Invoke(int i, int j) {
            long x = (long)At(j, extent.Width, frame.Extent.Width) - frame.Origin.X;
            long y = (long)At(i, extent.Height, frame.Extent.Height) - frame.Origin.Y;
            output.Span[i, j] = x >= 0 && x < frame.Size.Width && y >= 0 && y < frame.Size.Height
                ? map(frame.View.Span[(int)y, (int)x]) : Vector4.Zero;
        }
    }
}
