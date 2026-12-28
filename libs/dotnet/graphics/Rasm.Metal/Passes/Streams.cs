using System.Collections.Concurrent;
using System.ComponentModel;
using System.IO.Hashing;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;
using Rasm.Storage.Digests;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Streams {
    [Description("Work of one picture of a stream. One that keeps goes on from the picture before: a stable one on the stream its renderer has brought there, any other on what its viewer saw last")]
    internal static Work Shown(StreamFrame frame, PixelExtent extent, bool keeps, bool stable)
        => new Work.Render(
            hash => hash.Appended((new XxHash128().Integer(frame.Key), []), (frame.Picture, extent, frame switch {
                CodedFrame coded => (object)(coded.Motion, coded.Drag, coded.Older),
                PlayedFrame played => (played.Settings, (played.Time, played.Held, played.Since, played.Interval), played.Later, played.Drives, (played.Wall, played.Tile, played.Window)),
                PaneFrame pane => (pane.Settings, (pane.Time, pane.Interval, pane.Passing), pane.Whole, pane.Form, pane.Window),
                PartedFrame parted => (parted.Settings, (parted.Time, parted.Interval, parted.Passing), parted.Motion),
            })),
            (scope, node) => {
                bool follows = keeps || scope.Coding.Exists(coded => coded.Digest == node.Digest);
                return (from elapsed in follows && scope.Coding.IsNone && frame is not CodedFrame ? scope.Elapsed(frame.GetType(), frame.Time.TotalSeconds) : IO.pure(Interval(frame))
                        from operation in IO.lift(() => Stated(frame, extent, scope.Stands, elapsed))
                        from image in scope.Produced(node, extent, shown => Drawn(scope, frame, operation.Following(follows, operation.Name), extent, shown))
                        select new Made(image)).Bracket();
            }, Stable: stable);

    [Description("A coded picture goes through half floats, as its stream keeps it, so one drawn after a jump equals one played to. A pane or a cut-out on the way to another finds alone what its stream keeps")]
    private static IO<Unit> Drawn(CommandScope scope, StreamFrame frame, PlannedOperation operation, PixelExtent extent, MPSImage shown)
        => frame switch {
            CodedFrame => from kept in scope.Scratch(extent, format: MPSImageFeatureChannelFormat.Float16)
                          from followed in scope.Record(operation, extent, kept)
                          from placed in scope.Dispatch(new KernelRecord(ShaderFunction.ImagingPresentCopy), shown, [kept])
                          select placed,
            PaneFrame { Passing.IsSome: true } or PartedFrame { Passing.IsSome: true } => scope.Record(operation, extent).Map(static _ => unit),
            PlayedFrame or PaneFrame or PartedFrame => scope.Record(operation, extent, shown).Map(static _ => unit),
        };

    private static double Interval(StreamFrame frame) => frame.Interval.Map(static held => held.TotalSeconds).IfNone(0d);

    internal static Fin<PlannedOperation> Stated(StreamFrame frame, PixelExtent extent, Func<Picture, Fin<IMTLTexture>> textures, Option<double> elapsed = default) {
        double interval = elapsed.IfNone(() => Interval(frame));
        Option<PixelExtent> given = textures(frame.Picture).Bind(static held => PixelExtent.Validated((int)held.Width, (int)held.Height)).ToOption();
        return frame switch {
            CodedFrame coded => Videos.Stated(coded, interval),
            PlayedFrame played => Videos.Stated(played, given.IfNone(extent), interval),
            PaneFrame pane => Storms.Stated(pane, extent, interval),
            PartedFrame parted => Selections.Stated(parted.Settings, parted.Picture, parted.Motion, interval) with { Size = given },
        };
    }

    [Description("What its plan states of a picture that has the whole state before it at hand, the pictures that decide it among that")]
    internal static Fin<PlannedWindow> Counted(StreamFrame frame, PixelExtent extent)
        => Stated(frame, extent, static picture => Fault.Of(ImagingReason.Unsupported, picture.GetType())).Bind(operation => operation.Asked(extent, kept: ulong.MaxValue));

    [Description("The same over one stream, with the answers of settings that stand still kept, as a jump can ask back to the first picture")]
    internal static Func<StreamFrame, Fin<PlannedWindow>> Counting(PixelExtent extent) {
        ConcurrentDictionary<object, Fin<PlannedWindow>> answers = [];
        return frame => answers.GetOrAdd(frame switch {
            CodedFrame coded => coded.Number,
            PlayedFrame played => (object)(played.Settings, played.Interval),
            PaneFrame pane => (pane.Settings, pane.Interval),
            PartedFrame parted => (parted.Settings.Edge, parted.Interval),
        }, static (_, asked) => Counted(asked.Frame, asked.Extent), (Frame: frame, Extent: extent));
    }
}
