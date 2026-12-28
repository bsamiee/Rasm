using System.Globalization;
using Darkroom.Grading;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Panels;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LookRows {
    internal static Command<TState> Placed<TState>(string name, LookLibrary looks, Func<TState, PresetLocation, TState> change) where TState : notnull
        => Row.Choose<TState, PresetLocation>(name, _ => looks.Places, (state, place) => change(state, place)) with {
            Face = static (_, place) => new Item<PresetLocation>(Wording.Place(place, LocalText.Culture)),
        };

    private sealed record Promoted(Property<EffectChain> Member, LookControl.Setting Control, EffectChain Look) : IShapeReader<Row<EffectChain>> {
        public Row<EffectChain> Read<T>() where T : notnull
            => Member is Property<EffectChain, T> member
                ? Row.Of(member with {
                    Key = member.Key.Under(PanelInterface.KeyOf(Control.Effect)),
                    Name = Control.Name,
                    Domain = grade => member.Domain(grade) is Domain<T>.Measured { Scale: var scale } ? new Domain<T>.Measured(Control.Narrowed(scale)) : member.Domain(grade),
                    Default = Some<Func<EffectChain, Option<T>>>(_ => member.Read(Look)),
                }) with { Shown = grade => member.Read(grade).IsSome }
                : new Group<EffectChain>();
    }

    internal static Seq<Group<Workspace>> Of(Workspace workspace, Look.Stack active, QuantityFormat format) {
        CultureInfo culture = format.Culture;
        LookControls controls = workspace.Looks.Controls(active);
        (Seq<Group<EffectChain>> closed, Group<EffectChain> last) = controls.Arranged.Fold(
            (Closed: Seq<Group<EffectChain>>(), Open: new Group<EffectChain>(Row.Of(controls.Settings[0])) { Name = active.DisplayName(culture) }),
            (held, control) => control is LookControl.Section
                ? (held.Closed.Add(held.Open), new Group<EffectChain>() { Name = control.Name })
                : (held.Closed, held.Open with { Rows = held.Open.Rows + Drawn(controls, control, culture).ToSeq() }));
        Seq<Row<Workspace>> departures = controls.Edits(workspace.Stack).ToOption().Map(change => change.Rows.Map<Row<Workspace>>(row =>
            Row.Change<Workspace>(row.Said(format), state => row.Without(state.Stack).Map(grade => state with { Stack = grade })))).IfNone([]);
        Seq<Command<Workspace>> arrange = active.Location.IsSome
            ? [Row.Run<Workspace>(Wording.Write(culture, "Look.Arrange"), state => Arrange(state, controls, culture))]
            : [];
        return [
            .. closed.Add(last).Map((group, index) => group.Under<Workspace>(static state => Some(state.Stack), static (state, grade) => state with { Stack = grade }) with {
                Actions = index is 0 ? arrange : [],
            }),
            .. departures.IsEmpty ? [] : Seq(new Group<Workspace>(departures) { Name = Wording.Write(culture, "Picture.History"), Folded = true }),
        ];
    }

    private static Option<Row<EffectChain>> Drawn(LookControls controls, LookControl control, CultureInfo culture)
        => control switch {
            LookControl.Variation { Look: var look } => controls.Variations.Find(variation => variation.Id == look)
                .Map<Row<EffectChain>>(variation => Row.Of(controls.Mixed(variation) with { Name = control.Name })),
            LookControl.Choice choice => Some<Row<EffectChain>>(Row.Of(controls.Chosen(choice)) with {
                Face = (_, look) => new Item<Option<Guid>>(look.Bind(id => controls.Variations.Find(variation => variation.Id == id))
                    .Map(static variation => variation.Name).IfNone(() => controls.Look.DisplayName(culture))),
            }),
            LookControl.Setting setting =>
                from member in setting.In(controls.Look.Effects)
                let placed = member.Under<EffectChain>(grade => grade.Find(setting.Effect), static (grade, effect) => grade.Applied(new EffectEdit.Replace(effect)))
                select placed.Open(new Promoted(placed, setting, controls.Look.Effects)),
            LookControl.Section => None,
        };

    // --- [ARRANGEMENT]

    private static IO<Unit> Arrange(Workspace workspace, LookControls controls, CultureInfo culture) {
        string title = Word("Arrange");
        return FinishingPanel.Interface.Ask(workspace.Document, new Question<Seq<LookControl>>(title, controls.Arranged, new Group<Seq<LookControl>>(
            Row.Each<Seq<LookControl>, LookControl>(title, static held => Some(held), static (_, next) => next) with {
                Face = (_, control) => Described(control) with { Body = [new Group<LookControl>(Settings(control))] },
                Added = Some<Command<Seq<LookControl>>>(Row.Choose<Seq<LookControl>, LookControl>(Word("Control.Add"), Offered,
                    static (held, control) => held.Filter(row => row is not LookControl.Variation { Look: var look } || !control.Variations.Exists(id => id == look)).Add(control)) with {
                    Face = (_, control) => Described(control),
                }),
            })) { Accept = Some(Wording.Write(culture, "Views.Apply")) },
            arranged => LookLibrary.Edit(workspace.Document, controls.Look, held => held with { Controls = arranged }));

        string Word(string key) => Wording.Write(culture, $"Look.{key}");

        Item<LookControl> Described(LookControl control)
            => new(control.Name) {
                Section = control switch {
                    LookControl.Setting { Effect: var id } => controls.Look.Effects.Find(id).Map(static effect => effect.Kind.Name),
                    LookControl.Variation => Some(Word("Control.Variations")),
                    LookControl.Choice or LookControl.Section => None,
                },
            };

        Seq<LookControl> Offered(Seq<LookControl> held)
            => [
                new LookControl.Section(Word("Control.Section")),
                .. controls.Variations.Count > 1 && !held.Exists(static control => control is LookControl.Choice)
                    ? Seq<LookControl>(new LookControl.Choice(Word("Control.Choice"), controls.Variations.Map(static variation => variation.Id).Strict())) : [],
                .. controls.Look.Effects.Effects.Bind(effect => effect.Settings
                    .Filter(setting => setting.Shape is StateShape.Value or StateShape.Choice
                        && !held.Exists(control => control is LookControl.Setting placed && placed.Effect == effect.Id && placed.Member == setting.Key))
                    .Map<LookControl>(setting => new LookControl.Setting(setting.Name, effect.Id, setting.Key))),
            ];

        Seq<Row<LookControl>> Settings(LookControl control)
            => [
                Row.Of<LookControl, string>(Word("Control.Name"), static held => Some(held.Name), static (held, name) => held with { Name = name }),
                .. control switch {
                    LookControl.Setting setting => (from member in setting.In(controls.Look.Effects)
                                                    from effect in controls.Look.Effects.Find(setting.Effect)
                                                    from scale in member.Measure(effect)
                                                    select Seq<Row<LookControl>>(
                                                        Limited("Control.Low", scale, scale.Low, static held => held.Low, static (held, low) => held with { Low = low }),
                                                        Limited("Control.High", scale, scale.High, static held => held.High, static (held, high) => held with { High = high }),
                                                        Limited("Control.Step", new Scale(scale.Notation).Above(0d), scale.Step, static held => held.Step, static (held, step) => held with { Step = step }))).IfNone([]),
                    LookControl.Choice => controls.Variations.Map<Row<LookControl>>(variation => Row.Of<LookControl, bool>(variation.Name,
                        held => held is LookControl.Choice choice ? Some(choice.Looks.Exists(look => look == variation.Id)) : None,
                        (held, on) => held is LookControl.Choice choice ? choice with {
                            Looks = on ? choice.Looks.Add(variation.Id).Distinct().Strict() : choice.Looks.Filter(look => look != variation.Id).Strict(),
                        } : held,
                        key: Some<Key>(PanelInterface.KeyOf(variation.Id)))),
                    LookControl.Variation or LookControl.Section => [],
                },
            ];

        Field<LookControl, double> Limited(string key, Scale scale, double natural, Func<LookControl.Setting, Option<double>> read, Func<LookControl.Setting, double, LookControl> write) {
            Option<double> rest = Some(natural).Filter(double.IsFinite);
            return Row.Of(new Property<LookControl, double>(new Key.Named(key), Word(key), held => held is LookControl.Setting setting ? read(setting) || rest : None) {
                Write = Some<Func<LookControl, double, Fin<LookControl>>>((held, value) => held is LookControl.Setting setting ? write(setting, value) : held),
                Domain = _ => new Domain<double>.Measured(scale),
                Default = Some<Func<LookControl, Option<double>>>(_ => rest),
            });
        }
    }
}
