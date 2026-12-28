using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.RhinoCommon.Viewport.Cameras;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class CameraSequence {
    private readonly double _intervals;

    internal CameraSequence(CameraTrack track, double rate, double intervals) {
        (Track, Rate) = (track, rate);
        Count = track.IsClosed ? int.Max(1, (int)double.Round(intervals, MidpointRounding.AwayFromZero)) : (int)intervals + 1;
        _intervals = track.IsClosed ? Count : intervals;
    }

    public CameraTrack Track { get; }

    public double Rate { get; }

    public int Count { get; }

    public NodaTime.Duration Length => NodaTime.Duration.FromSeconds(Count / Rate);

    public Seq<int> Marks => Track.Marks.Map(Index).Strict();

    public Seq<int> Cuts => Track.Cuts.Map(Index).Strict();

    public CameraSequence Map(Func<CameraView, Fin<CameraView>> change) => new(Track.Map(change), Rate, _intervals);

    // --- [FRAMES]

    public Fin<CameraView> Frame(int index) => Conversions.Within(index, Count).Bind(_ => Track.At(Share(index)));

    public Fin<Seq<CameraView>> Frames() => toSeq(Enumerable.Range(0, Count)).Traverse(Frame).As();

    public double Share(int index) => _intervals > 0d ? index / _intervals : 0d;

    public int Index(double share)
        => int.Clamp((int)double.Ceiling(double.Round(share * _intervals, 6, MidpointRounding.AwayFromZero)), 0, Count - 1);
}
