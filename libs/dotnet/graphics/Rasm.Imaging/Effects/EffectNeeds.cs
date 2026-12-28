using System.Collections.Generic;
using System.ComponentModel;
using Rasm.Editing.Properties;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectNeeds {
    private sealed record OptionalReader(object State, ImmutableHashSet<object> Ancestors) : IShapeReader<EffectNeeds> {
        public EffectNeeds Read<T>() where T : notnull
            => State is Option<T> held ? held.Map(value => EffectNeeds.Read(value, Ancestors)).IfNone(None) : None;
    }

    public static EffectNeeds None { get; } = new();

    public Seq<PlaneRole> Guides { get; init; }
    public Seq<PlaneRole> OptionalGuides { get; init; }
    public Seq<PlaneRole> RequestedGuides => (Guides + OptionalGuides).Distinct();
    public Seq<Guid> Lights { get; init; }
    public Seq<Guid> Owners { get; init; }
    public Seq<string> Images { get; init; }
    public Seq<string> Luts { get; init; }
    public Seq<string> Clips { get; init; }
    public bool Subject { get; init; }
    public bool Time { get; init; }

    [Description("Whether it reads frames of the shot other than the one drawn")]
    public bool Shot { get; init; }

    internal static EffectNeeds FromSettings(object state) => Read(state, ImmutableHashSet.Create<object>(ReferenceEqualityComparer.Instance));

    private static EffectNeeds Read(object state, ImmutableHashSet<object> ancestors)
        => state switch {
            Coverage coverage => coverage.Needs,
            CoverageLayer layer => layer.Source.Needs,
            CoverageSource source => source.Needs,
            Scatter scatter => scatter.Needs,
            Clip clip => new EffectNeeds { Clips = [clip.Path] } + clip.Clock.Needs,
            _ when ancestors.Contains(state) => None,
            _ => Read(StateShape.Of(state.GetType()), state, ancestors.Add(state)),
        };

    private static EffectNeeds Read(StateShape shape, object state, ImmutableHashSet<object> ancestors)
        => shape switch {
            StateShape.Record => shape.Stored.Choose(member => member.Held(state)).Fold(None, (needs, value) => needs + Read(value, ancestors)),
            StateShape.Sequence when state is System.Collections.IEnumerable items =>
                items.OfType<object>().Aggregate(None, (needs, value) => needs + Read(value, ancestors)),
            StateShape.Maybe { Inner: var inner } => inner.Read(new OptionalReader(state, ancestors)),
            StateShape.Mapping { Indexed: var index } => index.ToEntries(state).Match(
                Succ: entries => entries.Fold(None, (needs, row) => needs + Read(row.Key, ancestors)
                    + Optional(row.Value).Map(value => Read(value, ancestors)).IfNone(None)),
                Fail: static _ => None),
            StateShape.Cases cases => cases.Unmarshal(state).Filter(row => !ReferenceEquals(row.Payload, state))
                .Map(row => Read(row.Payload, ancestors)).IfNone(None),
            StateShape.Value or StateShape.Choice or StateShape.Sequence => None,
        };

    public static EffectNeeds operator +(EffectNeeds left, EffectNeeds right)
        => ReferenceEquals(left, None) ? right
            : ReferenceEquals(right, None) ? left
            : new() {
                Guides = (left.Guides + right.Guides).Distinct(),
                OptionalGuides = (left.OptionalGuides + right.OptionalGuides).Distinct(),
                Lights = (left.Lights + right.Lights).Distinct(),
                Owners = (left.Owners + right.Owners).Distinct(),
                Images = (left.Images + right.Images).Distinct(),
                Luts = (left.Luts + right.Luts).Distinct(),
                Clips = (left.Clips + right.Clips).Distinct(),
                Subject = left.Subject || right.Subject,
                Time = left.Time || right.Time,
                Shot = left.Shot || right.Shot,
            };
}
