using System.IO.Hashing;

namespace Rasm.Imaging.Pixels;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct FrameRevision(ulong Value) : IComparable<FrameRevision> {
    private static readonly Atom<ulong> s_sequence = Atom(0UL);

    public static FrameRevision None => default;

    public bool IsNone => Value is 0UL;

    public static FrameRevision Next() => new(s_sequence.Swap(static current => unchecked(current + 1UL)));

    public int CompareTo(FrameRevision other) => Value.CompareTo(other.Value);

    public void AppendDigest(XxHash128 hash) => hash.Integer(Value);

    public static bool operator <(FrameRevision left, FrameRevision right) => left.Value < right.Value;

    public static bool operator <=(FrameRevision left, FrameRevision right) => left.Value <= right.Value;

    public static bool operator >(FrameRevision left, FrameRevision right) => left.Value > right.Value;

    public static bool operator >=(FrameRevision left, FrameRevision right) => left.Value >= right.Value;
}
