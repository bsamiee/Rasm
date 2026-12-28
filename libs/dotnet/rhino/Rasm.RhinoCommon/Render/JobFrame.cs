using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record JobFrame(Option<SequenceNumber> Number, Option<NodaTime.Duration> Time) {
    public Seq<Step<RenderSettings>> Settings { get; init; }
    public Option<CameraView> Camera { get; init; }

    internal SequenceNumber Position => Number.IfNone(SequenceNumber.MinValue);

    public static Fin<Seq<JobFrame>> Of(SunWindow window, double frameRate = 24d, Seq<Step<Sun>> site = default)
        => window.Frames.Map((local, index) => Numbered(index, frameRate).Map(frame => frame with {
            Settings = [RenderSettingsSource.Part(static settings => settings.Sun, SunSite.Shining(local, site))],
        })).Traverse(identity).As();

    public static IO<Seq<JobFrame>> Of(RhinoDoc doc, AnimationSequence sequence, double frameRate = 24d, Option<CameraView> opening = default)
        => sequence.Kind switch {
            AnimationKind.Sun { Place: var place, North: var north, Window: var window } => IO.lift(Of(window, frameRate, [SunSite.Located(place, north)])),
            AnimationKind.Orbit or AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough or AnimationKind.Keyframes =>
                sequence.Resolve(doc, frameRate, opening).Bind(static frames => IO.lift(Of(frames))),
        };

    public static Fin<Seq<JobFrame>> Of(CameraSequence sequence)
        => toSeq(Enumerable.Range(0, sequence.Count)).Traverse(index => At(sequence, index)).As();

    public static Fin<JobFrame> At(CameraSequence sequence, int index)
        => from frame in Numbered(index, sequence.Rate)
           from camera in sequence.Frame(index)
           select frame with { Camera = Some(camera) };

    private static Fin<JobFrame> Numbered(int index, double frameRate)
        => from rate in Fault.Unless(frameRate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, frameRate)
           from number in SequenceNumber.From(index)
           let seconds = index / frameRate
           from bounded in Fault.Unless(seconds <= NodaTime.Duration.MaxValue.TotalSeconds, RhinoReason.OutOfRange, (index, frameRate))
           select new JobFrame(Some(number), Some(NodaTime.Duration.FromSeconds(seconds)));
}
