using Rasm.Data;
using Rasm.Imaging.Effects;

namespace Darkroom.Looks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class StandardLooks {
    public static Seq<Look> All { get; } = toSeq(EffectCatalog.Standard.Kinds.DistinctBy(static kind => kind.StateType)).Bind(static kind => kind.Looks.Map(Look (look) => new Look.Single(
        ContentKeys.Of(nameof(StandardLooks), hash => hash.Id(kind.Id).Text(look.Name)).Id, look.Name, LookPlace.Included, look.Effect)));
}
