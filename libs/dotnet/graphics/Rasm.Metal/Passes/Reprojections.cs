using System.Numerics;
using MetalPerformanceShaders;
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
            Reprojection.Relight light => Work.Draw(light, extent, Relit),
            Reprojection.Blur blur =>
                Fault.Unless(blur.Interval != NodaTime.Duration.Zero && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
                    .Map(_ => Work.Draw(blur, extent, Exposed)),
            Reprojection.Velocity moved => Work.Transform(moved.Depth, moved, AccumulatedPicture.Moved),
            Reprojection.Flow flow => Matching(flow.Settings).Map(record => Work.Draw(flow, extent, (scope, _, destination) => scope.Record(nameof(Planners.imaging_flow_plan), _ => record,
                (imaging_flow_role.forward, destination), [(imaging_flow_role.first, flow.Picture), (imaging_flow_role.second, flow.Target)]))),
            Reprojection.Between between => Matching(between.Settings).Map(record => Work.Draw(between, extent, (scope, _, destination) =>
                scope.Record(nameof(Planners.imaging_frame_between_plan), _ => new Imaging_frame_between {
                    flow = record with { halvings = (uint)between.Halvings }, interval = between.Interval, moment = between.Moment,
                    forward = between.Forward.Map(static held => held.Field).IfNone(default(motion_field)), backward = between.Backward.Map(static held => held.Field).IfNone(default(motion_field)),
                }, (imaging_flow_role.picture, destination), [
                    (imaging_flow_role.first, between.Picture), (imaging_flow_role.second, between.Next),
                    (imaging_flow_role.forward, between.Forward.Map(static held => held.Vectors)), (imaging_flow_role.backward, between.Backward.Map(static held => held.Vectors)),
                ]))),
        };

    private static Fin<Imaging_flow> Matching(FlowSettings settings)
        => Fault.Unless(settings is { Contrast: > 0f and <= 1f, Outlier: > 0f and <= 1f, Tolerance: > 0f and < float.PositiveInfinity, Relative: >= 0f and <= 1f, Cut: >= 0f and <= 1f },
            ImagingReason.Range, settings).Map(_ => new Imaging_flow {
                contrast = settings.Contrast, outlier = settings.Outlier, reach = (float)settings.Reach, tolerance = settings.Tolerance, relative = settings.Relative, cut = settings.Cut,
                steps = (uint)settings.Steps,
            });

    // --- [LIGHT]

    private static unsafe IO<Unit> Relit(CommandScope scope, Reprojection.Relight light, MPSImage destination) {
        Relighting_lamp[] lamps = [.. light.Lamps.Map(static lamp => new Relighting_lamp {
            place = lamp.Place, range = lamp.Range, radiance = lamp.Radiance, angular_radius = lamp.AngularRadius, shadow_distance = lamp.ShadowDistance, rim = lamp.Rim,
        })];
        Relighting record = new() {
            view = light.Camera.Metric(), level = new Vector3(light.PriorIllumination), retained = light.Retained, ambient = new Vector3(light.Ambient), discontinuity = light.Discontinuity,
            shadow_bias = light.ShadowBias, roughness = light.Roughness, lamps = (uint)lamps.Length,
        };
        Present_light present = light.Present.Map(static held => held is PresentLight.Estimated estimated
            ? new Present_light { reach = estimated.Reach, likeness = estimated.Likeness, taps = (uint)estimated.Taps } : default).IfNone(default(Present_light));
        return scope.Record(nameof(Planners.imaging_relight_plan), pins => new Relit_scene { relighting = record, present = present, lamps = pins.Of<Relighting_lamp>(lamps) },
            (relighting_role.picture, destination), [
                (relighting_role.scene, light.Picture), (relighting_role.depth, light.Depth), (relighting_role.normals, light.Normal), (relighting_role.albedo, light.Albedo),
                (relighting_role.light, light.Present.Bind(static held => held is PresentLight.Stated stated ? Some(stated.Picture) : None)),
            ]);
    }

    // --- [EXPOSURE]

    private static unsafe IO<Unit> Exposed(CommandScope scope, Reprojection.Blur blur, MPSImage destination) {
        float interval = (float)blur.Interval.TotalSeconds;
        imaging_shutter shutter = blur.Shutter.Parameters();
        Matrix4x4[] poses = Posed(blur.Turned, CameraTypes.imaging_shutter_span(shutter, Vector2.UnitY) / interval);
        imaging_motion_blur record = new() {
            shutter = shutter, motion = ShadingTypes.motion_field_displacement(interval), depth = ShaderTypes.Metered, light = Vector2.UnitY,
            discontinuity = blur.Discontinuity, reach = (float)blur.Radius, taps = (uint)blur.Taps, poses = (uint)poses.Length, seed = blur.Seed.Parameters(),
        };
        return scope.Record(nameof(Planners.imaging_motion_blur_plan), pins => new imaging_motion_blur_scene { blur = record, poses = pins.Of<Matrix4x4>(poses) },
            (imaging_motion_blur_role.picture, destination), [
                (imaging_motion_blur_role.scene, blur.Picture), (imaging_motion_blur_role.motion, blur.Motion), (imaging_motion_blur_role.depth, blur.Depth), (imaging_motion_blur_role.behind, blur.Behind),
            ]);
    }

    private static Matrix4x4[] Posed(Option<(Projection.Rectilinear Lens, Quaternion Turn)> turned, Vector2 shares)
        => turned.Match<Matrix4x4[]>(
            Some: held => {
                double angle = 2d * double.Acos(double.Min(double.Abs(held.Turn.W), 1d)) * double.Abs(shares.Y - shares.X);
                int last = int.Clamp((int)double.Ceiling(angle / PoseStep), 1, MostPoses - 1);
                return [.. Enumerable.Range(0, last + 1).Select(index => CameraTypes.imaging_camera_turned(held.Lens.Parameters(),
                    Quaternion.Normalize(Quaternion.Slerp(Quaternion.Identity, held.Turn, float.Lerp(shares.X, shares.Y, (float)index / last))).AsVector4()))];
            },
            None: static () => []);
}
