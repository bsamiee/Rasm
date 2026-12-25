using System.Collections.Generic;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using MathNet.Numerics.Statistics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;

namespace Rasm.Imaging.Tone;

// --- [TYPES] ---------------------------------------------------------------------------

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

    private readonly struct Raster<T>(PixelFrame frame, PixelExtent extent, ReadOnlyMemory2D<T> samples, Func<T, Vector4> map, Memory2D<Vector4> output) : IAction2D {
        public void Invoke(int i, int j) {
            long x = (long)At(j, extent.Width, frame.Extent.Width) - frame.Origin.X;
            long y = (long)At(i, extent.Height, frame.Extent.Height) - frame.Origin.Y;
            output.Span[i, j] = x >= 0 && x < frame.Size.Width && y >= 0 && y < frame.Size.Height
                ? map(samples.Span[(int)y, (int)x]) : Vector4.Zero;
        }
    }

    private static readonly ColorEncoding s_linear = ColorMetadata.LinearSrgb.Encoding;
    private static readonly PixelContent s_signal = new PixelContent.Colors(AlphaConvention.Associated, Some(ColorEncoding.Srgb));
    private static readonly PixelExtent s_sampleGrid = PixelExtent.Validated(96, 96).ThrowIfFail();
    private static readonly FrozenDictionary<PlaneRole, DisplayMapping> s_planes = new (DisplayMapping Mapping, PlaneRole[] Roles)[] {
        (new Distance(), [PlaneRole.Depth, PlaneRole.SpecularHitDistance]), (new Distance(Reciprocal: true), [PlaneRole.InverseDepth]),
        (new Normal(), [PlaneRole.Normal]), (new Coordinates(), [PlaneRole.Position]), (new Identifiers(), [PlaneRole.ObjectId, PlaneRole.MaterialId]),
        (new Color(None) { Unstated = s_linear }, [PlaneRole.Albedo, PlaneRole.DiffuseAlbedo, PlaneRole.SpecularAlbedo]),
    }.SelectMany(static row => row.Roles.Select(role => (Role: role, row.Mapping))).ToFrozenDictionary(static row => row.Role, static row => row.Mapping);

    public static DisplayMapping For(PixelFrame frame) => frame.Content switch {
        PixelContent.Colors { Stated: var encoding } => ColorProof(encoding),
        PixelContent.Values => new Coordinates(),
    };

    public static DisplayMapping For(ExrPlane plane)
        => plane.Name.Map(ExrPlane.Component).Bind(PlaneRole.Find).Bind(static role => Optional(s_planes.GetValueOrDefault(role)))
            .IfNone(() => (plane.Components, plane.Content) switch {
                (["Z" or "DEPTH"], _) => new Distance(),
                (["X", "Y", "Z"], _) => new Coordinates(),
                ([var one], PixelContent.Values) => ForChannel(one),
                (_, PixelContent.Colors { Stated: var encoding }) => ColorProof(encoding, s_linear),
                (_, PixelContent.Values) => new Coordinates(),
            });

    public static Scalar ForChannel(string channel, Option<DisplayMapping> layer = default)
        => new(ChannelSource.InputRed, ExrPlane.Component(channel) is "A" or "ALPHA" or "OPACITY"
            || layer.Exists(static display => display is Coordinates { Interval.IsSome: true }) ? Some(new LevelRange(0f, 1f)) : None);

    private static Color ColorProof(Option<ColorEncoding> stated, Option<ColorEncoding> unstated = default)
        => new((stated || unstated).Filter(static source => source.Transfer is Transfer.Linear or Transfer.Pq or Transfer.Hlg or Transfer.Log or Transfer.AcesCc)
            .Map(static _ => ViewTransform.PbrNeutral)) { Unstated = unstated };

    public IO<PixelPass> Preview(PixelFrame frame, PixelExtent bound) {
        PixelExtent extent = frame.Extent.Fitted(bound);
        return this switch {
            Color image => IO.pure(Picture(image, frame, extent)),
            Distance distance => Rasterized(frame.View, DistanceSignal(distance, frame)),
            Normal => Rasterized(frame.View, static sample => NormalSignal(sample.AsVector3())),
            Coordinates coordinates => Rasterized(frame.View, PositionSignal(coordinates, frame)),
            Scalar scalar => Rasterized(frame.View, ScalarSignal(scalar, frame)),
            Identifiers => frame.UInt32Samples.Match(
                Some: identifiers => Rasterized(identifiers, Identity),
                None: () => Rasterized(frame.View, static sample => Identity(sample.X))),
        };

        IO<PixelPass> Rasterized<T>(ReadOnlyMemory2D<T> source, Func<T, Vector4> map)
            => PixelFrame.Filled(extent, s_signal, canvas => IO.lift(() =>
                ParallelHelper.For2D(..extent.Height, ..extent.Width, new Raster<T>(frame, extent, source, map, canvas)))).Map(PixelPass.Of);
    }

    private static PixelPass Picture(Color image, PixelFrame frame, PixelExtent extent) {
        ColorEncoding source = (frame.Content.Encoding || image.Unstated).IfNone(ColorEncoding.Srgb);
        ColorEncoding linear = ColorEncoding.Linear(source.Gamut);
        bool same = frame.Extent == extent && image.Exposure is 0f && image.Formation.IsNone;
        PixelPass pixels = PixelPass.Of(frame);
        return same ? pixels.Converted(source, ColorEncoding.Srgb)
            : Extent(pixels.Converted(source, linear), frame.Extent, extent).Exposed(image.Exposure).Graded(image.Formation
                .Map(view => view.Formed(linear, ColorEncoding.Srgb)).IfNone(() => linear.To(ColorEncoding.Srgb)));
    }

    private static PixelPass Extent(PixelPass pass, PixelExtent source, PixelExtent target)
        => source == target ? pass : new PixelPass.Filtered(pass, new ImageFilter.Scale(target, Sampling.Lanczos));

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
        (double Low, double High)[] ranges = coordinates.Interval.Match<(double Low, double High)[]>(
            Some: static held => [.. Enumerable.Range(0, 3).Select(axis => ((double)held.Low[axis], (double)held.High[axis]))],
            None: () => {
                Vector3[] valid = [.. Samples(frame).Where(Valid).Select(static sample => sample.AsVector3())];
                return [.. Enumerable.Range(0, 3).Select(axis => RangeOf(valid.Select(value => (double)value[axis])))];
            });
        return sample => Valid(sample) ? new Vector4(Level(sample.X, ranges[0]), Level(sample.Y, ranges[1]), Level(sample.Z, ranges[2]), 1f) : Vector4.Zero;
    }

    private static Func<Vector4, Vector4> ScalarSignal(Scalar scalar, PixelFrame frame) {
        int component = scalar.Component.Key % (ChannelSource.SourceRed.Key - ChannelSource.InputRed.Key);
        (double, double) interval = scalar.Interval.Filter(static held => float.IsFinite(held.Low) && held.Low < held.High && float.IsFinite(held.High))
            .Map(static held => ((double)held.Low, (double)held.High)).IfNone(() => RangeOf(Samples(frame).Select(sample => (double)sample[component])));
        return sample => sample[component] switch {
            var value when float.IsFinite(value) => Gray(Level(value, interval)),
            _ => Vector4.Zero,
        };
    }

    private static Vector4 Identity(float value) => value switch {
        0f => Gray(0f),
        > 0f and < float.PositiveInfinity when float.IsInteger(value) => IdColor(BitConverter.SingleToUInt32Bits(value)),
        _ => Vector4.Zero,
    };

    private static Vector4 Identity(uint value) {
        float legacy = value;
        return value is 0u ? Gray(0f) : IdColor((double)legacy == value ? BitConverter.SingleToUInt32Bits(legacy) : value);
    }

    private static Vector4 IdColor(uint code) {
        uint mixed = unchecked((code ^ (code >> 16)) * 0x7FEB352Du);
        uint color = unchecked((mixed ^ (mixed >> 15)) * 0x846CA68Bu);
        Vector3 rgb = new(color & byte.MaxValue, (color >> 8) & byte.MaxValue, (color >> 16) & byte.MaxValue);
        return new Vector4(new Vector3(0.25f) + rgb * (0.75f / byte.MaxValue), 1f);
    }

    private static bool Finite(Vector3 value) => Vector3.AllWhereAllBitsSet(Vector3.IsFinite(value));

    private static Vector4 Gray(float value) => new(value, value, value, 1f);

    private static float Level(double value, (double Low, double High) interval)
        => interval.High > interval.Low ? (float)double.Clamp((value - interval.Low) / (interval.High - interval.Low), 0d, 1d) : 0.5f;

    private static (double Low, double High) RangeOf(IEnumerable<double> values)
        => values.Where(double.IsFinite).ToArray() switch {
            [] => (0d, 0d),
            var ranked => (ArrayStatistics.OrderStatisticInplace(ranked, ranked.Length / 50 + 1),
                ArrayStatistics.OrderStatisticInplace(ranked, ranked.Length - ranked.Length / 50)),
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
            Fail: static _ => []);
    }

    private static int At(int index, int count, int size) => (int)((2L * index + 1L) * size / (2L * count));
}
