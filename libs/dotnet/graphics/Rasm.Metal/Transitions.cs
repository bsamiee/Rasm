using System.Runtime.CompilerServices;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Transitions;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TransitionReading {
    Picture,
    Arrival,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Transitions {
    extension(Transition transition) {
        public NodaTime.Duration Duration(PixelExtent extent) => NodaTime.Duration.FromSeconds(Seconds(transition.Record(0f).scene, extent).ThrowIfFail());

        private effect_transition Record(TransitionMoment moment) {
            shading_color_pixel light = new() { alpha = shading_color_alpha.premultiplied };
            return transition.Parameters(
                Gamut.StandardRgb, light, light, light, moment.Frame, moment.Progress, 0f, transition.Scene.Camera.Iris.Circumradius,
                moment.Motion.Map(static held => held.Field).IfNone(default(shading_motion_field)), moment.Returning.Map(static held => held.Field).IfNone(default(shading_motion_field)));
        }
    }

    private static unsafe Fin<float> Seconds(effect_transition_scene scene, PixelExtent extent)
        => scene.wipe.speed > 0f
            ? GraphicsSession.Export(nameof(Planners.effect_transition_duration)).Map(address => {
                effect_transition_scene wipe = scene;
                return ((delegate* unmanaged[Cdecl]<effect_transition_scene*, float, float, float>)address)(&wipe, extent.Width, extent.Height);
            })
            : scene.timing.seconds;

    extension(Picture first) {
        public Fin<Picture> Into(Picture second, PixelExtent extent, Transition transition, TransitionMoment moment, TransitionReading reading = TransitionReading.Picture)
            => first.Stated(second, extent, transition, moment, [reading is TransitionReading.Arrival ? effect_transition_role.arrival : effect_transition_role.picture])
                .Map(work => work.Plan.Run(extent, Some(work.Version), new KernelOutput.Picture(extent)).Picture());

        public Fin<(Picture Picture, Reading<Seq<ShardPart>> Shards)> ShatteredInto(Picture second, PixelExtent extent, Transition transition, TransitionMoment moment)
            => from pane in Fault.Unless(transition.Geometry.Exists(static geometry => geometry is TransitionShatter), ImagingReason.Unsupported, transition.Geometry)
               from work in first.Stated(second, extent, transition, moment, [effect_transition_role.picture, effect_transition_role.shards, effect_transition_role.poses])
               from room in (work.Plan with { Written = [PlannedOperation.Number(effect_transition_role.shards)] }).Asked(extent)
               let count = checked((int)(room.Bytes / (ulong)Unsafe.SizeOf<effect_transition_shard>()))
               let run = work.Plan.Run(extent, Some(work.Version), new KernelOutput.Picture(extent), KernelOutput.Rows.Of<effect_transition_shard>(count), KernelOutput.Rows.Of<effect_transition_shard_pose>(count))
               select (run.Picture(), (run.Rows(1).Read<effect_transition_shard>(), run.Rows(2).Read<effect_transition_shard_pose>()).Apply(Parts).As());

        private Fin<(PlannedOperation Plan, UInt128 Version)> Stated(Picture second, PixelExtent extent, Transition transition, TransitionMoment moment, Seq<effect_transition_role> written) {
            effect_transition record = transition.Record(moment);
            Seq<TransitionGuide> missing = transition.Missing(moment);
            return from seconds in Seconds(record.scene, extent)
                   from timed in Fault.Unless(moment.Progress is >= 0f and <= 1f, ImagingReason.Range, moment.Progress)
                   from guided in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
                   let timing = record.scene.timing with { seconds = seconds, rate = moment.Rate.IfNone(seconds > 0f ? 1f / seconds : 0f) }
                   let stated = record with { scene = record.scene with { timing = timing } }
                   select (PlannedOperation.Of(nameof(Planners.effect_transition_plan), _ => stated, written, [
                       (effect_transition_role.first, first), (effect_transition_role.second, second),
                       (effect_transition_role.motion, moment.Motion.Map(static held => held.Vectors)), (effect_transition_role.returning, moment.Returning.Map(static held => held.Vectors)),
                       (effect_transition_role.first_depth, moment.Depths.Map(static held => held.First)), (effect_transition_role.second_depth, moment.Depths.Map(static held => held.Second)),
                       (effect_transition_role.guide, moment.Order), (effect_transition_role.density, moment.Density), (effect_transition_role.labels, moment.Labels),
                       (effect_transition_role.transmitted, moment.Transmitted), (effect_transition_role.played, moment.Played),
                   ]), Reliefs.Version(stated));
        }
    }

    private static Seq<ShardPart> Parts(ReadOnlyMemory<effect_transition_shard> shards, ReadOnlyMemory<effect_transition_shard_pose> poses)
        => toSeq(Range(0, shards.Length)).Filter(index => shards.Span[index].radius > 0f).Map(index => {
            effect_transition_shard part = shards.Span[index];
            effect_transition_shard_pose pose = poses.Span[index];
            return new ShardPart(part.body, toSeq(Range(0, (int)part.corners)).Map(corner => part.outline[corner]).Strict(), part.home, part.middle,
                UnitsNet.Length.FromMeters(part.radius), UnitsNet.Length.FromMeters(part.size), part.cracked, part.bears is not 0u,
                NodaTime.Duration.FromSeconds(part.release), UnitsNet.Acceleration.FromMetersPerSecondSquared(part.fall), pose.position, pose.attitude, pose.velocity, pose.spin);
        }).Strict();
}
