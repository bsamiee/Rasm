using Darkroom.Pictures;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Styling;
using Rasm.Skia;

namespace Darkroom.Grading.Masks;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record EffectVariation(Property<Effect> Value) {
    private static class SettingsCache<T> where T : class, IEffect<T> {
        internal static readonly Func<(Type State, Key Setting), Option<EffectVariation>> s_members =
            memoUnsafe(static ((Type State, Key Setting) key) => StateShape.Of(key.State).Read(new VariationShape<T>(key.Setting)));
    }

    private sealed record Settings(Key Setting) : EffectReader<Option<EffectVariation>> {
        public override Option<EffectVariation> Read<T>(Effect<T> effect) => SettingsCache<T>.s_members((effect.State.GetType(), Setting));
    }

    private sealed record VariationShape<T>(Key Setting) : IShapeReader<Option<EffectVariation>> where T : class, IEffect<T> {
        public Option<EffectVariation> Read<TCase>() where TCase : notnull {
            Seq<Property<TCase>> members = Property.Derived<TCase>();
            Option<Seq<Key>> parent = members
                .Choose(property => property is Property<TCase, Option<Coverage>> { Key: Key.Path { Segments: var path } } && path.Last == Some(s_follows)
                    ? Some(toSeq(path.Take(path.Count - 1)))
                    : None)
                .Find(path => Setting == Parent(path) || Setting == s_value.Under(Parent(path)));
            return parent.Bind(path => {
                Key value = s_value.Under(new Key.Path(path));
                return members.Find(property => property.Key == value)
                    .Map(property => new EffectVariation(property.Under<Effect>(State<TCase>, Written)) {
                        Follows = Some(Property.Of<TCase, Option<Coverage>>(path.Add(s_follows)).Under<Effect>(State<TCase>, Written)),
                        Least = Some(Property.Of<TCase, float>(path.Add(s_least)).Under<Effect>(State<TCase>, Written)),
                    });
            }) || members.Find(property => property.Key == Setting || s_value.Under(property.Key) == Setting).Bind(property => property switch {
                Property<TCase, Option<Varying<float>>> number => Some(OptionalVariation(number)),
                Property<TCase, Option<Varying<ShortSideLength>>> length => Some(OptionalVariation(length)),
                _ => None,
            });
        }

        private static EffectVariation OptionalVariation<TCase, TValue>(Property<TCase, Option<Varying<TValue>>> selected) where TCase : notnull where TValue : notnull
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
            => effect is Effect<T> typed && state is T next ? typed with { State = next } : Fault.Of(SkiaReason.Unfit, effect.Kind);
    }

    private sealed record ScatterReader(Key Setting) : EffectReader<Seq<Property<Effect, float>>> {
        public override Seq<Property<Effect, float>> Read<T>(Effect<T> effect)
            => effect.State is Starfield or ParticleField
                ? ReadFields(toSeq(Property.Derived<T>().OfType<Property<T, float>>())
                    .Choose(static field => field.Key is Key.Path { Segments: var path }
                        && (path.Last == Some<Key>(new Key.Named(nameof(Scatter.SizeVariation))) || path.Last == Some<Key>(new Key.Named(nameof(Scatter.BrightnessVariation))))
                        ? Some((Owner: (Key)new Key.Path(toSeq(path.Take(path.Count - 1))), Field: field))
                        : None).Strict())
                : [];

        private Seq<Property<Effect, float>> ReadFields<T>(Seq<(Key Owner, Property<T, float> Field)> fields) where T : class, IEffect<T>
            => (fields.Find(row => Setting.Within(row.Owner)) || fields.Head)
                .Map(row => fields.Filter(field => field.Owner == row.Owner).Map(static field => Effect.Setting(field.Field))).IfNone([]);
    }

    public Option<Property<Effect, Option<Coverage>>> Follows { get; init; }
    public Option<Property<Effect, float>> Least { get; init; }

    private static readonly Key s_value = new Key.Named(nameof(Varying<>.Value));
    private static readonly Key s_least = new Key.Named(nameof(Varying<>.Least));
    private static readonly Key s_follows = new Key.Named(nameof(Varying<>.Follows));

    internal static bool Offers(Effect effect, Key setting) => effect.Kind.Mixes && Of(effect, setting).Exists(slots => slots.Value.Number(effect).IsSome);

    internal VaryBy Mode(Effect effect)
        => HasMotion(effect, Value.Key) ? VaryBy.Frames
            : ScatterSettings(effect, Value.Key).Exists(field => field.Read(effect).Exists(static value => value is not 0f)) ? VaryBy.Unlike
            : Layers(effect).Head.Map(static layer => layer.Source switch {
                CoverageSource.Distance => VaryBy.Distance,
                CoverageSource.Light => VaryBy.Light,
                CoverageSource.Clouds => VaryBy.Patches,
                CoverageSource.Ramp or CoverageSource.Shape or CoverageSource.Scattered or CoverageSource.Image or CoverageSource.Color or CoverageSource.Peaks
                    or CoverageSource.Elevation or CoverageSource.Sky or CoverageSource.Facing or CoverageSource.Objects or CoverageSource.Materials or CoverageSource.Subject =>
                    VaryBy.Place,
            }).IfNone(VaryBy.Place);

    internal Option<string> Range(Effect effect, QuantityFormat format)
        => EndValues(effect).Map(ends => {
            Scale scale = Value.Measure(effect).IfNone(Scale.Free);
            return DarkroomWords.Write(format.Culture, "Vary.Range", ("low", format.Write(scale.Notation, double.Min(ends.First, ends.Second))),
                ("high", format.Write(scale.Notation, double.Max(ends.First, ends.Second))));
        });

    internal static Fin<Effect> Switched(Effect effect, Key setting, VaryBy mode, Option<UnitsNet.Length> spotDepth, Option<NodaTime.Duration> duration = default)
        => from slots in Of(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting))
           from value in slots.Value.Number(effect).ToFin(Fault.Of(SkiaReason.Unfit, setting))
           from next in slots.Transition(effect, mode, value, spotDepth, duration)
           select next;

    private Fin<Effect> Transition(Effect effect, VaryBy mode, double value, Option<UnitsNet.Length> depth, Option<NodaTime.Duration> duration) {
        Key key = Value.Key;
        Seq<CoverageLayer> layers = Layers(effect);
        Option<CoverageLayer> prior = layers.Head;
        VaryBy active = Mode(effect);
        Option<(double First, double Second)> ends = EndValues(effect);
        Effect still = effect with { Motions = effect.Motions.Filter(motion => motion.Setting != key).Strict() };
        bool same = active == mode && (mode == VaryBy.Frames ? HasMotion(effect, key)
            : mode == VaryBy.Unlike || prior.Exists(layer => mode != VaryBy.Place || layer.Source is CoverageSource.Ramp));
        return same ? effect
            : (active == VaryBy.Unlike ? ClearScatter(still, key) : still).Bind(mode.Map<Func<Effect, Fin<Effect>>>(
                place: unkeyed => Covered(unkeyed, CoverageControls.DefaultRamp),
                distance: unkeyed => Covered(unkeyed, depth.Filter(at => at > UnitsNet.Length.FromMeters(2d))
                    .Map(at => new CoverageSource.Distance(at / 2d, at * 1.5d)).IfNone(CoverageSource.Distance.Default)),
                light: unkeyed => Covered(unkeyed, CoverageSource.Light.Default with {
                    Levels = new LevelRange(CoverageControls.LightAt(-2d), CoverageControls.LightAt(2d)),
                    LuminanceRamp = true,
                }),
                patches: unkeyed => Covered(unkeyed, CoverageSource.Clouds.Default),
                frames: unkeyed => duration.ToFin(Fault.Of(SkiaReason.Unfit, key)).Map(end => unkeyed with {
                    Motions = unkeyed.Motions.Add(new Motion(key, new MotionCurve.Keys([
                            new MotionKey(NodaTime.Duration.Zero, ends.Map(static pair => pair.First)
                                .IfNone(() => Value.Measure(effect).IfNone(Scale.Free).Nearest(value * Least.Bind(least => least.Read(effect)).IfNone(() => layers.Head
            .Map(static layer => float.Min(At(layer, Fraction.MinValue), At(layer, Fraction.MaxValue))).IfNone(0f))).At), Easing.Linear),
                            new MotionKey(end, ends.Map(static pair => pair.Second).IfNone(value), Easing.Linear),
                    ]))),
                }),
                unlike: unkeyed => ScatterSettings(unkeyed, key).FoldM(unkeyed, static (current, property) =>
                    property.Read(current).Exists(static held => held is not 0f) ? current : property.Written(current, 1f)).As()))
                .Bind(next => active == VaryBy.Frames && mode != VaryBy.Unlike ? ends.Map(pair => WrittenEnds(next, pair)).IfNone(next) : next);
    }

    internal static Fin<Effect> Flattened(Effect effect, Key setting)
        => Of(effect, setting).Match(
            Some: slots => {
                bool scatter = slots.Mode(effect) == VaryBy.Unlike;
                Effect unkeyed = effect with { Motions = effect.Motions.Filter(motion => motion.Setting != slots.Value.Key).Strict() };
                return slots.Cleared(unkeyed).Bind(clear => scatter ? ClearScatter(clear, setting) : clear);
            },
            None: () => effect);

    private static Fin<Effect> ClearScatter(Effect effect, Key setting)
        => ScatterSettings(effect, setting).FoldM(effect, static (current, property) => property.Written(current, 0f)).As();

    internal static Fin<Effect> Swapped(Effect effect, Key setting)
        => Of(effect, setting).ToFin(Fault.Of(DarkroomReason.Missing, setting)).Bind(slots =>
            KeysAt(effect, slots.Value.Key).IsSome
                ? slots.EndValues(effect).Map(ends => slots.WrittenEnds(effect, (ends.Second, ends.First))).IfNone(effect)
                : slots.Primary(effect, layer => layer.Response.Reversed().Map(response => layer with { Response = response })));

    internal static Option<MotionCurve.Keys> KeysAt(Effect effect, Key key)
        => effect.Motions.Find(motion => motion.Setting == key && motion.Curve is MotionCurve.Keys { Points.Count: >= 2 })
            .Bind(static motion => motion.Curve is MotionCurve.Keys keys ? Some(keys) : None);

    internal static bool HasMotion(Effect effect, Key key) => effect.Motions.Exists(motion => motion.Setting == key);

    private static float At(CoverageLayer layer, Fraction fraction) {
        Fraction value = layer.Response.At(fraction);
        return (float)(layer.Inverted ? value.Complement : value);
    }

    private Fin<Effect> Covered(Effect effect, CoverageSource source) {
        Seq<CoverageLayer> layers = Layers(effect);
        CoverageLayer primary = layers.Head.Map(layer => layer with { Source = source }).IfNone(() => new CoverageLayer(source));
        return Put(effect, new Coverage(primary.Cons(layers.Skip(1))));
    }

    private Fin<Effect> Primary(Effect effect, Func<CoverageLayer, Fin<CoverageLayer>> change) {
        Seq<CoverageLayer> layers = Layers(effect);
        return layers.Head.Match(
            Some: layer => change(layer).Bind(next => Put(effect, new Coverage(next.Cons(layers.Skip(1))))),
            None: () => effect);
    }

    internal static Seq<CoverageLayer> Layers(Effect effect, Key setting) => Of(effect, setting).Map(slots => slots.Layers(effect)).IfNone([]);

    internal Seq<CoverageLayer> Layers(Effect effect)
        => Follows.Match(
            Some: follows => follows.Read(effect).Flatten().Map(static value => value.Layers).IfNone([]),
            None: () => effect.Modulation.Layers);

    internal Fin<Effect> Put(Effect effect, Coverage next)
        => Follows.Match(
            Some: follows => follows.Written(effect, next.Layers.IsEmpty ? None : Some(next)),
            None: () => effect with { Modulation = next });

    private Fin<Effect> Cleared(Effect effect)
        => Put(effect, Coverage.Whole).Bind(clear => Least.Map(least => least.Written(clear, 0f)).IfNone(clear));

    internal static Option<EffectVariation> Of(Effect effect, Key setting)
        => effect.Read(new Settings(setting)) || effect.Kind.Main.Filter(main => main.Key == setting).Map(static main => new EffectVariation(main));

    internal static Seq<Property<Effect, float>> ScatterSettings(Effect effect, Key setting) => effect.Read(new ScatterReader(setting));

    internal static Property<Effect, (double First, double Second)> Endpoints(Property<Effect> member)
        => new(member.Key, member.Name, effect => Of(effect, member.Key).Bind(slots => slots.EndValues(effect))) {
            Domain = effect => new Domain<(double First, double Second)>.Measured(member.Measure(effect).IfNone(Scale.Free)),
            Write = Some<Func<Effect, (double First, double Second), Fin<Effect>>>((effect, ends) =>
                Of(effect, member.Key).ToFin(Fault.Of(DarkroomReason.Missing, member.Key)).Bind(slots => slots.WrittenEnds(effect, ends))),
        };

    internal Option<(double First, double Second)> EndValues(Effect effect) {
        Seq<CoverageLayer> layers = Layers(effect);
        return KeysAt(effect, Value.Key).Map(static keys => (First: keys.Points[0].Value, Second: keys.Points[keys.Points.Count - 1].Value))
            || (from layer in layers.Head
                from end in Value.Number(effect)
                let floor = Least.Bind(least => least.Read(effect)).IfNone(0f)
                select (First: end * double.Lerp(floor, 1d, At(layer, Fraction.MinValue)),
                        Second: end * double.Lerp(floor, 1d, At(layer, Fraction.MaxValue))));
    }

    internal Fin<Effect> WrittenEnds(Effect effect, (double First, double Second) ends)
        => KeysAt(effect, Value.Key).Match(
            Some: keys => {
                MotionCurve.Keys next = keys with {
                    Points = keys.Points.Map((point, index) => index switch {
                        0 => point with { Value = ends.First },
                        var at when at == keys.Points.Count - 1 => point with { Value = ends.Second },
                        _ => point,
                    }).Strict(),
                };
                return effect with {
                    Motions = effect.Motions.Map(motion => motion.Setting == Value.Key ? motion with { Curve = next } : motion).Strict(),
                };
            },
            None: () => Amplitudes(effect, ends.First, ends.Second));

    private Fin<Effect> Amplitudes(Effect effect, double start, double end) {
        bool reversed = double.Abs(start) > double.Abs(end);
        double high = reversed ? start : end;
        float share = high is 0d ? 0f : (float)((reversed ? end : start) / high);
        return Value.Changed(effect, _ => high).ToFin(Fault.Of(SkiaReason.Unfit, Value.Key)).Bind(identity)
            .Bind(changed => Least.Match(
                   Some: least => least.Written(changed, share).Bind(next => Primary(next, layer => Rescaled(layer, reversed ? 1f : 0f, reversed ? 0f : 1f))),
                   None: () => Fault.Unless(share >= 0f, SkiaReason.Range, share)
                       .Bind(_ => Primary(changed, layer => Rescaled(layer, reversed ? 1f : share, reversed ? share : 1f)))));
    }

    private static Fin<CoverageLayer> Rescaled(CoverageLayer layer, float start, float end) {
        float before = At(layer, Fraction.MinValue);
        float after = At(layer, Fraction.MaxValue);
        return ToneCurve.Validated(layer.Response.Knots.Map(knot => {
            float current = (float)(layer.Inverted ? knot.Y.Complement : knot.Y);
            float progress = before.Equals(after) ? (float)knot.X : (current - before) / (after - before);
            Fraction next = Fraction.Clamped(float.Lerp(start, end, progress));
            return knot with { Y = layer.Inverted ? next.Complement : next };
        })).Map(response => layer with { Response = response });
    }
}
