using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.Imaging;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
internal sealed partial class LookPlace {
    public static readonly LookPlace Included = new(nameof(Included));
    public static readonly LookPlace Document = new(nameof(Document));
    public static readonly LookPlace Library = new(nameof(Library));
    public static readonly LookPlace Studio = new(nameof(Studio));

    public bool Writable => this != Included;

    internal static LookPlace Of(PresetLocation<SavedLook> location)
        => location switch {
            PresetLocation<SavedLook>.Stock => Included,
            PresetLocation<SavedLook>.Document => Document,
            PresetLocation<SavedLook>.User => Library,
            PresetLocation<SavedLook>.Shared => Studio,
        };
}

internal closed record Look(Guid Id, string Name, LookPlace Place) {
    internal sealed record Stack(Guid Id, string Name, LookPlace Place, EffectChain Effects) : Look(Id, Name, Place) {
        public Option<LookBasis> Basis { get; init; }
        public Seq<LookControl> Controls { get; init; }

        internal bool Matches(EffectChain stack)
            => Effects == stack || (Effects.Effects.Count == stack.Effects.Count
                && Effects.Effects.Select(static effect => effect.Id).SequenceEqual(stack.Effects.Select(static effect => effect.Id))
                && On(stack).ToOption().Exists(applied => SameGrade(applied, stack)));
    }

    internal sealed record Single(Guid Id, string Name, LookPlace Place, Effect Effect) : Look(Id, Name, Place);

    internal static Fin<Look> Of(Preset<SavedLook> preset)
        => from saved in preset.Value
           from location in preset.Location.ToFin(Fault.Of(FinishingReason.Missing, preset.Name))
           let place = LookPlace.Of(location)
           from look in saved switch {
               { Single: false } => Fin.Succ<Look>(new Stack(preset.Id, (string)preset.Name, place, saved.Effects) { Basis = saved.Basis, Controls = saved.Controls }),
               { Effects: { Effects: [var effect], Unread.IsEmpty: true } } => new Single(preset.Id, (string)preset.Name, place, effect),
               _ => Fault.Of(RhinoReason.Unreadable, preset.Name),
           }
           select look;

    internal Fin<Preset<SavedLook>> Preset
        => from name in PresetName.Validated(Name)
           from saved in this switch {
               Stack stack => new SavedLook(stack.Effects, Basis: stack.Basis, Controls: stack.Controls),
               Single single => EffectChain.Validated([single.Effect]).Map(static effects => new SavedLook(effects, Single: true)),
           }
           select new Preset<SavedLook>(Id, name, saved);

    private sealed record Grade(JsonElement Value);

    private static readonly ConditionalWeakTable<EffectChain, Grade> s_grades = [];

    private static Grade Encoded(EffectChain effects)
        => s_grades.GetValue(effects, static stack => new(JsonSerializer.SerializeToElement(stack, EffectCatalog.Standard.Info)));

    internal static bool SameGrade(EffectChain left, EffectChain right)
        => left == right || (left.Effects.Count == right.Effects.Count && left.Unread.Count == right.Unread.Count
            && left.Effects.Select(static effect => (effect.Id, effect.Kind.Key))
                .SequenceEqual(right.Effects.Select(static effect => (effect.Id, effect.Kind.Key)))
            && JsonElement.DeepEquals(Encoded(left).Value, Encoded(right).Value));

    public string DisplayName(CultureInfo culture)
        => this is Stack && Place == LookPlace.Included ? Wording.Write(culture, $"Look.Stock.{Name}") : Name;

    public Option<string> Description(CultureInfo culture)
        => Conversions.Present(this is Stack && Place == LookPlace.Included, Name)
            .Map(name => Wording.Write(culture, $"Look.Stock.{name}.Description"));

    public EffectNeeds Needs
        => this switch {
            Stack stack => stack.Effects.Needs,
            Single single => single.Effect.Needs,
        };

    internal Fin<Unit> Readable => this switch {
        Stack stack => ReadableGrade(stack.Effects),
        Single => unit,
    };

    internal static Fin<Unit> ReadableGrade(EffectChain stack)
        => stack.Unread.Find(static effect => effect.On && effect.Mix is not 0f)
            .Match<Fin<Unit>>(Some: static effect => effect.Reason, None: static () => unit);

    public Fin<EffectChain> On(EffectChain stack, Option<Guid> target = default) {
        Option<Option<DisplayDevice>> device = Optional(stack.Effects.OfType<Effect<ImageFormation>>().FirstOrDefault()).Map(static effect => effect.State.Device);
        return this switch {
            Stack saved => Readable.Bind(_ => device.Exists(host => saved.Effects.Effects.OfType<Effect<ImageFormation>>()
                    .Any(formation => host != formation.State.Device))
                ? EffectChain.Validated(saved.Effects.Effects.Map(effect => Prepared(effect, device)), saved.Effects.Unread)
                : saved.Effects),
            Single { Effect: var effect } =>
                target.Match(
                    Some: id => from found in stack.Find(id).ToFin(Fault.Of(FinishingReason.Missing, id))
                                from matches in Fault.Unless(found.Kind == effect.Kind, ImagingReason.Mismatch, found.Kind.Name)
                                select Some(found),
                    None: () => stack.Effects.Find(candidate => candidate.Kind == effect.Kind))
                .Bind(held => stack.Applied(held.Match<EffectEdit>(
                    Some: original => new EffectEdit.Replace(Prepared(effect.Replacing(original), (target.IsSome, original) switch {
                        (true, Effect<ImageFormation> formation) => Some(formation.State.Device),
                        (true, _) => None,
                        (false, _) => device,
                    })),
                    None: () => new EffectEdit.Insert(Prepared(effect, device))))),
        };
    }

    private static Effect Prepared(Effect effect, Option<Option<DisplayDevice>> device)
        => effect switch {
            Effect<ImageFormation> formation => formation with { State = formation.State with { Device = device.IfNone(formation.State.Device) } },
            _ => effect,
        };
}

internal sealed record LookBasis(Guid Look, EffectChain Effects);

internal sealed record SavedLook(EffectChain Effects, bool Single = false, Option<LookBasis> Basis = default, Seq<LookControl> Controls = default);

internal closed record LookEdit(Guid Id) {
    internal sealed record Saved(Look Look) : LookEdit(Look.Id);
    internal sealed record Updated(Guid Look, EffectChain Effects) : LookEdit(Look);
    internal sealed record Arranged(Guid Look, Seq<LookControl> Controls) : LookEdit(Look);
    internal sealed record Renamed(Guid Look, string Name) : LookEdit(Look);
    internal sealed record Moved(Guid Look, LookPlace Place) : LookEdit(Look);
    internal sealed record Deleted(Guid Look) : LookEdit(Look);
}
