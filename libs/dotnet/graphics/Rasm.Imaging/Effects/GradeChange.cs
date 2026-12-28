using System.Collections.Generic;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Wacton.Unicolour;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record GradeStep {
    private protected GradeStep(Effect effect, Key setting, string name) => (Effect, Setting, Name) = (effect, setting, name);

    public Effect Effect { get; }
    public Key Setting { get; }
    public string Name { get; }

    public abstract Fin<EffectChain> Over(EffectChain grade, float share = 1f);

    public abstract Fin<EffectChain> Without(EffectChain grade);

    public abstract Option<double> Share(EffectChain grade);

    private protected static Option<T> Switched<T>(float share, T after, T before)
        => share switch {
            >= 0.5f => Some(after),
            <= -0.5f => Some(before),
            _ => None,
        };
}

public sealed record GradeChange(EffectChain From, EffectChain To) {
    private sealed record StateCase : EffectReader<Type> {
        public override Type Read<T>(Effect<T> effect) => effect.State.GetType();
    }

    private sealed record Compared(Effect Before, Effect After, Property<Effect> Setting) : IShapeReader<Option<GradeStep>> {
        public Option<GradeStep> Read<T>() where T : notnull
            => Setting is Property<Effect, T> property && property.Write.IsSome
                ? from start in property.Read(Before)
                  from end in property.Read(After)
                  where !EqualityComparer<T>.Default.Equals(start, end)
                  select (GradeStep)new ValueStep<T>(Before, After, property, start, end)
                : None;
    }

    private sealed record ValueStep<T>(Effect Before, Effect After, Property<Effect, T> Member, T Start, T End) : GradeStep(After, Member.Key, Member.Name) where T : notnull {
        private Option<double> Difference
            => from start in Member.Number(Before)
               from end in Member.Number(After)
               select end - start;

        public override Fin<EffectChain> Over(EffectChain grade, float share = 1f)
            => Edited(grade, held => Difference.Bind(delta => Member.Changed(held, value => value + share * delta))
                .IfNone(() => Member.Read(held).Bind(current => Moved(current, share)).Match(Some: moved => Member.Written(held, moved), None: () => held)));

        public override Fin<EffectChain> Without(EffectChain grade) => Edited(grade, held => Member.Written(held, Start));

        public override Option<double> Share(EffectChain grade)
            => from held in Found(grade, After, Before.Id)
               from value in Member.Read(held)
               select Difference.Filter(static delta => delta is not 0d)
                   .Bind(delta => from start in Member.Number(Before) from number in Member.Number(held) select (number - start) / delta)
                   .IfNone(() => EqualityComparer<T>.Default.Equals(End, value) ? 1d : 0d);

        private Fin<EffectChain> Edited(EffectChain grade, Func<Effect, Fin<Effect>> write)
            => Found(grade, After, Before.Id).Match(Some: held => write(held).Bind(effect => grade.Applied(new EffectEdit.Replace(effect))), None: () => grade);

        private Option<T> Moved(T current, float share)
            => (current, Start, End) is (Unicolour color, Unicolour start, Unicolour end)
                ? Mixed(color, start, end, share) is T moved ? Some(moved) : None
                : Switched(share, End, Start);
    }

    private sealed record StateStep(Effect Before, Effect After) : GradeStep(After, new Key.Named(nameof(Effect.Kind)), After.Kind.Name) {
        public override Fin<EffectChain> Over(EffectChain grade, float share = 1f)
            => Switched(share, After, Before).Match(Some: template => Restated(grade, template), None: () => grade);

        public override Fin<EffectChain> Without(EffectChain grade) => Restated(grade, Before);

        public override Option<double> Share(EffectChain grade)
            => Found(grade, After, Before.Id).Map(held => held.Read(new StateCase()) == After.Read(new StateCase()) ? 1d : 0d);

        private Fin<EffectChain> Restated(EffectChain grade, Effect template)
            => Found(grade, After, Before.Id).Match(Some: held => grade.Applied(new EffectEdit.Replace(template with {
                Id = held.Id,
                On = held.On,
                Mix = held.Mix,
                Exposure = held.Exposure,
                Blend = held.Blend,
                Where = held.Where,
                Modulation = held.Modulation,
                Motions = held.Motions,
            })), None: () => grade);
    }

    private sealed record PresenceStep(Effect Placed, bool Adds) : GradeStep(Placed, new Key.Named(nameof(Effect.On)), Placed.Kind.Name) {
        public override Fin<EffectChain> Over(EffectChain grade, float share = 1f) => Moved(grade, Adds ? share : -share, leaves: !Adds);

        public override Fin<EffectChain> Without(EffectChain grade) => Moved(grade, Adds ? -1f : 1f, leaves: Adds);

        public override Option<double> Share(EffectChain grade) {
            double present = Found(grade, Placed, Placed.Id).Map(held => (double)held.Mix / float.Max(Placed.Mix, float.Epsilon)).IfNone(0d);
            return Adds ? present : 1d - present;
        }

        private Fin<EffectChain> Moved(EffectChain grade, float toward, bool leaves) {
            bool mixes = Placed.Kind.Mixes;
            float step = mixes ? toward : Switched(toward, 1f, -1f).IfNone(0f);
            return grade.Find(Placed.Id).Match(
                Some: held => (Gone: step <= -1f && (leaves || !mixes), mixes) switch {
                    (true, _) => grade.Applied(new EffectEdit.Remove(held.Id)),
                    (_, true) => grade.Applied(new EffectEdit.Replace(held with { Mix = float.Clamp(held.Mix + step * Placed.Mix, 0f, 1f) })),
                    _ => grade,
                },
                None: () => step > 0f ? grade.Applied(new EffectEdit.Insert(Placed with { Mix = float.Clamp(Placed.Mix * step, 0f, 1f) })) : grade);
        }
    }

    public Seq<GradeStep> Steps {
        get {
            Seq<Effect> remaining = From.Effects.Filter(effect => To.Find(effect.Id).IsNone);
            (Seq<Effect> removed, Seq<GradeStep> steps) = To.Effects.Fold((Remaining: remaining, Steps: Seq<GradeStep>()), (rows, after) => {
                Option<Effect> before = From.Find(after.Id) || rows.Remaining.Find(old => old.Kind == after.Kind);
                return (rows.Remaining.Filter(old => !before.Exists(held => held.Id == old.Id)),
                    rows.Steps + before.Map(held => Compare(held, after)).IfNone(() => [new PresenceStep(after, Adds: true)]));
            });
            return (steps + removed.Map<GradeStep>(static effect => new PresenceStep(effect, Adds: false))).Strict();
        }
    }

    // --- [CHANGES]

    public Fin<EffectChain> Over(EffectChain grade, float share = 1f)
        => share is 0f ? grade : Steps.FoldM(grade, (held, step) => step.Over(held, share)).As();

    public Fin<EffectChain> Without(GradeStep step) => step.Without(To);

    public float Share(EffectChain grade)
        => Steps.Choose(step => step.Share(grade)).Strict() switch {
            { IsEmpty: true } => 0f,
            var shares => float.Clamp((float)Enumerable.Average(shares), 0f, 1f),
        };

    private static Seq<GradeStep> Compare(Effect before, Effect after) {
        Seq<GradeStep> settings = after.Settings.Choose(property => property.Open(new Compared(before, after, property))).Strict();
        return before.Read(new StateCase()) == after.Read(new StateCase()) ? settings : new StateStep(before, after).Cons<GradeStep>(settings);
    }

    private static Option<Effect> Found(EffectChain grade, Effect sample, Guid alternate)
        => grade.Find(sample.Id) || grade.Find(alternate) || grade.Effects.Find(effect => effect.Kind == sample.Kind);

    private static Unicolour Mixed(Unicolour color, Unicolour from, Unicolour to, float share) {
        (double l, double a, double b) = color.GetRepresentation(ColourSpace.Oklab);
        (double l0, double a0, double b0) = from.GetRepresentation(ColourSpace.Oklab);
        (double l1, double a1, double b1) = to.GetRepresentation(ColourSpace.Oklab);
        return new(ColourSpace.Oklab, l + share * (l1 - l0), a + share * (a1 - a0), b + share * (b1 - b0));
    }
}
