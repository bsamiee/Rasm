using System.Numerics;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reprojections {
    private const double PoseStep = double.Pi / 90d;
    private const int MostPoses = 128;

    internal static Fin<Work> Encode(Reprojection field, PixelExtent extent)
        => field switch {
            Reprojection.Blur blur =>
                Fault.Unless(blur.Interval != NodaTime.Duration.Zero && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
                    .Map(_ => Work.Draw(blur, extent, Exposed)),
            Reprojection.Velocity moved => Work.Transform(moved.Depth, moved, AccumulatedPicture.Moved),
            Reprojection.Flow flow => Matching(flow.Settings).Map(record => Work.Draw(flow, extent, (scope, _, destination) => scope.Record(nameof(Planners.imaging_flow_plan), _ => record,
                (imaging_flow_role.forward, destination), [(imaging_flow_role.first, flow.Picture), (imaging_flow_role.second, flow.Target)]))),
            Reprojection.Joined joined => Work.Draw(joined, extent, Layered),
            Reprojection.Between between => Matching(between.Settings).Map(record => Work.Draw(between, extent, (scope, _, destination) =>
                scope.Record(nameof(Planners.imaging_frame_between_plan), _ => new Imaging_frame_between {
                    flow = record with { halvings = (uint)between.Halvings }, interval = between.Interval, moment = between.Moment,
                    forward = between.Forward.Map(static held => held.Field).IfNone(default(motion_field)), backward = between.Backward.Map(static held => held.Field).IfNone(default(motion_field)),
                }, (imaging_flow_role.picture, destination), [
                    (imaging_flow_role.first, between.Picture), (imaging_flow_role.second, between.Next),
                    (imaging_flow_role.forward, between.Forward.Map(static held => held.Vectors)), (imaging_flow_role.backward, between.Backward.Map(static held => held.Vectors)),
                ]))),
        };

    private static unsafe IO<Unit> Layered(CommandScope scope, Reprojection.Joined joined, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_motion_layers_plan), pins => new imaging_motion_stack {
            layers = pins.Of<imaging_motion_layer>(joined.Layers.Map(static layer => new imaging_motion_layer {
                field = layer.Field, corner = layer.Place.Low.Vector, extent = layer.Place.High.Vector - layer.Place.Low.Vector, share = layer.Share,
                join = layer.Added ? imaging_motion_join.added : imaging_motion_join.over,
            }).ToArray()),
            count = (uint)joined.Layers.Count, seconds = joined.Seconds,
        }, (imaging_motion_role.joined, destination), joined.Layers.Map(static (layer, index) => (imaging_motion_role.layer + (uint)index, new PlannedSource(layer.Vectors))));

    private static Fin<Imaging_flow> Matching(FlowSettings settings)
        => Fault.Unless(settings is { Contrast: > 0f and <= 1f, Outlier: > 0f and <= 1f, Tolerance: > 0f and < float.PositiveInfinity, Relative: >= 0f and <= 1f, Cut: >= 0f and <= 1f },
            ImagingReason.Range, settings).Map(_ => new Imaging_flow {
                contrast = settings.Contrast, outlier = settings.Outlier, reach = (float)settings.Reach, tolerance = settings.Tolerance, relative = settings.Relative, cut = settings.Cut,
                steps = (uint)settings.Steps,
            });

    // --- [EXPOSURE]

    private static IO<Unit> Exposed(CommandScope scope, Reprojection.Blur blur, MPSImage destination)
        => scope.Record(nameof(Planners.imaging_motion_blur_plan), pins => Stated(blur, pins), (imaging_motion_blur_role.picture, destination), [
            (imaging_motion_blur_role.scene, blur.Picture), .. Given(blur).Map(static row => (row.Role, new PlannedSource(row.Picture))),
        ]);

    internal static PlannedOperation Planned(Reprojection.Blur blur, PixelExtent size)
        => PlannedOperation.Asked(nameof(Planners.imaging_motion_blur_plan), pins => Stated(blur, pins), size, imaging_motion_blur_role.picture, [
            imaging_motion_blur_role.scene, .. Given(blur).Filter(static row => row.Picture.IsSome).Map(static row => row.Role),
        ]);

    private static Seq<(imaging_motion_blur_role Role, Option<Picture> Picture)> Given(Reprojection.Blur blur)
        => [(imaging_motion_blur_role.motion, blur.Motion), (imaging_motion_blur_role.depth, blur.Depth), (imaging_motion_blur_role.behind, blur.Behind)];

    private static unsafe imaging_motion_blur_scene Stated(Reprojection.Blur blur, PinnedMemory pins) {
        float interval = (float)blur.Interval.TotalSeconds;
        imaging_shutter shutter = blur.Shutter.Parameters();
        Matrix4x4[] poses = Posed(blur.Turned, CameraTypes.imaging_shutter_span(shutter, Vector2.UnitY) / interval);
        return new() {
            blur = new imaging_motion_blur {
                shutter = shutter, motion = ShadingTypes.motion_field_displacement(interval), depth = ShaderTypes.Metered, light = Vector2.UnitY,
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
                    Quaternion.Normalize(Quaternion.Slerp(Quaternion.Identity, held.Turn, float.Lerp(shares.X, shares.Y, (float)index / last))).AsVector4()))];
            },
            None: static () => []);
}
