using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Particles;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record VariationSource {
    public sealed record Area(CoverageSource Source) : VariationSource;

    public sealed record Time(NodaTime.Duration Length) : VariationSource;

    public sealed record Element : VariationSource;
}

public sealed record EffectVariation {
    private sealed record Slots(Property<Effect> Value) {
        internal Option<Property<Effect, Option<Coverage>>> Follows { get; init; }
        internal Option<Property<Effect, float>> Least { get; init; }
    }

    private static class Settings<T> where T : class, IEffect<T> {
        internal static readonly Func<(Type State, Key Setting), Option<Slots>> s_slots =
            memoUnsafe(static ((Type State, Key Setting) key) => StateShape.Of(key.State).Read(new SlotShape<T>(key.Setting)));
    }

    private sealed record SlotReader(Key Setting) : EffectReader<Option<Slots>> {
        public override Option<Slots> Read<T>(Effect<T> effect) => Settings<T>.s_slots((effect.State.GetType(), Setting));
    }

    private sealed record SlotShape<T>(Key Setting) : IShapeReader<Option<Slots>> where T : class, IEffect<T> {
        public Option<Slots> Read<TCase>() where TCase : notnull {
            Seq<Property<TCase>> members = Property.Derived<TCase>();
            Option<Seq<Key>> parent = members
                .Choose(property => property is Property<TCase, Option<Coverage>> { Key: Key.Path { Segments: var path } } && path.Last == Some(s_follows)
                    ? Some(toSeq(path.Take(path.Count - 1)))
                    : None)
                .Find(path => Setting == Parent(path) || Setting == s_value.Under(Parent(path)));
            return parent.Bind(path => {
                Key value = s_value.Under(new Key.Path(path));
                return members.Find(property => property.Key == value)
                    .Map(property => new Slots(property.Under<Effect>(State<TCase>, Written)) {
                        Follows = Some(Property.Of<TCase, Option<Coverage>>(path.Add(s_follows)).Under<Effect>(State<TCase>, Written)),
                        Least = Some(Property.Of<TCase, float>(path.Add(s_least)).Under<Effect>(State<TCase>, Written)),
                    });
            }) || members.Find(property => property.Key == Setting || s_value.Under(property.Key) == Setting).Bind(property => property switch {
                Property<TCase, Option<Varying<float>>> number => Some(Optional(number)),
                Property<TCase, Option<Varying<ShortSideLength>>> length => Some(Optional(length)),
                _ => None,
            });
        }

        private static Slots Optional<TCase, TValue>(Property<TCase, Option<Varying<TValue>>> selected) where TCase : notnull where TValue : notnull
            => new(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Value))) {
                Follows = Some(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Follows))),
                Least = Some(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Least))),
            };

        private static Property<Effect, TMember> Focused<TCase, TValue, TMember>(
            Property<TCase, Option<Varying<TValue>>> selected, Property<Varying<TValue>, TMember> member)
            where TCase : notnull where TValue : notnull where TMember : notnull
            => member.Under<TCase>(state => selected.Read(state).Flatten(), (state, next) => selected.Written(state, Some(next)))
                .Under<Effect>(State<TCase>, Written) with { Key = member.Key.Under(selected.Key), Name = selected.Name };

        private static Key Parent(Seq<Key> path) => path.Count is 1 ? path[0] : new Key.Path(path);

        private static Option<TCase> State<TCase>(Effect effect) where TCase : notnull
            => effect is Effect<T> { State: TCase state } ? Some(state) : None;

        private static Fin<Effect> Written<TCase>(Effect effect, TCase state) where TCase : notnull
            => effect is Effect<T> typed && state is T next ? typed with { State = next } : Fault.Of(ImagingReason.Mismatch, effect.Kind);
    }

    private sealed record ElementReader(Key Setting) : EffectReader<Seq<Property<Effect, float>>> {
        public override Seq<Property<Effect, float>> Read<T>(Effect<T> effect)
            => effect.State is Starfield or ParticleField
                ? Fields(toSeq(Property.Derived<T>().OfType<Property<T, float>>())
                    .Choose(static field => field.Key is Key.Path { Segments: var path }
                        && (path.Last == Some<Key>(new Key.Named(nameof(Scatter.SizeVariation))) || path.Last == Some<Key>(new Key.Named(nameof(Scatter.BrightnessVariation))))
                        ? Some((Owner: (Key)new Key.Path(toSeq(path.Take(path.Count - 1))), Field: field))
                        : None).Strict())
                : [];

        private Seq<Property<Effect, float>> Fields<T>(Seq<(Key Owner, Property<T, float> Field)> fields) where T : class, IEffect<T>
            => (fields.Find(row => Setting.Within(row.Owner)) || fields.Head)
                .Map(row => fields.Filter(field => field.Owner == row.Owner).Map(static field => Effect.Setting(field.Field))).IfNone([]);
    }

    private static readonly Key s_value = new Key.Named(nameof(Varying<>.Value));
    private static readonly Key s_least = new Key.Named(nameof(Varying<>.Least));
    private static readonly Key s_follows = new Key.Named(nameof(Varying<>.Follows));

    private readonly Slots _slots;

    private EffectVariation(Effect effect, Slots slots) => (Effect, _slots) = (effect, slots);

    public Effect Effect { get; private init; }

    // --- [READINGS]

    public static Option<EffectVariation> Of(Effect effect, Key setting)
        => (effect.Read(new SlotReader(setting)) || effect.Kind.Main.Filter(main => main.Key == setting).Map(static main => new Slots(main)))
            .Map(slots => new EffectVariation(effect, slots));

    public static Property<Effect, (double First, double Second)> EndsOf(Property<Effect> setting)
        => new(setting.Key, setting.Name, effect => Of(effect, setting.Key).Bind(static varied => varied.Ends)) {
            Domain = effect => new Domain<(double First, double Second)>.Measured(setting.Measure(effect).IfNone(Scale.Free)),
            Write = Some<Func<Effect, (double First, double Second), Fin<Effect>>>((effect, ends) =>
                Of(effect, setting.Key).ToFin(Fault.Of(ImagingReason.Missing, setting.Key)).Bind(varied => varied.WithEnds(ends))),
        };

    public Property<Effect> Setting => _slots.Value;

    public bool Applies => Effect.Kind.Mixes && Setting.Number(Effect).IsSome;

    public Seq<Property<Effect, float>> Elements => Effect.Read(new ElementReader(Setting.Key));

    public Option<MotionCurve.Keys> Keys
        => Effect.Motions.Find(motion => motion.Setting == Setting.Key && motion.Curve is MotionCurve.Keys { Points.Count: >= 2 })
            .Bind(static motion => motion.Curve is MotionCurve.Keys keys ? Some(keys) : None);

    public Seq<CoverageLayer> Layers
        => _slots.Follows.Match(
            Some: follows => follows.Read(Effect).Flatten().Map(static value => value.Layers).IfNone([]),
            None: () => Effect.Modulation.Layers);

    public Option<VariationSource> By
        => (Moves ? Some<VariationSource>(new VariationSource.Time(Keys.Bind(static keys => keys.Points.Last).Map(static key => key.Time).IfNone(NodaTime.Duration.Zero))) : None)
            || (Differs ? Some<VariationSource>(new VariationSource.Element()) : None)
            || Layers.Head.Map<VariationSource>(static layer => new VariationSource.Area(layer.Source));

    public Option<(double First, double Second)> Ends
        => Keys.Map(static keys => (First: keys.Points[0].Value, Second: keys.Points[keys.Points.Count - 1].Value))
            || (from layer in Layers.Head
                from end in Setting.Number(Effect)
                let floor = Least
                select (First: end * double.Lerp(floor, 1d, At(layer, Fraction.MinValue)),
                        Second: end * double.Lerp(floor, 1d, At(layer, Fraction.MaxValue))));

    private bool Moves => Effect.Motions.Exists(motion => motion.Setting == Setting.Key);

    private bool Differs => !Moves && Elements.Exists(field => field.Read(Effect).Exists(static value => value is not 0f));

    private float Least => _slots.Least.Bind(least => least.Read(Effect)).IfNone(0f);

    private EffectVariation Still => this with { Effect = Effect with { Motions = Effect.Motions.Filter(motion => motion.Setting != Setting.Key).Strict() } };

    // --- [EDITS]

    public Fin<Effect> Driven(VariationSource by) {
        Option<(double First, double Second)> ends = Moves && by is not VariationSource.Element ? Ends : None;
        return (Differs ? Still.Evened() : Still.Effect).Bind(effect => {
            EffectVariation still = this with { Effect = effect };
            return by switch {
                VariationSource.Area area => still.Covered(area.Source),
                VariationSource.Time time => Timed(effect, time.Length),
                VariationSource.Element => still.Elements.FoldM(effect, static (current, property) =>
                    property.Read(current).Exists(static held => held is not 0f) ? current : property.Written(current, 1f)).As(),
            };
        }).Bind(next => ends.Map(pair => (this with { Effect = next }).WithEnds(pair)).IfNone(next));
    }

    public Fin<Effect> Flattened()
        => Still.WithLayers(Coverage.Whole.Layers).Bind(clear => _slots.Least.Map(least => least.Written(clear, 0f)).IfNone(clear))
            .Bind(clear => Differs ? (this with { Effect = clear }).Evened() : clear);

    public Fin<Effect> Swapped()
        => Keys.IsSome
            ? Ends.Map(ends => WithEnds((ends.Second, ends.First))).IfNone(Effect)
            : Leading(static layer => layer.Response.Reversed().Map(response => layer with { Response = response }));

    public Fin<Effect> WithLayers(Seq<CoverageLayer> layers)
        => _slots.Follows.Match(
            Some: follows => follows.Written(Effect, layers.IsEmpty ? None : Some(new Coverage(layers))),
            None: () => Effect with { Modulation = new Coverage(layers) });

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

    private Fin<Effect> Timed(Effect still, NodaTime.Duration length)
        => Setting.Number(Effect).ToFin(Fault.Of(ImagingReason.Mismatch, Setting.Key)).Map(value => {
            double least = _slots.Least.Bind(held => held.Read(Effect)).IfNone(() =>
                Layers.Head.Map(static layer => float.Min(At(layer, Fraction.MinValue), At(layer, Fraction.MaxValue))).IfNone(0f));
            (double first, double second) = Ends.IfNone((Setting.Measure(Effect).IfNone(Scale.Free).Nearest(value * least).At, value));
            return still with {
                Motions = still.Motions.Add(new Motion(Setting.Key, new MotionCurve.Keys([
                    new MotionKey(NodaTime.Duration.Zero, first, Easing.Linear), new MotionKey(length, second, Easing.Linear),
                ]))),
            };
        });

    private Fin<Effect> Evened() => Elements.FoldM(Effect, static (current, property) => property.Written(current, 0f)).As();

    private Fin<Effect> Covered(CoverageSource source)
        => WithLayers(Layers.Head.Map(layer => layer with { Source = source }).IfNone(() => new CoverageLayer(source)).Cons(Layers.Skip(1)));

    private Fin<Effect> Leading(Func<CoverageLayer, Fin<CoverageLayer>> change)
        => Layers.Head.Match(Some: layer => change(layer).Bind(next => WithLayers(next.Cons(Layers.Skip(1)))), None: () => Effect);

    private Fin<Effect> Spread(double start, double end) {
        bool reversed = double.Abs(start) > double.Abs(end);
        double high = reversed ? start : end;
        float share = high is 0d ? 0f : (float)((reversed ? end : start) / high);
        return Setting.Changed(Effect, _ => high).ToFin(Fault.Of(ImagingReason.Mismatch, Setting.Key)).Bind(identity).Bind(changed => _slots.Least.Match(
            Some: least => least.Written(changed, share).Bind(next => Ranged(next, 0f)),
            None: () => Fault.Unless(share >= 0f, ImagingReason.Range, share).Bind(_ => Ranged(changed, share))));

        Fin<Effect> Ranged(Effect effect, float low)
            => (this with { Effect = effect }).Leading(layer => Rescaled(layer, reversed ? 1f : low, reversed ? low : 1f));
    }

    // --- [RESPONSES]

    private static float At(CoverageLayer layer, Fraction fraction) {
        Fraction value = layer.Response.At(fraction);
        return (float)(layer.Inverted ? value.Complement : value);
    }

    private static Fin<CoverageLayer> Rescaled(CoverageLayer layer, float start, float end) {
        float before = At(layer, Fraction.MinValue);
        float after = At(layer, Fraction.MaxValue);
        return layer.Response.With(layer.Response.Knots.Map(knot => {
            float current = (float)(layer.Inverted ? knot.Y.Complement : knot.Y);
            float progress = before.Equals(after) ? (float)knot.X : (current - before) / (after - before);
            Fraction next = Fraction.Clamped(float.Lerp(start, end, progress));
            return knot with { Y = layer.Inverted ? next.Complement : next };
        })).Map(response => layer with { Response = response });
    }
}
