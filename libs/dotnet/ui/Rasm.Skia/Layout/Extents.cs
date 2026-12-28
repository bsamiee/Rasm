using System.Collections.Generic;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Extents {
    internal static float Summed(Seq<float> extents, float gap) => (float)(extents.Sum(static extent => (double)extent) + (double)gap * int.Max(0, extents.Count - 1));

    internal static float WithoutGaps(float room, float gap, int count) => (float)((double)room - (double)gap * int.Max(0, count - 1));

    internal static Seq<float> Distributed(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, float space) {
        Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> strict = items.Strict();
        return (float.IsFinite(space) ? space - strict.Sum(static item => (double)item.Basis) : 0d) switch {
            > 0d and var free => Grown(strict, free),
            < 0d and > double.NegativeInfinity and var deficit => Shrunk(strict, -deficit),
            _ => strict.Map(static item => item.Basis).Strict(),
        };
    }

    private static Seq<float> Shrunk(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, double deficit) {
        HashMap<int, double> retained = toSeq(items.Filter(static item => item.Floor < item.Basis)
            .Choose(static item => item.Tier.Map(tier => (Tier: tier, Room: (double)item.Basis - item.Floor)))
            .AggregateBy(static item => item.Tier, 0d, static (room, item) => room + item.Room).OrderBy(static tier => tier.Key))
            .Fold((Remaining: deficit, Fractions: HashMap<int, double>()), static (held, tier) => (
                double.Max(0d, held.Remaining - tier.Value),
                held.Fractions.Add(tier.Key, double.Max(0d, 1d - held.Remaining / tier.Value)))).Fractions;
        return items.Map(item => item.Tier.Bind(retained.Find)
            .Map(keep => (float)double.FusedMultiplyAdd((double)item.Basis - item.Floor, keep, item.Floor)).IfNone(item.Basis)).Strict();
    }

    private static Seq<float> Grown(Seq<(float Basis, float Most, float Weight, float Floor, Option<int> Tier)> items, double free) {
        IEnumerable<(double Capacity, double Weight, double Limit)> active = items
            .Filter(static item => item.Most > item.Basis && item.Weight > 0f)
            .Map(static item => (Capacity: (double)item.Most - item.Basis, Weight: (double)item.Weight))
            .Map(static item => (item.Capacity, item.Weight, Limit: item.Capacity / item.Weight)).OrderBy(static item => item.Limit);
        double scale = toSeq(active.ScanRight(static (item, later) => (item.Capacity, item.Weight + later.Weight, item.Limit)))
            .Scan((Free: free, Scale: 0d, Done: false), static (held, item) => (held.Free / item.Weight) switch {
                var share when share <= item.Limit => (held.Free, share, true),
                _ => (held.Free - item.Capacity, item.Limit, false),
            }).TakeUntil(static held => held.Done).Last().Scale;
        return items.Map(item => (float)double.Min(item.Most, double.FusedMultiplyAdd(scale, item.Weight, item.Basis))).Strict();
    }
}
