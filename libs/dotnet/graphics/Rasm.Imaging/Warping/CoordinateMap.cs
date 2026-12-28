using System.Numerics;
using MathNet.Numerics.Integration;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record CoordinateMap {
    public sealed record STMap(Picture Coordinates, Sampler Sampler) : CoordinateMap(Sampler);

    public sealed record Offsets(Picture Plane, Matrix4x4 Gain, Sampler Sampler) : CoordinateMap(Sampler);

    public sealed record Gradient(Picture Height, Matrix3x2 Gain, Sampler Sampler) : CoordinateMap(Sampler) {
        public Option<Picture> Plane { get; init; }
        public Option<Picture> Light { get; init; }
        public float Refraction { get; init; } = 1f;
        public float Dispersion { get; init; }
    }

    public sealed record Composed(CoordinateMap First, CoordinateMap Second) : CoordinateMap(First.Sampler) {
        public CoordinateMap First { get; } = First;
    }

    public sealed record Planar(Matrix4x4 Homography, Sampler Sampler) : CoordinateMap(Sampler) {
        public Planar(Matrix3x2 transform, Sampler sampler) : this(new Matrix4x4(transform), sampler) { }

        public static Planar Pinned(FrameQuad quad, PixelExtent source, Sampler sampler)
            => new(quad.Inverse * Matrix4x4.CreateScale(source.Width, source.Height, 1f), sampler);

        public static Planar Unpinned(FrameQuad quad, PixelExtent frame, Sampler sampler)
            => new(Matrix4x4.CreateScale(1f / frame.Width, 1f / frame.Height, 1f) * quad.Homography, sampler);
    }

    public sealed record Reprojection(Projection Output, Projection Input, Quaternion Turn, Sampler Sampler) : CoordinateMap(Sampler) {
        public static Reprojection Panorama(Camera camera, Projection output, PanoramaView view, Sampler sampler) {
            Vector3 up = Vector3.Transform(Vector3.UnitZ, Quaternion.Conjugate(camera.Orientation));
            return new Reprojection(
                output, camera.Lens,
                Quaternion.Conjugate(output.Upright
                    ? view.Rotation * Quaternion.CreateFromYawPitchRoll(0f, float.Atan2(-up.Z, float.Hypot(up.X, up.Y)), float.Atan2(up.X, up.Y))
                    : view.Rotation),
                sampler);
        }
    }

    public sealed record Displaced(Displacement Field, PixelExtent Frame, double Time = 0d, HashSeed Seed = default) : CoordinateMap(Field.Reading) {
        public Displacement Field { get; } = Field;
    }

    public sealed record Shaken(Shake Shake, HashSeed Seed, float Time, Matrix3x2 Motion, Matrix3x2 Placed, Sampler Sampler) : CoordinateMap(Sampler);

    public Sampler Sampler { get; }

    private CoordinateMap(Sampler sampler) => Sampler = sampler;

    internal static Seq<WarpSample> Integrated(GaussLegendreRule rule, Func<double, WarpSample> path)
        => rule.Project((position, weight) => {
            WarpSample sample = path(position);
            return sample with { Gains = sample.Gains * weight };
        });

    internal static Fin<Seq<WarpSample>> Dispersed(GaussLegendreRule rule, LensDistortion lens, double dispersion, int order, Func<LensDistortion, CoordinateMap> map)
        => from valid in Fault.Unless(order is 2 or 4 or 6, ImagingReason.Range, order)
           let panel = rule.On(0d, 1d)
           let nodes = Seq(-1d, 0d).Bind(start => panel.Project((position, weight) => (Shift: position + start, Weight: weight)))
           from samples in nodes.Traverse(node => {
               double delta = node.Shift * dispersion / 4d;
               Vector4 gains = new((float)-node.Shift, (float)(1d - double.Abs(node.Shift)), (float)node.Shift, 1f);
               return LensDistortion.Validated(
                       order is 2 ? lens.K1 + delta : lens.K1, order is 4 ? lens.K2 + delta : lens.K2, lens.P1, lens.P2, order is 6 ? lens.K3 + delta : lens.K3)
                   .Map(shifted => new WarpSample(map(shifted), Vector4.Max(Vector4.Zero, gains) * node.Weight));
           }).As()
           select samples;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Quadrature {
    extension(GaussLegendreRule rule) {
        internal GaussLegendreRule On(double begin, double end)
            => rule.IntervalBegin == begin && rule.IntervalEnd == end ? rule : new GaussLegendreRule(begin, end, rule.Order);

        internal Seq<T> Project<T>(Func<double, float, T> sample)
            => toSeq(Range(0, rule.Order)).Map(index => sample(rule.GetAbscissa(index), (float)rule.GetWeight(index)));

        internal Seq<Vector2> Samples => rule.Project(static (position, weight) => new Vector2((float)position, weight));
    }
}
