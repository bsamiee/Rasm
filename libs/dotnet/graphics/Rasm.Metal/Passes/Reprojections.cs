using System.Numerics;
using MetalPerformanceShaders;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Depth;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using static Rasm.Metal.Pictures.KernelRecord;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reprojections {
    private const double PoseStep = double.Pi / 90d;
    private const int MostPoses = 128;

    internal static Fin<Work> Encode(Reprojection field, PixelExtent extent) {
        return field switch {
            Reprojection.Relight light => Work.Draw((light, extent), extent, Relit),
            Reprojection.Blur blur =>
                Fault.Unless(blur.Interval != NodaTime.Duration.Zero && blur.Discontinuity is > 0f and < float.PositiveInfinity, ImagingReason.Range, blur)
                    .Map(_ => Work.Draw((blur, extent), extent, Exposed)),
            Reprojection.Velocity moved => Work.Transform(moved.Depth, moved, AccumulatedPicture.Moved),
            Reprojection.Flow { Settings: var settings } flow =>
                from valid in Fault.Unless(settings is {
                    Contrast: > 0f and <= 1f, Outlier: > 0f and <= 1f, Steps: > 0 and <= InternalMetalTypes.imaging_flow_most_steps,
                    Tolerance: > 0f and < float.PositiveInfinity, Relative: >= 0f and <= 1f, Cut: >= 0f and <= 1f,
                }, ImagingReason.Range, settings)
                from pictures in Levels(flow.Picture, settings)
                from targets in Levels(flow.Target, settings)
                let pairs = pictures.Zip(targets).Rev().Strict()
                let forward = Descended(settings, pairs)
                let backward = Descended(settings, pairs.Map(static pair => (First: pair.Second, Second: pair.First)))
                from shot in PixelExtent.Validated(1, 1)
                let record = Matching(settings)
                let cut = Kernel(record, ShaderFunction.ImagingFlowCut).Drawn(shot, forward, backward, flow.Picture)
                select (Work)Dispatch(KernelRecord.Of(record).Called(ShaderFunction.ImagingFlowAgreement), [forward, backward, cut]),
            Reprojection.Between between =>
                from valid in Fault.Unless(between.Moment is >= 0f and <= 1f && between.Interval is > 0f and < float.PositiveInfinity, ImagingReason.Range, between)
                let first = between.Forward.IfNone(() => between.Backward.Map(held => ReadAfter(held, -between.Interval))
                    .IfNone(() => Found(between.Picture, between.Next, between.Settings, between.Interval)))
                let second = between.Backward.IfNone(() => between.Forward.Map(held => ReadAfter(held, between.Interval))
                    .IfNone(() => Found(between.Next, between.Picture, between.Settings, -between.Interval)))
                let since = Followed(between.Settings.Reach, between.Moment * between.Interval)
                let until = Followed(between.Settings.Reach, (between.Moment - 1f) * between.Interval)
                from crossing in Choices(first, since)
                from returning in Choices(second, until)
                select (Work)Dispatch(
                    KernelRecord.Of(new Imaging_frame_between {
                        flow = Matching(between.Settings), forward = first.Field, backward = second.Field, interval = between.Interval, moment = between.Moment,
                    }) with { Buffers = [Rows(since, until)] },
                    [between.Picture, between.Next, first.Vectors, second.Vectors, crossing, returning]),
        };

        Imaging_flow Matching(FlowSettings settings)
            => new() {
                contrast = settings.Contrast, outlier = settings.Outlier, reach = (float)settings.Reach, tolerance = settings.Tolerance, relative = settings.Relative, cut = settings.Cut,
                steps = (uint)settings.Steps,
            };

        (Picture Vectors, motion_field Field) Found(Picture picture, Picture target, FlowSettings settings, float seconds)
            => (new Picture.Generated(extent, new Reprojection.Flow(picture, target, settings)), ShadingTypes.motion_field_displacement(seconds));

        static (Picture Vectors, motion_field Field) ReadAfter((Picture Vectors, motion_field Field) held, float seconds)
            => held with { Field = held.Field with { moment = held.Field.moment - seconds } };

        imaging_motion_tiles Followed(ShortSideLength reach, float seconds)
            => CameraTypes.imaging_motion_tiled(new Vector2(float.Min(seconds, 0f), float.Max(seconds, 0f)), (float)reach.Pixels(extent), (uint)extent.Width, (uint)extent.Height);

        Fin<Picture> Choices((Picture Vectors, motion_field Field) motion, imaging_motion_tiles followed)
            => from tiles in Tiles((int)followed.tile)
               from pairs in PixelExtent.Validated(tiles.Width, tiles.Height * CameraTypes.imaging_motion_choice_limit / 2)
               let extremes = Kernel(motion.Field, ShaderFunction.ImagingMotionExtremes).Drawn(tiles, motion.Vectors, KernelRows.Of(followed))
               select Kernel(followed, ShaderFunction.ImagingMotionChoices).Drawn(pairs, extremes);

        Fin<PixelExtent> Tiles(int side) => PixelExtent.Validated((extent.Width - 1) / side + 1, (extent.Height - 1) / side + 1);

        Fin<Seq<(Picture Picture, PixelExtent Extent)>> Levels(Picture source, FlowSettings settings) {
            int reductions = int.Clamp((int)double.Ceiling(double.Log2(double.Max(settings.Reach.Pixels(extent), 1d))), 1, int.Max(1, BitOperations.Log2((uint)extent.ShortSide) - 2));
            return toSeq(Range(0, reductions)).FoldM(Seq((Picture: source, Extent: extent)),
                static (held, _) => PixelExtent.Validated(int.Max(1, held[^1].Extent.Width / 2), int.Max(1, held[^1].Extent.Height / 2))
                    .Map(size => held.Add((new Picture.Filtered(held[^1].Picture, new ImageFilter.Scale(size, Sampling.Linear)), size)))).As();
        }

        Picture Descended(FlowSettings settings, Seq<((Picture Picture, PixelExtent Extent) First, (Picture Picture, PixelExtent Extent) Second)> pairs) {
            PixelKernel matched = Kernel(Matching(settings), ShaderFunction.ImagingFlowMatch);
            return pairs.Fold(Clear, (coarse, pair) => toSeq(Range(0, pair.First.Extent == extent ? 1 : 2)).Fold(coarse, (held, _) =>
                matched.Drawn(pair.First.Extent, pair.First.Picture, pair.Second.Picture, held)));
        }
    }

    // --- [LIGHT]

    private static unsafe IO<Unit> Relit(CommandScope scope, (Reprojection.Relight Light, PixelExtent Extent) pass, MPSImage destination) {
        Reprojection.Relight light = pass.Light;
        Relighting_lamp[] lamps = [.. light.Lamps.Map(static lamp => new Relighting_lamp {
            place = lamp.Place, range = lamp.Range, radiance = lamp.Radiance, angular_radius = lamp.AngularRadius, shadow_distance = lamp.ShadowDistance, rim = lamp.Rim,
        })];
        Relighting record = new() {
            view = light.Camera.Metric(), level = new Vector3(light.PriorIllumination), retained = light.Retained, ambient = light.Ambient, discontinuity = light.Discontinuity,
            shadow_bias = light.ShadowBias, roughness = light.Roughness, lamps = (uint)lamps.Length,
        };
        Present_light present = light.Present.Map(static held => held is PresentLight.Estimated estimated
            ? new Present_light { reach = estimated.Reach, likeness = estimated.Likeness, taps = (uint)estimated.Taps } : default).IfNone(default(Present_light));
        return Planned(scope, nameof(Planners.imaging_relight_plan), pins => new Relit_scene { relighting = record, present = present, lamps = pins.Of<Relighting_lamp>(lamps) },
            pass.Extent, ((uint)relighting_role.picture, destination), ((uint)relighting_role.scene, light.Picture), ((uint)relighting_role.depth, light.Depth),
            ((uint)relighting_role.normals, light.Normal), ((uint)relighting_role.albedo, light.Albedo),
            ((uint)relighting_role.light, light.Present.Bind(static held => held is PresentLight.Stated stated ? Some(stated.Picture) : None)));
    }

    // --- [EXPOSURE]

    private static unsafe IO<Unit> Exposed(CommandScope scope, (Reprojection.Blur Blur, PixelExtent Extent) pass, MPSImage destination) {
        Reprojection.Blur blur = pass.Blur;
        float interval = (float)blur.Interval.TotalSeconds;
        imaging_shutter shutter = blur.Shutter.Parameters();
        Matrix4x4[] poses = Posed(blur.Turned, CameraTypes.imaging_shutter_span(shutter, Vector2.UnitY) / interval);
        imaging_motion_blur record = new() {
            shutter = shutter, motion = ShadingTypes.motion_field_displacement(interval), depth = ShaderTypes.Metered, light = Vector2.UnitY,
            discontinuity = blur.Discontinuity, reach = (float)blur.Radius, taps = (uint)blur.Taps, poses = (uint)poses.Length,
        };
        return Planned(scope, nameof(Planners.imaging_motion_blur_plan), pins => new imaging_motion_blur_scene { blur = record, poses = pins.Of<Matrix4x4>(poses) },
            pass.Extent, ((uint)imaging_motion_blur_role.picture, destination), ((uint)imaging_motion_blur_role.scene, blur.Picture), ((uint)imaging_motion_blur_role.motion, blur.Motion),
            ((uint)imaging_motion_blur_role.depth, blur.Depth), ((uint)imaging_motion_blur_role.behind, blur.Behind));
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

    // --- [PLANS]

    private static unsafe IO<Unit> Planned<T>(
        CommandScope scope, string planner, Func<PinnedMemory, T> record, PixelExtent extent, (uint Role, MPSImage Image) written, params Seq<(uint Role, Option<Picture> Picture)> read)
        where T : unmanaged
        => (from given in read.MapM(row => row.Picture.Traverse(scope.Image).As().Map(image => (row.Role, image)))
            from drawn in scope.Record(planner, record, extent, written, given)
            select drawn).Bracket();
}
