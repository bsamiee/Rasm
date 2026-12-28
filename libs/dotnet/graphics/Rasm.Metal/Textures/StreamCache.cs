using System.ComponentModel;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Streams at rest, each after a picture its digest names, so the picture that follows goes on from there")]
internal sealed class StreamCache : IDisposable {
    private const int Kept = 4;

    private readonly Lock _gate = new();
    private Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> _resting = [];
    private bool _disposed;

    [Description("Takes out the stream that rests nearest before a picture. The function names an earlier picture as the caller has it now")]
    internal Option<(int Number, GraphicsStream Stream)> Taken(int before, Func<int, Option<UInt128>> named) {
        Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> resting;
        lock (_gate)
            resting = _resting;
        return toSeq(resting.Filter(row => row.Number < before).OrderByDescending(static row => row.Number)).Find(row => named(row.Number) == Some(row.Digest) && Removed(row.Stream))
            .Map(static row => (row.Number, row.Stream));
    }

    private bool Removed(GraphicsStream stream) {
        lock (_gate) {
            int held = _resting.Count;
            _resting = _resting.Filter(row => !ReferenceEquals(row.Stream, stream)).Strict();
            return _resting.Count < held;
        }
    }

    internal Unit Rested(UInt128 digest, int number, GraphicsStream stream) {
        Seq<GraphicsStream> dropped;
        lock (_gate) {
            Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> rows = (digest, number, stream).Cons(_resting);
            (_resting, dropped) = (rows.Take(_disposed ? 0 : Kept).Strict(), rows.Skip(_disposed ? 0 : Kept).Map(static row => row.Stream).Strict());
        }

        return dropped.Iter(static held => held.Dispose());
    }

    public void Dispose() {
        Seq<GraphicsStream> held;
        lock (_gate)
            (held, _resting, _disposed) = (_resting.Map(static row => row.Stream).Strict(), [], true);
        held.Iter(static stream => stream.Dispose());
    }
}
