using System.Collections.Concurrent;
using System.ComponentModel;
using System.IO.Hashing;
using Rasm.Imaging;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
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
            })),
            (scope, node) => {
                bool follows = keeps || scope.Coding.Exists(coded => coded.Digest == node.Digest);
                return scope.Produced(node, extent, shown => frame switch {
                    CodedFrame coded => Videos.Decoded(scope, coded, extent, shown, follows),
                    PlayedFrame played => Videos.Played(scope, played, shown, follows),
                    PaneFrame pane => Storms.Shown(scope, pane, extent, shown, follows),
                }).Map(static image => new Made(image));
            }, Stable: stable);

    [Description("What its plan states of a picture that has the whole state before it at hand, the pictures that decide it among that")]
    internal static Fin<PlannedWindow> Counted(StreamFrame frame, PixelExtent extent)
        => ((frame switch {
            CodedFrame coded => Videos.Asked(coded, extent),
            PlayedFrame played => Videos.Asked(played, extent),
            PaneFrame pane => Storms.Planned(pane, extent),
        }) with { Kept = ulong.MaxValue }).Window();

    [Description("The same over one stream, with the answers of settings that stand still kept, as a jump can ask back to the first picture")]
    internal static Func<StreamFrame, Fin<PlannedWindow>> Counting(PixelExtent extent) {
        ConcurrentDictionary<object, Fin<PlannedWindow>> answers = [];
        return frame => answers.GetOrAdd(frame switch {
            CodedFrame coded => coded.Number,
            PlayedFrame played => (object)(played.Settings, played.Interval),
            PaneFrame pane => (pane.Settings, pane.Interval),
        }, static (_, asked) => Counted(asked.Frame, asked.Extent), (Frame: frame, Extent: extent));
    }
}
