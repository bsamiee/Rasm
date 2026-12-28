using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record LookControl(string Name) {
    internal sealed record Setting(string Name, Guid Effect, Key Member) : LookControl(Name) {
        public Option<double> Low { get; init; }
        public Option<double> High { get; init; }
        public Option<double> Step { get; init; }

        internal Option<Property<Effect>> In(EffectChain look) => look.Find(Effect).Bind(effect => effect.Settings.Find(setting => setting.Key == Member));

        internal Scale Narrowed(Scale scale)
            => scale.Within(Low.Map(static low => new Limit(low)).IfNone(scale.Low), High.Map(static high => new Limit(high)).IfNone(scale.High)) with { Step = Step.IfNone(scale.Step) };
    }

    internal sealed record Variation(string Name, Guid Look) : LookControl(Name);
    internal sealed record Choice(string Name, Seq<Guid> Looks) : LookControl(Name);
    internal sealed record Section(string Name) : LookControl(Name);

    internal Seq<Guid> Variations
        => this switch {
            Variation { Look: var look } => [look],
            Choice { Looks: var looks } => looks,
            Setting or Section => [],
        };
}

internal sealed record LookControls(Look.Stack Look, Seq<Look.Stack> Variations) {
    private Differences<EffectChain> Strength { get; } = EffectChain.Empty.Differences(Look.Effects);

    internal Seq<Property<EffectChain, float>> Settings => Control(new Key.Named(nameof(Strength)), "Strength", Strength).Cons(Variations.Map(Mixed)).Strict();

    internal Seq<LookControl> Arranged {
        get {
            HashSet<Guid> placed = toHashSet(Look.Controls.Bind(static control => control.Variations).Distinct());
            return (Variations.Filter(variation => !placed.Contains(variation.Id)).Map<LookControl>(static variation => new LookControl.Variation(variation.Name, variation.Id))
                + Look.Controls).Strict();
        }
    }

    internal Fin<Differences<EffectChain>> Edits(EffectChain grade)
        => from strength in Strength.Over(EffectChain.Empty, Strength.Share(grade))
           from projected in Variations.Map(To).FoldM(strength, (held, change) => change.Over(held, change.Share(grade))).As()
           select projected.Differences(grade);

    internal Property<EffectChain, float> Mixed(Look.Stack variation) => Control(new Key.Named(variation.Id.ToString("D")), variation.Name, To(variation));

    internal Property<EffectChain, Option<Guid>> Chosen(LookControl.Choice choice) {
        Seq<Look.Stack> offered = Variations.Filter(variation => choice.Looks.Exists(look => look == variation.Id)).Strict();
        return new(new Key.Named(choice.Name).Under(new Key.Named(nameof(LookControl.Choice))), choice.Name,
            grade => Some(offered.Find(variation => To(variation).Share(grade) >= 0.5d).Map(static variation => variation.Id))) {
            Write = Some<Func<EffectChain, Option<Guid>, Fin<EffectChain>>>((grade, chosen) =>
                from cleared in offered.Filter(variation => chosen != Some(variation.Id)).FoldM(grade, (held, variation) => Set(held, To(variation), 0d)).As()
                from picked in offered.Find(variation => chosen == Some(variation.Id)).Match(Some: variation => Set(cleared, To(variation), 1d), None: () => cleared)
                select picked),
            Domain = _ => new Domain<Option<Guid>>.Offered([None, .. offered.Map(static variation => Some(variation.Id))]),
        };
    }

    private Differences<EffectChain> To(Look.Stack variation) => Look.Effects.Differences(variation.Effects);

    private static Property<EffectChain, float> Control(Key key, string name, Differences<EffectChain> change)
        => new(key, name, grade => Some((float)change.Share(grade))) {
            Write = Some<Func<EffectChain, float, Fin<EffectChain>>>((grade, share) => Set(grade, change, share)),
            Domain = static _ => new Domain<float>.Measured(Scale.Percent),
        };

    private static Fin<EffectChain> Set(EffectChain grade, Differences<EffectChain> change, double share) => change.Moved(grade, change.Share(grade), share);
}
