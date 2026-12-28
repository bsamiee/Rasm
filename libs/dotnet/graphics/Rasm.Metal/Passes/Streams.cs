using System.Collections.Concurrent;
using System.IO.Hashing;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Warping;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LiveSignal(GraphicsStream stream) : IDisposable {
    private (int Number, UInt128 Digest) _shown;
    private Option<TextureLease> _picture;

    internal GraphicsStream Stream => stream;

    internal (int Gone, bool Same) Passed(int number, UInt128 digest) {
        ((int before, UInt128 looked), _shown) = (_shown, (number, digest));
        return (number - before, digest == looked);
    }

    internal Fin<TextureLease> Picture(TexturePool pool, PixelExtent extent)
        => _picture.Filter(held => held.Shape.Extent == extent).Match(Some: Fin.Succ, None: () => pool.Leased(extent, channels: 4, TargetKind.Written).Map(made => {
            _picture.Iter(static held => held.Dispose());
            _picture = made;
            return made;
        })).Bind(static held => held.Retain().ToFin(Fault.Of(MetalReason.Missing, nameof(LiveSignal))));

    public void Dispose() {
        stream.Dispose();
        _picture.Iter(static held => held.Dispose());
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Streams {
    internal static Work Shown(StreamFrame frame, PixelExtent extent, bool keeps, bool stable)
        => new Work.Render(
            hash => hash.Appended((new XxHash128().Integer(frame.Key), []), (frame.Picture, extent, frame switch {
                CodedFrame coded => (object)(coded.Motion, coded.Drag, coded.Older),
                PlayedFrame played => (played.Settings, (played.Time, played.Held, played.Period.IsSome ? NodaTime.Duration.Zero : played.Since, played.Interval), played.Later, played.Drives, (played.Wall, played.Tile, played.Window)),
                PaneFrame pane => (pane.Settings, (pane.Time, pane.Interval, pane.Passing), pane.Whole, pane.Form, pane.Window),
                PoseFrame pose => (pose.Poses, pose.Number, pose.Objects, pose.Camera, pose.Vectors, pose.Interval, pose.Plate),
                SlitFrame scan => (scan.Settings, scan.Time, scan.Interval),
                EchoFrame echo => (echo.Settings, echo.Number, echo.Working, echo.Copies),
                PartedFrame parted => (parted.Settings, (parted.Time, parted.Interval, parted.Passing), parted.Motion),
            })),
            (scope, node) => (frame is PlayedFrame { Period.IsSome: true } live ? Watched(scope, node, live, extent) : Continued(scope, node, frame, extent, keeps)).Bracket(), Stable: stable);

    private static IO<Made> Continued(CommandScope scope, Node node, StreamFrame frame, PixelExtent extent, bool keeps) {
        bool follows = keeps || scope.Coding.Exists(coded => coded.Digest == node.Digest);
        return from elapsed in follows && scope.Coding.IsNone && frame is not CodedFrame ? scope.Elapsed(frame.GetType(), frame.Time.TotalSeconds) : IO.pure(Interval(frame))
               from operation in IO.lift(() => Stated(frame, extent, scope.Stands, elapsed))
               from image in scope.Produced(node, extent, shown => Drawn(scope, frame, operation.Following(follows, operation.Name), extent, shown))
               select new Made(image);
    }

    private static IO<Made> Watched(CommandScope scope, Node node, PlayedFrame frame, PixelExtent extent) {
        const int Most = 4;
        double period = frame.Period.Map(static held => held.TotalSeconds).IfNone(0d);
        return from held in scope.Step(typeof(LiveSignal), static () => GraphicsStream.Create().Map(static stream => new LiveSignal(stream)))
               from cleared in when(!held.Continues, IO.lift(held.State.Stream.Cleared)).As()
               from passed in IO.lift(() => held.State.Passed(frame.Number, node.Digest))
               let gone = held.Continues ? int.Abs(passed.Gone) : 0
               let due = gone is 0 && held.Continues && passed.Same ? 0 : int.Clamp(gone, 1, Most)
               from picture in IO.lift(() => held.State.Picture(scope.Renderer.Textures, extent).Map(scope.Stream.Resources.Hold))
               from drawn in toSeq(Range(0, due)).Rev().IterM(behind => Taken(
                   held.State.Stream, behind, int.Sign(passed.Gone), period * (behind == due - 1 ? gone - behind : 1), behind is 0 ? [new PlannedSource(Some(picture.Texture))] : []))
               from last in scope.Wrap(picture.Texture)
               from image in scope.Produced(node, extent, shown => scope.Copy(last, shown))
               select new Made(image);

        IO<Unit> Taken(GraphicsStream stream, int behind, int way, double interval, Seq<PlannedSource> outputs) {
            PixelExtent size = behind is 0 ? extent : frame.Passing.IfNone(extent);
            return from at in IO.lift(behind is 0 ? frame : frame.Earlier(frame.Number - way * behind))
                   from operation in IO.lift(() => Stated(at, size, scope.Stands, interval))
                   from recorded in scope.Record(operation.Following(follows: true, stream), size, outputs)
                   select unit;
        }
    }

    private static IO<Unit> Drawn(CommandScope scope, StreamFrame frame, PlannedOperation operation, PixelExtent extent, MPSImage shown)
        => frame switch {
            CodedFrame => from kept in scope.Scratch(extent, format: MPSImageFeatureChannelFormat.Float16)
                          from followed in scope.Record(operation, extent, kept)
                          from placed in scope.Copy(kept, shown)
                          select placed,
            PaneFrame { Passing.IsSome: true } or PartedFrame { Passing.IsSome: true } => scope.Record(operation, extent).Map(static _ => unit),
            PlayedFrame or PaneFrame or PartedFrame or SlitFrame or PoseFrame or EchoFrame => scope.Record(operation, extent, shown).Map(static _ => unit),
        };

    private static double Interval(StreamFrame frame) => frame.Interval.Map(static held => held.TotalSeconds).IfNone(0d);

    internal static Fin<PlannedOperation> Stated(StreamFrame frame, PixelExtent extent, Func<Picture, Fin<IMTLTexture>> textures, Option<double> elapsed = default) {
        double interval = elapsed.IfNone(() => Interval(frame));
        Option<PixelExtent> given = textures(frame.Picture).Bind(static held => held.Dimensions).ToOption();
        return frame switch {
            CodedFrame coded => Videos.Stated(coded, interval),
            PlayedFrame played => Videos.Stated(played, given.IfNone(extent), interval),
            PaneFrame pane => Storms.Stated(pane, extent, interval),
            PoseFrame pose => Held(pose, interval),
            SlitFrame scan => PlannedOperation.Of(nameof(Planners.imaging_slit_scan_plan), scan.Settings.Parameters((float)scan.Time.TotalSeconds, (float)interval),
                imaging_slit_scan_role.shown, [(imaging_slit_scan_role.picture, scan.Picture)]),
            EchoFrame echo => PlannedOperation.Of(nameof(Planners.imaging_echo_plan),
                echo.Settings.Parameters(working: echo.Working, light: echo.Working.Luminance, frame: uint.CreateSaturating(echo.Number)), imaging_echo_role.shown, [
                    (imaging_echo_role.picture, echo.Picture),
                    .. echo.Copies.Map(static (copy, index) => (imaging_echo_role.picture + (uint)index + 1u, new PlannedSource(copy))),
                ]),
            PartedFrame parted => Selections.Stated(parted.Settings, parted.Picture, parted.Motion, interval) with { Size = given },
        };
    }

    private static unsafe PlannedOperation Held(PoseFrame frame, double interval)
        => PlannedOperation.Of(nameof(Planners.imaging_pose_hold_plan), pins => new imaging_pose_hold {
            poses = pins.Of<imaging_pose>(frame.Poses.Map(static pose => new imaging_pose { @object = pose.Object, frames = uint.CreateSaturating(pose.Frames) }).ToArray()),
            count = (uint)frame.Poses.Count, frame = uint.CreateSaturating(frame.Number), camera = frame.Vectors, interval = (float)interval,
        }, imaging_pose_role.shown, [
            (imaging_pose_role.picture, frame.Picture), (imaging_pose_role.objects, frame.Objects), (imaging_pose_role.camera, frame.Camera), (imaging_pose_role.plate, frame.Plate),
        ]);

    internal static Fin<PlannedWindow> Counted(StreamFrame frame, PixelExtent extent)
        => Stated(frame, extent, static picture => Fault.Of(ImagingReason.Unsupported, picture.GetType())).Bind(operation => operation.Asked(extent, kept: ulong.MaxValue));

    internal static Func<StreamFrame, Fin<PlannedWindow>> Counting(PixelExtent extent) {
        ConcurrentDictionary<object, Lazy<Fin<PlannedWindow>>> answers = [];
        return frame => answers.GetOrAdd(frame switch {
            CodedFrame coded => coded.Number,
            PlayedFrame played => (played.Settings, played.Interval),
            PaneFrame pane => (pane.Settings, pane.Interval),
            PoseFrame pose => (pose.Poses, pose.Number, pose.Camera.IsSome, pose.Vectors, pose.Interval, pose.Plate.IsSome),
            SlitFrame scan => (scan.Settings, scan.Interval),
            EchoFrame echo => echo.Settings,
            PartedFrame parted => (parted.Settings.Edge, parted.Interval),
        }, static (_, asked) => new Lazy<Fin<PlannedWindow>>(() => Counted(asked.Frame, asked.Extent)), (Frame: frame, Extent: extent)).Value;
    }
}
