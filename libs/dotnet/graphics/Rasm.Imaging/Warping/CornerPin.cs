using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CornerPin : IEffect<CornerPin> {
    private static readonly Seq<Vector2> s_frame = [Vector2.Zero, Vector2.UnitX, Vector2.One, Vector2.UnitY];

    [Description("Corners of each plane in the picture as shares of it, four at a time around from the top left. They can lie outside it, and planes that share two meet without a seam")]
    public Seq<Vector2> Taken { get; init; } = s_frame;
    [Description("Where the result shows those corners")] public Seq<Vector2> Shown { get; init; } = s_frame;
    public Sampler Sampler { get; init; } = Sampler.Default;

    public static CornerPin Default { get; } = new() { Taken = [new(0.055f, 0f), new(0.945f, 0f), Vector2.One, Vector2.UnitY] };

    public bool Idle => Taken == Shown;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        return from paired in Fault.Unless(!Taken.IsEmpty && Taken.Count % 4 is 0 && Taken.Count == Shown.Count, ImagingReason.Miscounted, (Taken.Count, Shown.Count))
               from planes in toSeq(Range(0, Taken.Count / 4)).Traverse(plane => (Quad(Shown, plane), Quad(Taken, plane))
                   .Apply(static (shown, taken) => (Onto: shown.Inverse, Taken: taken.Homography))).As()
               select new Warp(planes is [var only] ? new WarpMap.Homography(only.Onto * only.Taken) : new WarpMap.Faces(planes)) { Sampler = Sampler }.Result;

        Fin<FrameQuad> Quad(Seq<Vector2> corners, int plane)
            => corners.Skip(4 * plane).Map(context.Extent.Point).Strict() is [var topLeft, var topRight, var bottomRight, var bottomLeft, ..]
                ? FrameQuad.Validated(topLeft, topRight, bottomRight, bottomLeft)
                : Fault.Of(ImagingReason.Miscounted, corners.Count);
    }
}
