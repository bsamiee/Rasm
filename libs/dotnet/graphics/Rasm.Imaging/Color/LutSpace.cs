using System.ComponentModel;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using TinyEXR;

namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LutSpace(ColorEncoding Encoding, ColorTransform Into, ColorTransform Back) {
    private static readonly LogCurve s_allocation = LogCurve.Allocation(float.Log2(Metering.MiddleGray) - 10f, float.Log2(Metering.MiddleGray) + 15f, 0f);

    public static LutSpace Filmic { get; } = Of(Gamut.StandardRgb, s_allocation);

    public static LutSpace AgXLog { get; } = Of(Gamut.StandardRgb, LogCurve.Of(
        s_allocation.Base, s_allocation.LogSideSlope, s_allocation.LogSideOffset, s_allocation.LinSideSlope, s_allocation.LinSideOffset,
        Vector3.Exp(-float.Log(2f) * s_allocation.LogSideOffset / s_allocation.LogSideSlope)));

    private static readonly ColorTransform s_formed = ColorTransform.Of([
        new ColorTransform.Affine(Gamut.EGamut.MatrixTo(Gamut.Rec2020) * Gamut.Rec2020
            .Inset(new(0.32965205f, 0.28051336f, 0.12475368f), Vector3.DegreesToRadians(new(2.13976149f, -1.22827335f, -3.05174246f))).ThrowIfFail().MatrixTo(Gamut.Rec2020)),
        Filmic.Into]);
    private static readonly ColorTransform s_unformed = s_formed.Inverse().ThrowIfFail();

    public static LutSpace Of(ColorEncoding signal) => new(signal, ColorTransform.Of([]), ColorTransform.Of([]));

    public static LutSpace Of(Gamut gamut, LogCurve allocation) => new(ColorEncoding.Linear(gamut), new ColorTransform.Log(allocation), new ColorTransform.Log(allocation, Inverted: true));

    public static LutSpace Rational(Gamut gamut) {
        LogCurve forward = new(2f, Vector3.One, Vector3.Zero, Vector3.One, Vector3.One);
        LogCurve reverse = new(2f, -Vector3.One, Vector3.Zero, -Vector3.One, Vector3.One);
        return new(
            ColorEncoding.Linear(gamut),
            ColorTransform.Of([new ColorTransform.Log(forward), new ColorTransform.Log(reverse, Inverted: true)]),
            ColorTransform.Of([
                new ColorTransform.Log(reverse),
                new ColorTransform.Log(forward, Inverted: true),
                new ColorTransform.Range(None, Some(((float)Half.MaxValue, (float)Half.MaxValue))),
            ]));
    }

    public static LutSpace AgX(Lut3D compensation)
        => new(
            ColorEncoding.Linear(Gamut.EGamut),
            ColorTransform.Of([Filmic.Into, new ColorTransform.Cube(compensation, LutInterpolation.Tetrahedral), Filmic.Back, s_formed]),
            s_unformed);

    public ColorTransform Around(ColorEncoding working, ColorTransform step) => ColorTransform.Of([working.To(Encoding), Into, step, Back, Encoding.To(working)]);

    // --- [BAKING]

    [Description("Colors an operation gives, as a cube over the space with this many nodes a side")]
    public IO<ColorTransform> Baked(IRenderer renderer, int size, Func<Picture, Picture> graded, Gamut working, ColorEncoding target)
        => from nodes in IO.lift(Nodes(size, renderer.Largest))
           from extent in IO.lift(Folded(nodes, renderer.Largest))
           let linear = ColorEncoding.Linear(working)
           let cube = Sampled(extent, nodes, index => {
               (int blue, int plane) = int.DivRem(index, size * size);
               (int green, int red) = int.DivRem(plane, size);
               return new Vector4(red, green, blue, size - 1) / (size - 1);
           })
           let lattice = new Picture.Point(cube, ColorTransform.Of([Back, Encoding.To(linear)]))
           from read in renderer.Rendered(new Picture.Point(graded(lattice), linear.To(target)), extent)
           from table in IO.lift(Lut3D.From(size, Samples(read, nodes), Vector3.Zero, Vector3.One))
           from shaper in Into.Steps.IsEmpty ? IO.pure(Seq<ColorTransform>()) : Shaper(renderer).Map(static curve => Seq(curve))
           select ColorTransform.Of(shaper.Add(new ColorTransform.Cube(table, LutInterpolation.Tetrahedral)));

    private IO<ColorTransform> Shaper(IRenderer renderer)
        => from ends in IO.lift(PixelExtent.Validated(2, 1))
           from bounds in renderer.Rendered(new Picture.Point(Ramp(ends, Vector4.UnitW, Vector4.One), Back), ends)
           from extent in IO.lift(Folded(ushort.MaxValue + 1, renderer.Largest))
           let low = bounds.View.Span[0, 0]
           let high = bounds.View.Span[0, 1]
           from curve in renderer.Rendered(new Picture.Point(Ramp(extent, low, high), Into), extent)
           from table in IO.lift(Lut1D.From(Samples(curve, extent.Width * extent.Height), low.AsVector3(), high.AsVector3()))
           select (ColorTransform)new ColorTransform.ChannelCurve(table);

    private static Fin<int> Nodes(int size, PixelExtent largest)
        => from valid in Fault.Unless(size >= 2, ImagingReason.Range, size)
           let count = (Int128)size * size * size
           from held in Fault.Unless(count <= (long)largest.Width * largest.Height, ImagingReason.Oversize, (size, count))
           select (int)count;

    private static Fin<PixelExtent> Folded(int count, PixelExtent largest)
        => PixelExtent.Validated(int.Min(count, largest.Width), (int)((count + (long)largest.Width - 1) / largest.Width));

    private static Picture Ramp(PixelExtent extent, Vector4 low, Vector4 high) {
        int count = extent.Width * extent.Height;
        return Sampled(extent, count, index => Vector4.Lerp(low, high, (float)index / (count - 1)));
    }

    private static Picture Sampled(PixelExtent extent, int count, Func<int, Vector4> sample)
        => Picture.Of(new PixelFrame(default, extent, extent, new PixelContent.Values(), block => {
            Span<Vector4> texels = MemoryMarshal.Cast<float, Vector4>(block);
            for (int at = 0; at < count; at++)
                texels[at] = sample(at);
            texels[count..].Clear();
        }));

    private static ReadOnlyMemory<float> Samples(PixelFrame frame, int count) {
        float[] samples = GC.AllocateUninitializedArray<float>(3 * count);
        frame.Block[..(4 * count)].AsSpan2D(count, 4)[.., ..3].CopyTo(samples.AsSpan().AsSpan2D(count, 3));
        return samples;
    }
}
