using System.Collections.Generic;
using Rasm.Imaging.Effects;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Wacton.Unicolour;

namespace Darkroom.Looks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record GradeStep(Guid Effect, Key Setting, string Name, Func<EffectChain, float, Fin<EffectChain>> Apply,
    Func<EffectChain, Fin<EffectChain>> Reset, Func<EffectChain, Option<double>> Amount);

internal sealed record GradeChange(EffectChain From, EffectChain To) {
    private sealed record StateCase : EffectReader<Type> {
        public override Type Read<T>(Effect<T> effect) => effect.State.GetType();
    }

    private sealed record Compared(Effect Before, Effect After, Property<Effect> Setting) : IShapeReader<Option<GradeStep>> {
        public Option<GradeStep> Read<T>() where T : notnull
            => Setting is Property<Effect, T> property && property.Write.IsSome
                ? from before in property.Read(Before)
                  from after in property.Read(After)
                  where !EqualityComparer<T>.Default.Equals(before, after)
                  select Step(property, before, after)
                : None;

        private GradeStep Step<T>(Property<Effect, T> property, T before, T after) where T : notnull {
            Option<double> difference = from start in property.Number(Before) from end in property.Number(After) select end - start;
            return new(After.Id, property.Key, $"{After.Kind.Name} · {property.Name}", Apply, Reset, Amount);

            Fin<EffectChain> Applied(EffectChain grade, Func<Effect, Fin<Effect>> write)
                => Find(grade, After, Before.Id).Match(
                    Some: held => write(held).Bind(effect => grade.Applied(new EffectEdit.Replace(effect))),
                    None: () => grade);

            Fin<EffectChain> Reset(EffectChain grade) => Applied(grade, held => property.Written(held, before));

            Fin<EffectChain> Apply(EffectChain grade, float share) => Applied(grade, held =>
                difference.Bind(delta => property.Changed(held, value => value + share * delta)).IfNone(() => property.Read(held).Map(current => (current, before, after) is (Unicolour color, Unicolour start, Unicolour end)
                        && Moved(color, start, end, share) is T moved ? property.Written(held, moved)
                        : share >= 0.5f ? property.Written(held, after) : share <= -0.5f ? property.Written(held, before) : held).IfNone(held)));

            Option<double> Amount(EffectChain grade)
                => from held in Find(grade, After, Before.Id)
                   from value in property.Read(held)
                   select difference.Filter(static delta => delta is not 0d)
                       .Bind(delta => property.Number(Before).Bind(start => property.Number(held).Map(number => (number - start) / delta)))
                       .IfNone(() => EqualityComparer<T>.Default.Equals(after, value) ? 1d : 0d);
        }
    }

    internal Seq<GradeStep> Steps => Matched(From, To).Bind(pairs => (pairs.Before, pairs.After) switch {
        ( { IsSome: true }, { IsSome: true }) => pairs.Before.Bind(before => pairs.After.Map(after => Shared(before, after))).IfNone([]),
        ( { IsSome: true }, _) => pairs.Before.Map(effect => Presence(effect, adds: false)).ToSeq(),
        (_, { IsSome: true }) => pairs.After.Map(effect => Presence(effect, adds: true)).ToSeq(),
        _ => [],
    }).Strict();

    internal Fin<EffectChain> Over(EffectChain grade, float share = 1f)
        => share is 0f ? grade : Steps.FoldM(grade, (held, step) => step.Apply(held, share)).As();

    internal Fin<EffectChain> Without(GradeStep step) => step.Reset(To);

    internal float Share(EffectChain grade)
        => Steps.Choose(step => step.Amount(grade)).Strict() switch {
            { IsEmpty: true } => 0f,
            var readings => float.Clamp((float)(Enumerable.Sum(readings) / readings.Count), 0f, 1f),
        };

    private static Seq<GradeStep> Shared(Effect before, Effect after) {
        Seq<GradeStep> settings = after.Settings.Choose(property => property.Open(new Compared(before, after, property))).Strict();
        return before.Read(new StateCase()) == after.Read(new StateCase()) ? settings : new GradeStep(after.Id,
            new Key.Named(nameof(Effect.Kind)), after.Kind.Name,
            (grade, share) => share >= 0.5f ? Replace(grade, after) : share <= -0.5f ? Replace(grade, before) : grade,
            grade => Replace(grade, before),
            grade => Find(grade, after, before.Id).Map(held => held.Read(new StateCase()) == after.Read(new StateCase()) ? 1d : 0d)).Cons(settings);

        Fin<EffectChain> Replace(EffectChain grade, Effect template)
            => Find(grade, after, before.Id).Match(Some: held => grade.Applied(new EffectEdit.Replace(template with {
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

    private static Seq<(Option<Effect> Before, Option<Effect> After)> Matched(EffectChain from, EffectChain to) {
        Seq<Effect> remaining = from.Effects.Filter(effect => to.Find(effect.Id).IsNone);
        (Seq<Effect> unpaired, Seq<(Option<Effect> Before, Option<Effect> After)> pairs) = to.Effects.Fold(
            (Remaining: remaining, Pairs: Seq<(Option<Effect>, Option<Effect>)>()), (rows, effect) => {
                Option<Effect> before = from.Find(effect.Id) || rows.Remaining.Find(old => old.Kind == effect.Kind);
                return (rows.Remaining.Filter(old => !before.Exists(held => held.Id == old.Id)), rows.Pairs.Add((before, Some(effect))));
            });
        return toSeq(pairs.Concat(unpaired.Map(static effect => (Before: Some(effect), After: Option<Effect>.None))));
    }

    private static Option<Effect> Find(EffectChain grade, Effect sample, Guid alternate = default)
        => grade.Find(sample.Id) || grade.Find(alternate) || grade.Effects.Find(effect => effect.Kind == sample.Kind);

    private static GradeStep Presence(Effect effect, bool adds) {
        Key key = new Key.Named(nameof(Effect.On));
        return new(effect.Id, key, effect.Kind.Name,
            (grade, share) => Place(grade, effect, adds, share),
            grade => Place(grade, effect, !adds, 1f),
            grade => Some(Find(grade, effect).Map(held => (double)held.Mix / float.Max(effect.Mix, float.Epsilon))
                .Map(value => adds ? value : 1d - value).IfNone(adds ? 0d : 1d)));
    }

    private static Fin<EffectChain> Place(EffectChain grade, Effect effect, bool adds, float share)
        => grade.Find(effect.Id).Match(
            Some: held => !effect.Kind.Mixes
                ? (adds ? share <= -0.5f : share >= 0.5f) ? grade.Applied(new EffectEdit.Remove(held.Id)) : grade
                : adds ? grade.Applied(new EffectEdit.Replace(held with { Mix = float.Clamp(held.Mix + share * effect.Mix, 0f, 1f) }))
                : share >= 1f ? grade.Applied(new EffectEdit.Remove(held.Id))
                : grade.Applied(new EffectEdit.Replace(held with { Mix = float.Clamp(held.Mix - share * effect.Mix, 0f, 1f) })),
            None: () => adds && (effect.Kind.Mixes ? share > 0f : share >= 0.5f)
                ? grade.Applied(new EffectEdit.Insert(effect with { Mix = effect.Kind.Mixes ? float.Clamp(effect.Mix * share, 0f, 1f) : effect.Mix }))
                : grade);

    private static Unicolour Moved(Unicolour color, Unicolour from, Unicolour to, float share) {
        (double l, double a, double b) = color.GetRepresentation(ColourSpace.Oklab);
        (double l0, double a0, double b0) = from.GetRepresentation(ColourSpace.Oklab);
        (double l1, double a1, double b1) = to.GetRepresentation(ColourSpace.Oklab);
        return new(ColourSpace.Oklab, l + share * (l1 - l0), a + share * (a1 - a0), b + share * (b1 - b0));
    }
}

internal sealed record LookBasis(Guid Look, EffectChain Effects);
