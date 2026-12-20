using Darkroom.Interface.Grading;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing;
using System.Globalization;

namespace Darkroom.Interface.Filmstrips;

internal closed record StripContent {
    internal sealed record Looks : StripContent;
    internal sealed record Strengths(StripSource.Strengths Source) : StripContent;
    internal sealed record Views : StripContent;
    internal sealed record Levels : StripContent;
    internal sealed record Night : StripContent;
}

internal closed record StripSource {
    internal sealed record Looks : StripSource;
    internal sealed record Family(EffectFamily Kind) : StripSource;
    internal sealed record Strengths(Guid Effect, Key Setting) : StripSource;
}

internal sealed record TestBand(Key Id, string Label, bool Current, Fin<Option<EffectChain>> Grade, Func<DarkroomState, Fin<IO<Unit>>> Pick) {
    internal Option<EffectChain> Chain => Grade.ToOption().Flatten();
}

internal sealed record TestStrip(StripSource Source, int StepZoom = 0,
    Option<(Key Id, long Started)> Filling = default) {
    internal Guid Session { get; } = Guid.CreateVersion7();
    internal ComparisonPage Comparison => new(Session, Page);
    public int Page { get; init; }

    internal int PageCount(DarkroomState room) => Source is StripSource.Looks ? ComparisonPage.Count(room.Looks.Stacks.Count) : 1;

    internal int PageOf(DarkroomState room) => ComparisonPage.Clamped(Page, PageCount(room));

    internal TestStrip AtLook(DarkroomState room, Option<Guid> look)
        => this with {
            Page = look.Bind(id => room.Looks.Stacks.Map((saved, index) => (saved.Id, Index: index))
            .Find(item => item.Id == id).Map(static item => item.Index / ComparisonPage.Length)).IfNone(0)
        };

    public Fin<TestStrip> Zoom(Scale scale, int shift) {
        TestStrip next = this with { StepZoom = StepZoom + shift };
        return Step(scale) == next.Step(scale) ? Error.New(DarkroomWords.Write(LocalText.Culture,
            shift > 0 ? "Refusal.Strip.FullRange" : "Refusal.Strip.SmallestStep")) : next;
    }

    private static readonly Property<Effect, float> s_exposure = Effect.Setting(static (SceneExposure exposure) => exposure.Stops);

    public Seq<TestBand> Bands(DarkroomState room) {
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        return Source switch {
            StripSource.Looks => LookBands(room, format.Culture),
            StripSource.Family family => new TestBand(new Key.Named(nameof(EffectChain)), DarkroomWords.Write(format.Culture, "Strip.AsItIs"), Current: true, Some(room.Stack), static _ => unitIO)
                .Cons(EffectGallery.Available(room.Stack).Filter(kind => kind.Family == family.Kind).Map(kind =>
                    EffectGallery.Tried(room.Stack, kind).ToOption().Map(trial =>
                        new TestBand(DarkroomInterface.KeyOf(kind.Id), kind.Name, Current: false, Some(trial.Stack), state => state.Apply(trial.Edit)))).Somes()),
            StripSource.Strengths strengths => room.Stack.Find(strengths.Effect)
                .Bind(effect => effect.Read(new Strength(strengths.Setting)).Bind(property => Around(room.Stack, effect, property, format)))
                .IfNone([]),
        };
    }

    private Seq<TestBand> LookBands(DarkroomState room, CultureInfo culture) {
        bool edited = room.LookChanged;
        Seq<TestBand> baseline = [
            new(new Key.Named(nameof(DarkroomView.ModelReference)), DarkroomWords.Write(culture, "Strip.Model"), room.ShowingModel, Option<EffectChain>.None, static state => DarkroomState.Write(state.Document,
                view => view with { ModelReference = Some(state.Picture.SourceId), Preview = None })),
            .. Conversions.Present(edited, new TestBand(new Key.Named(nameof(DarkroomState.Stack)), DarkroomWords.Write(culture, "Strip.Edits"), !room.ShowingModel,
                Some(room.Stack), static state => DarkroomState.Write(state.Document,
                    static view => view with { ModelReference = None, Preview = None }))).ToSeq(),
        ];
        return baseline + ComparisonPage.Of(room.Looks.Stacks, Page).Map(look => {
            string label = look.DisplayName(culture);
            bool current = !edited && room.BaseLook.Exists(held => held.Id == look.Id);
            Fin<EffectChain> grade = current ? room.Stack : room.Picture.Frame.Match(
                Some: frame => LookLibrary.ForFrame(look, room.Stack, frame),
                None: () => room.Looks.Resolve(Some(look.Id), room.Stack));
            return new TestBand(DarkroomInterface.KeyOf(look.Id), label, current && !room.ShowingModel, grade.Map(static stack => Some(stack)),
                state => grade.Map(_ => when(!current, LookLibrary.Apply(state.Document, look, DarkroomWords.AppliedLook(label, culture))).As()
                    >> DarkroomState.Write(state.Document, static view => view with { ModelReference = None, Preview = None })));
        });
    }

    private double Step(Scale scale) {
        (double low, double high) = scale.Usual.IfNone((scale.Low.At, scale.High.At));
        double range = high - low;
        double divisions = Source is StripSource.Strengths strengths && strengths.Setting == s_exposure.Key ? 16d : 9d;
        double initial = double.IsFinite(range) ? range / divisions : double.Max(scale.Step, 1d);
        return double.Min(double.Max(double.ScaleB(initial, StepZoom), double.Min(scale.Step, initial)), (scale.High.At - scale.Low.At) / 4d);
    }

    internal sealed record Strength(Key Setting) : EffectReader<Option<Property<Effect>>> {
        public override Option<Property<Effect>> Read<T>(Effect<T> effect)
            => effect.Kind.Strength.Filter(main => main.Key == Setting)
                || Property.Derived<T>().Find(member => member.Key == Setting).Map(member => member.Under<Effect>(
                    static held => held is Effect<T> typed ? Some(typed.State) : None,
                    static (held, state) => held is Effect<T> typed ? typed with { State = state } : Fault.Of(DarkroomReason.Missing, held.Id)));
    }

    private Option<Seq<TestBand>> Around(EffectChain stack, Effect effect, Property<Effect> property, QuantityFormat format)
        => from scale in property.Measure(effect)
           let step = Step(scale)
           where double.IsFinite(step) && step > 0d
           from center in property.Number(effect)
           select Sample(stack, effect, property, format, scale, center, step);

    private static Seq<TestBand> Sample(EffectChain stack, Effect effect, Property<Effect> property, QuantityFormat format, Scale scale, double center, double step) {
        const int count = 5;
        int intervals = count - 1;
        double low = double.Clamp(center - intervals * step / 2d, scale.Low.At, double.Max(scale.Low.At, scale.High.At - intervals * step));
        int nearest = int.CreateSaturating(double.Round((center - low) / step, MidpointRounding.ToEven));
        return toSeq(Range(0, count)).Choose(index => {
            double sample = index == nearest ? center : low + index * step;
            Fin<EffectEdit.Replace> Edited(Effect held)
                => property.Changed(held, _ => sample).ToFin(Fault.Of(DarkroomReason.Missing, property.Key)).Bind(identity)
                    .Map(changed => new EffectEdit.Replace(changed with { On = true }));
            return from edit in Edited(effect).ToOption()
                   from result in stack.Applied(edit).ToOption()
                   select new TestBand(new Key.Ordinal((uint)index), property.Said(edit.Effect, format), effect.On && index == nearest, Some(result),
                       state => state.Stack.Find(effect.Id).ToFin(Fault.Of(DarkroomReason.Missing, effect.Id)).Bind(Edited).Map(state.Apply));
        });
    }
}
