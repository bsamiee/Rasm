using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.Json;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LookBasis(Guid Look, EffectChain Effects);

internal sealed record SavedLook(EffectChain Effects, bool Single = false, Option<LookBasis> Basis = default, Seq<LookControl> Controls = default);

internal closed record Look(Guid Id, string Name, Option<PresetLocation> Location) {
    internal sealed record Stack(Guid Id, string Name, Option<PresetLocation> Location, EffectChain Effects) : Look(Id, Name, Location) {
        private static readonly ConditionalWeakTable<EffectChain, StrongBox<JsonElement>> s_encoded = [];

        public Option<LookBasis> Basis { get; init; }
        public Seq<LookControl> Controls { get; init; }

        internal bool Matches(EffectChain stack)
            => Effects == stack || (Effects.Effects.Map(static effect => effect.Id) == stack.Effects.Map(static effect => effect.Id)
                && On(stack).ToOption().Exists(applied => applied == stack || JsonElement.DeepEquals(Encoded(applied), Encoded(stack))));

        internal static Stack Drafted(Workspace workspace) {
            CultureInfo culture = LocalText.Culture;
            (double Weight, string Change) Difference(Effect effect, Effect previous)
                => (effect, previous) switch {
                    (Effect<WhiteBalance> next, Effect<WhiteBalance> prior) => (double.Abs(double.Log2(next.State.White.Cct / prior.State.White.Cct)),
                        Wording.Write(culture, next.State.White.Cct > prior.State.White.Cct ? "Look.Cooler" : "Look.Warmer")),
                    (Effect<SceneExposure> next, Effect<SceneExposure> prior) => (double.Abs(next.State.Stops - prior.State.Stops),
                        Wording.Write(culture, next.State.Stops > prior.State.Stops ? "Look.Lighter" : "Look.Darker")),
                    _ => (double.Abs(effect.Mix.Value - previous.Mix.Value), effect.Kind.Name),
                };

            Stack draft = new(Guid.CreateVersion7(), Wording.Write(culture, "Look.New"), RenderSettingsSource.Stored, workspace.Stack);
            return workspace.BaseLook.Fold(draft, (made, look) => made with {
                Name = toSeq(workspace.Stack.Effects.Choose(effect => look.Effects.Find(effect.Id).Filter(previous => previous != effect).Map(previous => Difference(effect, previous)))
                        .OrderByDescending(static item => item.Weight)).Head
                    .Map(item => Wording.Write(culture, "Look.Changed", ("look", look.DisplayName(culture)), ("change", item.Change))).IfNone(() => look.DisplayName(culture)),
                Location = look.Location || made.Location,
                Basis = Some(new LookBasis(look.Id, look.Effects)),
            });
        }

        private static JsonElement Encoded(EffectChain effects)
            => s_encoded.GetValue(effects, static stack => new(JsonSerializer.SerializeToElement(stack, EffectCatalog.Standard.Info))).Value;
    }

    internal sealed record Single(Guid Id, string Name, Option<PresetLocation> Location, Effect Effect) : Look(Id, Name, Location);

    // --- [STORAGE]

    internal static Fin<Look> Of(PresetEntry<SavedLook> preset)
        => preset.Value.Bind<Look>(saved => saved switch {
            { Single: false } => new Stack(preset.Id, preset.Name, preset.Location, saved.Effects) { Basis = saved.Basis, Controls = saved.Controls },
            { Effects: { Effects: [var effect], Unread.IsEmpty: true } } => new Single(preset.Id, preset.Name, preset.Location, effect),
            _ => Fault.Of(RhinoReason.Unreadable, preset.Name),
        });

    internal Fin<PresetEntry<SavedLook>> Preset
        => (this switch {
            Stack stack => Fin.Succ(new SavedLook(stack.Effects, Basis: stack.Basis, Controls: stack.Controls)),
            Single single => EffectChain.Validated([single.Effect]).Map(static effects => new SavedLook(effects, Single: true)),
        }).Map(saved => new PresetEntry<SavedLook>(Id, Name.Trim(), saved) { Location = Location });

    // --- [WORDS]

    private Option<string> Included => Conversions.Present(this is Stack && Location.IsNone, $"Look.Stock.{Name}");

    public string DisplayName(CultureInfo culture) => Included.Map(key => Wording.Write(culture, key)).IfNone(Name);

    public Option<string> Description(CultureInfo culture) => Included.Map(key => Wording.Write(culture, $"{key}.Description"));

    // --- [APPLYING]

    public Fin<EffectChain> On(EffectChain stack, Option<Guid> target = default)
        => this switch {
            Stack { Effects: var saved } =>
                from readable in saved.Readable
                let formation = stack.Effects.Find(static held => held is Effect<ImageFormation>)
                let shown = saved.Effects.Map(effect => Shown(effect, formation)).Strict()
                from graded in shown == saved.Effects ? saved : EffectChain.Validated(shown, saved.Unread)
                select graded,
            Single { Effect: var effect } =>
                target.Match(
                    Some: id => from found in stack.Find(id).ToFin(Fault.Of(FinishingReason.Missing, id))
                                from matches in Fault.Unless(found.Kind == effect.Kind, RhinoReason.Mismatched, found.Kind.Name)
                                select Some(found),
                    None: () => stack.Effects.Find(candidate => candidate.Kind == effect.Kind))
                .Bind(held => stack.Applied(held.Match<EffectEdit>(
                    Some: original => new EffectEdit.Replace(Shown(effect.Replacing(original), Some(original))),
                    None: () => new EffectEdit.Insert(effect)))),
        };

    private static Effect Shown(Effect effect, Option<Effect> before)
        => (effect, before.IfNone(effect)) switch {
            (Effect<ImageFormation> formation, Effect<ImageFormation> held) => formation with { State = formation.State with { Device = held.State.Device } },
            _ => effect,
        };
}
