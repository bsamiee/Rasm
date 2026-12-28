using System.Text.Json.Serialization;
using BitFaster.Caching;
using BitFaster.Caching.Lru;

namespace Rasm.Masonry.Arches;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ArchShape {
    public const int MaximumLobes = 4096;

    private static readonly ICache<(ArchType Type, ArchCrown Crown, int Lobes, double Rise), ArchProfile> s_profiles =
        new ConcurrentLruBuilder<(ArchType Type, ArchCrown Crown, int Lobes, double Rise), ArchProfile>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    public ArchType Type { get; }
    public ArchCrown Crown { get; }
    public int Lobes { get; }
    public double Rise { get; }

    public ArchShape(ArchType type, ArchCrown crown, int lobes, double rise) {
        Type = type;
        Crown = type.Crowns.Find(crown.Equals).IfNone(type.Crowns[0]);
        Lobes = type.Lobes.IsNone ? 1 : lobes switch {
            < 2 => throw new ArgumentOutOfRangeException(nameof(lobes), lobes, MasonryReason.LobesFew.Message),
            > MaximumLobes => throw new ArgumentOutOfRangeException(nameof(lobes), lobes, MasonryReason.LobesMany.Message),
            _ => lobes,
        };
        Rise = double.IsFinite(rise)
            ? double.CopySign(type.Rises.Map(range => range.Nearest(double.Abs(rise))).IfNone(() => ProfileAt(0d).Rise), rise)
            : throw new ArgumentOutOfRangeException(nameof(rise), rise, MasonryReason.RiseMissing.Message);
    }

    public static ArchShape First(ArchType type) => new(type, type.Crowns[0], type.Lobes.IfNone(1), type.Start);

    [JsonIgnore]
    public ArchProfile Profile => ProfileAt(Type.Rises.IsSome ? double.Abs(Rise) : 0d);

    private ArchProfile ProfileAt(double rise)
        => s_profiles.GetOrAdd((Type, Crown, Lobes, rise), static key => key.Type.Struck(key.Crown, key.Lobes, key.Rise));

    public ArchShape Taking(ArchType type)
        => new(type, Crown, type.Lobes.Exists(_ => Lobes > 1) ? Lobes : type.Lobes.IfNone(1),
            double.CopySign(type.Rises.Exists(range => range.Holds(double.Abs(Rise))) ? double.Abs(Rise) : type.Start, Rise));

    public ArchShape Risen(double rise) => new(Type.At(double.Abs(rise)), Crown, Lobes, rise);

    public ArchShape Oriented(double sign) => new(Type, Crown, Lobes, double.CopySign(Rise, sign));

    public ArchShape Crowned(ArchCrown crown) => new(Type, crown, Lobes, Rise);

    public ArchShape Lobed(int lobes) => new(Type, Crown, lobes, Rise);
}
