using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a setting of an effect varies along in place of holding one value")]
public closed record VariationAxis {
    public sealed record Place(CoverageSource Source) : VariationAxis;

    public sealed record Time(MotionCurve Curve) : VariationAxis;

    [Description("From one of the elements an effect scatters to the next")]
    public sealed record Element : VariationAxis;

    [Description("Whether another is the same axis, whatever line, range or curve each states")]
    public bool Alike(VariationAxis other)
        => (this, other) switch {
            (Place { Source: var own }, Place { Source: var others }) => own.Alike(others),
            _ => GetType() == other.GetType(),
        };
}

public sealed record EffectVariation {
    private sealed record Slots(Property<Effect> Value, Property<Effect, Option<Coverage>> Follows, Property<Effect, float> Least);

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
                return members.Find(property => property.Key == value).Map(property => new Slots(property.Under<Effect>(State<TCase>, Written),
                    Property.Of<TCase, Option<Coverage>>(path.Add(s_follows)).Under<Effect>(State<TCase>, Written),
                    Property.Of<TCase, float>(path.Add(s_least)).Under<Effect>(State<TCase>, Written)));
            }) || members.Find(property => property.Key == Setting || s_value.Under(property.Key) == Setting).Bind(property => property switch {
                Property<TCase, Option<Varying<float>>> number => Some(Optional(number)),
                Property<TCase, Option<Varying<ShortSideLength>>> length => Some(Optional(length)),
                _ => None,
            });
        }

        private static Slots Optional<TCase, TValue>(Property<TCase, Option<Varying<TValue>>> selected) where TCase : notnull where TValue : notnull
            => new(Focused(selected, Property.Of(static (Varying<TValue> value) => value.Value)),
                Focused(selected, Property.Of(static (Varying<TValue> value) => value.Follows)),
                Focused(selected, Property.Of(static (Varying<TValue> value) => value.Least)));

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
        => (effect.Read(new SlotReader(setting)) || effect.Kind.Main.Filter(main => main.Key == setting).Map(static main => new Slots(main,
                Property.Of(static (Effect held) => held.Mix.Follows), Property.Of(static (Effect held) => held.Mix.Least))))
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

    [Description("What the setting varies along, none while it holds one value")]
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

    [Description("The curve that moves the value from its one end to the other over a length of time")]
    public Option<MotionCurve> Over(NodaTime.Duration length)
        => (Ends || Setting.Number(Effect).Map(value => (First: Setting.Measure(Effect).IfNone(Scale.Free).Nearest(value * Least).At, Second: value)))
            .Map<MotionCurve>(ends => new MotionCurve.Keys([
                new MotionKey(NodaTime.Duration.Zero, ends.First, Easing.Linear), new MotionKey(length, ends.Second, Easing.Linear),
            ]));

    private Option<MotionCurve> Moving => Effect.Motions.Find(motion => motion.Setting == Setting.Key).Map(static motion => motion.Curve);

    private Option<MotionCurve.Keys> Keys => Moving.Bind(static curve => curve is MotionCurve.Keys { Points.Count: >= 2 } keys ? Some(keys) : None);

    private bool Differs => Moving.IsNone && Elements.Exists(field => field.Read(Effect).Exists(static value => value is not 0f));

    private float Least => _slots.Least.Read(Effect).IfNone(0f);

    // --- [EDITS]

    [Description("Varies the setting along another axis in place of the one it has, or gives it one value again. A place takes over the ends a motion had")]
    public Fin<Effect> Along(Option<VariationAxis> axis)
        => from evened in Differs ? Elements.FoldM(Effect, static (current, field) => field.Written(current, 0f)).As() : Effect
           let still = this with { Effect = evened with { Motions = evened.Motions.Filter(motion => motion.Setting != Setting.Key).Strict() } }
           from whole in still.WithLayers([]).Bind(clear => _slots.Least.Written(clear, 0f))
           from varied in axis.Match<Fin<Effect>>(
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

    // --- [RESPONSES]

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
