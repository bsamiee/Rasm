using System.Collections.Generic;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record VariationAxis {
    public sealed record Place(CoverageSource Source) : VariationAxis;

    public sealed record Time(MotionCurve Curve) : VariationAxis;

    public sealed record Element : VariationAxis;

    public bool Alike(VariationAxis other)
        => GetType() == other.GetType() && (this is not Place own || other is not Place others || own.Source.Alike(others.Source));
}

public sealed record EffectVariation {
    internal sealed record Slots(Property<Effect> Value, Property<Effect, Option<Coverage>> Follows, Property<Effect, float> Least);

    internal sealed class Settings {
        internal Seq<Property<Effect>> Members { get; }
        internal Func<Key, Option<Slots>> At { get; }
        internal Seq<IGrouping<Key, Property<Effect, float>>> Elements { get; }

        internal Settings(Seq<Property<Effect>> members) {
            Members = members;
            Elements = toSeq(members.OfType<Property<Effect, float>>()
                .Where(static member => member.Key is Key.Path { Segments: [.., Key.Named { Name: nameof(Scatter.SizeVariation) or nameof(Scatter.BrightnessVariation) }] })
                .GroupBy(static member => Property.Keyed(member.Key.Segments.Init))).Strict();
            FrozenDictionary<Key, Property<Effect>> fields = members.ToFrozenDictionary(static member => member.Key);
            At = memoUnsafe((Key setting) => {
                Key parent = setting is Key.Path { Segments: [.., Key.Named { Name: nameof(Varying<>.Value) }] } path ? Property.Keyed(path.Segments.Init) : setting;
                return fields.GetValueOrDefault(parent) switch {
                    Property<Effect, Option<Varying<float>>> number => Some(Focused(number.Inside())),
                    Property<Effect, Option<Varying<ShortSideLength>>> length => Some(Focused(length.Inside())),
                    _ => (fields.GetValueOrDefault(s_follows.Under(parent)), fields.GetValueOrDefault(s_value.Under(parent)), fields.GetValueOrDefault(s_least.Under(parent))) switch {
                        (Property<Effect, Option<Coverage>> follows, { } value, Property<Effect, float> least) => Some(new Slots(value, follows, least)),
                        _ => Option<Slots>.None,
                    },
                };
            });
        }

        private static Slots Focused<T>(Property<Effect, Varying<T>> selected) where T : notnull
            => new(Property.Of(static (Varying<T> entry) => entry.Value).Under(selected),
                Property.Of(static (Varying<T> entry) => entry.Follows).Under(selected),
                Property.Of(static (Varying<T> entry) => entry.Least).Under(selected));
    }

    private static readonly Key s_value = new Key.Named(nameof(Varying<>.Value));
    private static readonly Key s_least = new Key.Named(nameof(Varying<>.Least));
    private static readonly Key s_follows = new Key.Named(nameof(Varying<>.Follows));

    private readonly Slots _slots;

    public Effect Effect { get; private init; }

    private EffectVariation(Effect effect, Slots slots) => (Effect, _slots) = (effect, slots);

    public Property<Effect> Setting => _slots.Value;
    public bool Applies => Effect.Kind.Mixes && Setting.Number(Effect).IsSome;
    public Seq<Property<Effect, float>> Elements {
        get {
            Seq<IGrouping<Key, Property<Effect, float>>> groups = Effect.StateSettings.Elements;
            return (groups.Find(group => Setting.Key.Within(group.Key)) || groups.Head).Map(static group => toSeq(group)).IfNone([]);
        }
    }

    public Option<VariationAxis> Axis
        => Moving.Map<VariationAxis>(static curve => new VariationAxis.Time(curve))
            || (Differs ? Some<VariationAxis>(new VariationAxis.Element()) : Layers.Head.Map<VariationAxis>(static layer => new VariationAxis.Place(layer.Source)));

    public Seq<CoverageLayer> Layers => _slots.Follows.Read(Effect).Flatten().Map(static value => value.Layers).IfNone([]);

    public Option<(double First, double Second)> Ends
        => Keys.Map(static keys => (First: keys.Points[0].Value, Second: keys.Points[keys.Points.Count - 1].Value))
            || (from layer in Layers.Head
                from end in Setting.Number(Effect)
                let floor = Least
                select (First: end * double.Lerp(floor, 1d, (float)layer.At(Fraction.MinValue)),
                        Second: end * double.Lerp(floor, 1d, (float)layer.At(Fraction.MaxValue))));

    private Option<MotionCurve> Moving => Effect.Motions.Find(motion => motion.Setting == Setting.Key).Map(static motion => motion.Curve);
    private Option<MotionCurve.Keys> Keys => Moving.Bind(static curve => curve is MotionCurve.Keys { Points.Count: >= 2 } keys ? Some(keys) : None);
    private bool Differs => Moving.IsNone && Elements.Exists(element => element.Read(Effect).Exists(static value => value is not 0f));
    private float Least => _slots.Least.Read(Effect).IfNone(0f);

    // --- [READINGS]

    public static Option<EffectVariation> Of(Effect effect, Key setting)
        => (effect.StateSettings.At(setting) || effect.Kind.Main.Filter(main => main.Key == setting).Map(static main => new Slots(main,
                Property.Of(static (Effect held) => held.Mix.Follows), Property.Of(static (Effect held) => held.Mix.Least))))
            .Map(slots => new EffectVariation(effect, slots));

    public static Property<Effect, (double First, double Second)> EndsOf(Property<Effect> setting)
        => new(setting.Key, setting.Name, effect => Of(effect, setting.Key).Bind(static varied => varied.Ends)) {
            Domain = effect => new Domain<(double First, double Second)>.Measured(setting.Measure(effect).IfNone(Scale.Free)),
            Write = Some<Func<Effect, (double First, double Second), Fin<Effect>>>((effect, ends) =>
                Of(effect, setting.Key).ToFin(Fault.Of(ImagingReason.Missing, setting.Key)).Bind(varied => varied.WithEnds(ends))),
        };

    public Option<MotionCurve> Over(NodaTime.Duration length)
        => (Ends || Setting.Number(Effect).Map(value => (First: Setting.Measure(Effect).IfNone(Scale.Free).Nearest(value * Least).At, Second: value)))
            .Map<MotionCurve>(ends => new MotionCurve.Keys([
                new MotionKey(NodaTime.Duration.Zero, ends.First, Easing.Linear), new MotionKey(length, ends.Second, Easing.Linear),
            ]));

    // --- [EDITS]

    public Fin<Effect> Along(Option<VariationAxis> axis)
        => from evened in Differs ? Elements.FoldM(Effect, static (current, field) => field.Written(current, 0f)).As() : Effect
           let still = this with { Effect = evened with { Motions = evened.Motions.Filter(motion => motion.Setting != Setting.Key).Strict() } }
           from whole in still.WithLayers([]).Bind(clear => _slots.Least.Written(clear, 0f))
           from varied in axis.Match(
               Some: chosen => chosen switch {
                   VariationAxis.Place { Source: var source } =>
                       still.WithLayers(still.Layers.Head.Map(layer => layer with { Source = source }).IfNone(source).Cons(still.Layers.Skip(1))),
                   VariationAxis.Time { Curve: var curve } => whole with { Motions = whole.Motions.Add(new Motion(Setting.Key, curve)) },
                   VariationAxis.Element => Elements.FoldM(whole, static (current, field) =>
                       field.Read(current).Exists(static held => held is not 0f) ? current : field.Written(current, 1f)).As(),
               },
               None: () => whole)
           from kept in Ends.Filter(_ => Moving.IsSome && axis.Exists(static chosen => chosen is VariationAxis.Place))
               .Map(ends => (this with { Effect = varied }).WithEnds(ends)).IfNone(varied)
           select kept;

    public Fin<Effect> Swapped()
        => Keys.IsSome
            ? Ends.Map(ends => WithEnds((ends.Second, ends.First))).IfNone(Effect)
            : Leading(static layer => layer.Response.Reversed().Map(response => layer with { Response = response }));

    public Fin<Effect> WithLayers(Seq<CoverageLayer> layers)
        => _slots.Follows.Written(Effect, layers.IsEmpty ? None : Some(new Coverage(layers)));

    public Fin<Effect> WithEnds((double First, double Second) ends)
        => Keys.Match(
            Some: keys => {
                MotionCurve.Keys next = keys with {
                    Points = keys.Points.Map((point, index) => index switch {
                        0 => point with { Value = ends.First },
                        var at when at == keys.Points.Count - 1 => point with { Value = ends.Second },
                        _ => point,
                    }).Strict(),
                };
                return Effect with { Motions = Effect.Motions.Map(motion => motion.Setting == Setting.Key ? motion with { Curve = next } : motion).Strict() };
            },
            None: () => Spread(ends.First, ends.Second));

    private Fin<Effect> Leading(Func<CoverageLayer, Fin<CoverageLayer>> change)
        => Layers.Head.Match(Some: layer => change(layer).Bind(next => WithLayers(next.Cons(Layers.Skip(1)))), None: () => Effect);

    private Fin<Effect> Spread(double start, double end) {
        bool reversed = double.Abs(start) > double.Abs(end);
        double high = reversed ? start : end;
        float share = high is 0d ? 0f : (float)((reversed ? end : start) / high);
        return Setting.Changed(Effect, _ => high).ToFin(Fault.Of(ImagingReason.Mismatch, Setting.Key)).Bind(identity)
            .Bind(changed => _slots.Least.Written(changed, share)).Bind(static changed => changed.Supported)
            .Bind(changed => (this with { Effect = changed }).Leading(layer => Whole(layer, reversed)));
    }

    private static Fin<CoverageLayer> Whole(CoverageLayer layer, bool reversed) {
        float before = (float)layer.At(Fraction.MinValue);
        float after = (float)layer.At(Fraction.MaxValue);
        return layer.Response.With(layer.Response.Knots.Map(knot => {
            float current = (float)(layer.Inverted ? knot.Y.Complement : knot.Y);
            float progress = before.Equals(after) ? (float)knot.X : (current - before) / (after - before);
            Fraction next = Fraction.Clamped(reversed ? 1f - progress : progress);
            return knot with { Y = layer.Inverted ? next.Complement : next };
        })).Map(response => layer with { Response = response });
    }
}
