using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reprojections {
    private const double PoseStep = double.Pi / 90d;
    private const int MostPoses = 128;

    internal static Fin<PlannedOperation> Stated(MotionBlur blur)
        => Fault.Unless(blur.Interval != NodaTime.Duration.Zero && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
            .Map(_ => PlannedOperation.Of(nameof(Planners.imaging_motion_blur_plan), pins => Exposed(blur, pins), imaging_motion_blur_role.picture, [
                (imaging_motion_blur_role.scene, blur.Picture), (imaging_motion_blur_role.motion, blur.Motion), (imaging_motion_blur_role.depth, blur.Depth), (imaging_motion_blur_role.behind, blur.Behind),
            ]));

    internal static PlannedOperation Stated(DifferenceMap difference)
        => PlannedOperation.Of(nameof(Planners.imaging_difference_plan), new imaging_difference {
            encoding = difference.Encoding.Stored, alignment = difference.Alignment, reach = difference.Reach, pixels_per_degree = difference.PixelsPerDegree,
            region = difference.Region.Map(Statistics.Region).IfNone(default(shading_sample_region)),
        }, imaging_difference_role.picture, [
            (imaging_difference_role.first, difference.First), (imaging_difference_role.second, difference.Second),
            (imaging_difference_role.selection, difference.Selection), (imaging_difference_role.motion, difference.Motion),
        ]);

    internal static PlannedOperation Stated(OpticalFlow flow)
        => PlannedOperation.Of(nameof(Planners.imaging_flow_plan), flow.Settings.Parameters(), imaging_flow_role.forward,
            [(imaging_flow_role.first, flow.Picture), (imaging_flow_role.second, flow.Target)]);

    internal static PlannedOperation Stated(JoinedMotion joined)
        => PlannedOperation.Of(nameof(Planners.imaging_motion_layers_plan), pins => Layered(joined, pins), imaging_motion_role.joined,
            joined.Layers.Map(static (layer, index) => (imaging_motion_role.layer + (uint)index, new PlannedSource(layer.Vectors))));

    internal static PlannedOperation Stated(PictureBetween between)
        => PlannedOperation.Of(nameof(Planners.imaging_frame_between_plan), new imaging_frame_between {
            flow = between.Settings.Parameters(), interval = between.Interval, moment = between.Moment,
            forward = between.Forward.Map(static held => held.Field).IfNone(default(shading_motion_field)), backward = between.Backward.Map(static held => held.Field).IfNone(default(shading_motion_field)),
        }, imaging_flow_role.picture, [
            (imaging_flow_role.first, between.Picture), (imaging_flow_role.second, between.Next),
            (imaging_flow_role.forward, between.Forward.Map(static held => held.Vectors)), (imaging_flow_role.backward, between.Backward.Map(static held => held.Vectors)),
        ]);

    private static unsafe imaging_motion_stack Layered(JoinedMotion joined, PinnedMemory pins)
        => new() {
            layers = pins.Of<imaging_motion_layer>(joined.Layers.Map(static layer => new imaging_motion_layer {
                field = layer.Field, corner = layer.Place.Low.Vector, extent = layer.Place.High.Vector - layer.Place.Low.Vector, share = layer.Share,
                join = layer.Added ? imaging_motion_join.added : imaging_motion_join.over,
            }).ToArray()),
            count = (uint)joined.Layers.Count, seconds = joined.Seconds,
        };

    // --- [EXPOSURE]

    private static unsafe imaging_motion_blur_scene Exposed(MotionBlur blur, PinnedMemory pins) {
        float interval = (float)blur.Interval.TotalSeconds;
        imaging_shutter shutter = blur.Shutter.Parameters();
        Matrix4x4[] poses = Posed(blur.Turned, CameraTypes.imaging_shutter_span(shutter, Vector2.UnitY) / interval);
        return new() {
            blur = new imaging_motion_blur {
                shutter = shutter, motion = ShadingTypes.shading_motion_field_displacement(interval), depth = ShaderTypes.Metered, light = Vector2.UnitY,
                discontinuity = blur.Discontinuity, reach = (float)blur.Radius, taps = (uint)blur.Taps, poses = (uint)poses.Length, seed = blur.Seed.Parameters(),
            },
            poses = pins.Of<Matrix4x4>(poses), origin = blur.Window.Corner, whole = blur.Window.Size,
        };
    }

    private static Matrix4x4[] Posed(Option<(LensProjection.Rectilinear Lens, Quaternion Turn)> turned, Vector2 shares)
        => turned.Match<Matrix4x4[]>(
            Some: held => {
                double angle = 2d * double.Acos(double.Min(double.Abs(held.Turn.W), 1d)) * double.Abs(shares.Y - shares.X);
                int last = int.Clamp((int)double.Ceiling(angle / PoseStep), 1, MostPoses - 1);
                return [.. Enumerable.Range(0, last + 1).Select(index => CameraTypes.imaging_camera_turned(held.Lens.Parameters(),
                    Quaternion.Normalize(Quaternion.Slerp(Quaternion.Identity, held.Turn, float.Lerp(shares.X, shares.Y, (float)index / last)))))];
            },
            None: static () => []);
}
