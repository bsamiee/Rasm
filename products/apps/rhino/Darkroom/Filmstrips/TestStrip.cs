using System.Globalization;
using Darkroom.Grading;
using Darkroom.Looks;
using Darkroom.Pictures;
using Darkroom.Styles;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color.Grading;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;

namespace Darkroom.Filmstrips;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record StripContent {
    internal sealed record Looks : StripContent;
    internal sealed record Strengths(StripSource.Strengths Source) : StripContent;
    internal sealed record Views : StripContent;
    internal sealed record Levels : StripContent;
    internal sealed record Night : StripContent;
}

internal closed record StripSource {
    internal sealed record Looks : StripSource;
    internal sealed record LookSettings(Guid Look) : StripSource;
    internal sealed record Family(EffectFamily Kind) : StripSource;
    internal sealed record Strengths(Guid Effect, Key Setting) : StripSource;
}

internal sealed record TestBand(Key Id, string Label, bool Current, Fin<Option<EffectChain>> Grade, Func<Workspace, Fin<IO<Unit>>> Pick) {
    internal Option<EffectChain> Chain => Grade.ToOption().Flatten();
}

internal sealed record TestStrip(StripSource Source, int StepZoom = 0,
    Option<(Key Id, long Started)> Filling = default) {
    private static readonly Property<Effect, float> s_exposure = Effect.Setting(static (SceneExposure exposure) => exposure.Stops);

    internal Guid Session { get; } = Guid.CreateVersion7();
    public int Page { get; init; }
    internal ComparisonPage Comparison => new(Session, Page);

    internal int PageCount(Workspace workspace) => Source switch {
        StripSource.Looks => ComparisonPage.Count(workspace.Looks.Stacks.Count),
        StripSource.LookSettings selected => workspace.Looks.FindStack(selected.Look)
            .Map(look => ComparisonPage.Count(workspace.Looks.Variations(look).Count + 5)).IfNone(1),
        StripSource.Family or StripSource.Strengths => 1,
    };

    internal int PageOf(Workspace workspace) => ComparisonPage.Clamped(Page, PageCount(workspace));

    internal static IO<Unit> Open(Workspace workspace, StripSource source, Option<Guid> look = default)
        => Workspace.Write(workspace.Document, view => {
            Workspace live = workspace with { View = view };
            return (live.Walled ? live.ShutWall() : live).Tooled(Some<PictureTool>(new PictureTool.Strip(new TestStrip(source).AtLook(live, look)))).View;
        });

    private TestStrip AtLook(Workspace workspace, Option<Guid> look)
        => this with {
            Page = look.Bind(id => workspace.Looks.Stacks.Map((saved, index) => (saved.Id, Index: index))
            .Find(item => item.Id == id).Map(static item => item.Index / ComparisonPage.Length)).IfNone(0)
        };

    public Fin<TestStrip> Zoom(Scale scale, int shift) {
        TestStrip next = this with { StepZoom = StepZoom + shift };
        return Step(scale) == next.Step(scale) ? Error.New(Wording.Write(LocalText.Culture,
            shift > 0 ? "Refusal.Strip.FullRange" : "Refusal.Strip.SmallestStep")) : next;
    }

    public Seq<TestBand> Bands(Workspace workspace) {
        QuantityFormat format = RhinoQuantities.Of(workspace.Document);
        return Source switch {
            StripSource.Looks => LookBands(workspace, format.Culture),
            StripSource.LookSettings selected => workspace.Looks.FindStack(selected.Look).Map(look => SettingsBands(workspace, look, format)).IfNone([]),
            StripSource.Family family => new TestBand(new Key.Named(nameof(EffectChain)), Wording.Write(format.Culture, "Strip.AsItIs"), Current: true, Some(workspace.Stack), static _ => unitIO)
                .Cons(EffectGallery.Available(workspace.Stack).Filter(kind => kind.Family == family.Kind).Map(kind =>
                    EffectGallery.Tried(workspace.Stack, kind).ToOption().Map(trial =>
                        new TestBand(new Key.Named(kind.Key), kind.Name, Current: false, Some(trial.Stack), state => state.Apply(trial.Edit)))).Somes()),
            StripSource.Strengths strengths => workspace.Stack.Find(strengths.Effect)
                .Bind(effect => Strength(effect, strengths.Setting).Bind(property => Around(workspace.Stack, effect, property, format)))
                .IfNone([]),
        };
    }

    private Seq<TestBand> LookBands(Workspace workspace, CultureInfo culture) {
        bool edited = workspace.LookChanged;
        Seq<TestBand> baseline = [
            new(new Key.Named(nameof(WorkspaceView.ModelReference)), Wording.Write(culture, "Strip.Model"), workspace.ShowingModel, Option<EffectChain>.None, static state => Workspace.Write(state.Document,
                view => view with { ModelReference = Some(state.Picture.SourceId), Preview = None })),
            .. Conversions.Present(edited, new TestBand(new Key.Named(nameof(Workspace.Stack)), Wording.Write(culture, "Strip.Edits"), !workspace.ShowingModel,
                Some(workspace.Stack), static state => Workspace.Write(state.Document,
                    static view => view with { ModelReference = None, Preview = None }))).ToSeq(),
        ];
        return baseline + ComparisonPage.Of(workspace.Looks.Stacks, Page).Map(look => {
            string label = look.DisplayName(culture);
            bool current = !edited && workspace.BaseLook.Exists(held => held.Id == look.Id);
            Fin<EffectChain> grade = current ? workspace.Stack : workspace.Picture.Frame.Match(
                Some: frame => LookLibrary.ForFrame(look, workspace.Stack, frame),
                None: () => workspace.Looks.Resolve(Some(look.Id), workspace.Stack));
            return new TestBand(PanelInterface.KeyOf(look.Id), label, current && !workspace.ShowingModel, grade.Map(static stack => Some(stack)),
                state => grade.Map(_ => when(!current, LookLibrary.Apply(state.Document, look, Wording.AppliedLook(label, culture))).As()
                    >> Workspace.Write(state.Document, static view => view with { ModelReference = None, Preview = None })));
        });
    }

    private double Step(Scale scale) {
        (double low, double high) = scale.Usual.IfNone((scale.Low.At, scale.High.At));
        double range = high - low;
        double divisions = Source is StripSource.Strengths strengths && strengths.Setting == s_exposure.Key ? 16d : 9d;
        double initial = double.IsFinite(range) ? range / divisions : double.Max(scale.Step, 1d);
        return double.Min(double.Max(double.ScaleB(initial, StepZoom), double.Min(scale.Step, initial)), (scale.High.At - scale.Low.At) / 4d);
    }

    internal static Option<Property<Effect>> Strength(Effect effect, Key setting)
        => effect.Kind.Strength.Filter(main => main.Key == setting) || effect.Settings.Find(member => member.Key == setting);

    private Seq<TestBand> SettingsBands(Workspace workspace, Look.Stack look, QuantityFormat format) {
        LookControls controls = workspace.Looks.Controls(look);
        EffectChain baseline = workspace.ActiveLook == Some(look.Id) ? workspace.Stack : look.Effects;
        Property<EffectChain, float> strength = controls.Settings[0];
        Seq<TestBand> examples = Seq(0f, 0.25f, 0.5f, 0.75f, 1f).Map(value => At(strength, value,
            format.Write(Scale.Percent.Notation, value), new Key.Named(value.ToString("R", CultureInfo.InvariantCulture)).Under(strength.Key)));
        return ComparisonPage.Of(examples + controls.Settings.Tail.Map(variation => At(variation, 1f, variation.Name, variation.Key)), Page);

        TestBand At(Property<EffectChain, float> setting, float value, string label, Key id) => new(id, label,
            workspace.ActiveLook == Some(look.Id) && setting.Read(baseline).Exists(current => current == value),
            setting.Written(baseline, value).Map(Some), state => setting.Written(baseline, value).Map(grade =>
                DocumentGrade.Of(state.Document).Write(new Commit<DocumentGrade>(label, _ => new DocumentGrade(grade, Some(look.Id))))));
    }

    private Option<Seq<TestBand>> Around(EffectChain stack, Effect effect, Property<Effect> property, QuantityFormat format)
        => from scale in property.Measure(effect)
           let step = Step(scale)
           where double.IsFinite(step) && step > 0d
           from center in property.Number(effect)
           select Sample(stack, effect, property, format, scale, center, step);

    private static Seq<TestBand> Sample(EffectChain stack, Effect effect, Property<Effect> property, QuantityFormat format, Scale scale, double center, double step) {
        const int Count = 5;
        const int Intervals = Count - 1;
        double low = double.Clamp(center - Intervals * step / 2d, scale.Low.At, double.Max(scale.Low.At, scale.High.At - Intervals * step));
        int nearest = int.CreateSaturating(double.Round((center - low) / step, MidpointRounding.ToEven));
        Key subject = property.Key.Under(PanelInterface.KeyOf(effect.Id)).Under(new Key.Named(nameof(StripContent.Strengths)));
        Key At(double value) => new Key.Named(value.ToString("R", CultureInfo.InvariantCulture)).Under(subject);
        TestBand baseline = new(effect.On ? At(center) : new Key.Named(nameof(Effect.On)).Under(subject),
            effect.On ? property.Said(effect, format) : Wording.Write(format.Culture, "Strip.AsItIs"),
            Current: true, Some(stack), static _ => unitIO);
        Seq<TestBand> candidates = toSeq(Range(0, Count)).Choose(index => index == nearest && effect.On
            ? Some(baseline)
            : from clicked in Edited(effect, index == nearest ? center : low + index * step).ToOption()
              from value in property.Number(clicked.Effect)
              where !effect.On || !value.Equals(center)
              from result in stack.Applied(clicked).ToOption()
              select new TestBand(At(value), property.Said(clicked.Effect, format), Current: false, Some(result),
                  state => state.Stack.Find(effect.Id).ToFin(Fault.Of(FinishingReason.Missing, effect.Id)).Bind(held => Edited(held, value)).Map(state.Apply)));
        Seq<TestBand> realized = toSeq(candidates.DistinctBy(static band => band.Id)).Strict();
        return effect.On ? realized : baseline.Cons(realized);

        Fin<EffectEdit.Replace> Edited(Effect held, double value)
            => property.Changed(held, _ => value).ToFin(Fault.Of(FinishingReason.Missing, property.Key)).Bind(identity)
                .Map(changed => new EffectEdit.Replace(changed with { On = true }));
    }
}
