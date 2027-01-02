using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal;
using Rasm.Metal.Simulation;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.Traversals;
using Rhino;

namespace Darkroom.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SolvedMatter {
    private sealed class Share(Effect effect) : IProgress<double> {
        public void Report(double value) => Said(effect, value < 1d ? Some(Fin.Succ(double.Floor(10d * value) / 10d)) : None);
    }

    private sealed record Refusal(Effect Effect, Seq<Effect> Asked, Error Reason, IO<Unit> Again) {
        internal bool Holds(Effect effect, Seq<Effect> asked) => Lacks(effect) && Asked.Count == asked.Count && Asked.Zip(asked).ForAll(static pair => Same(pair.First, pair.Second));

        internal bool Lacks(Effect effect) => Same(Effect, effect);

        private static bool Same(Effect first, Effect second) => first.Id == second.Id && !SolvesAnew(first, second);
    }

    private const int Cells = 96;
    private const int Refusals = 16;
    private const float SourceDensity = 0.01f;
    private const float SmokeWarmth = 60f;
    private const float FlameWarmth = 900f;
    private const double EmberRate = 700d;
    private const double EmberLife = 12d;
    private const float CloudWarmth = 10f;
    private const float CloudWater = 0.001f;
    private const int CloudSpacings = 3;

    private static readonly FluidScene s_fluid = new();
    private static readonly Atom<HashMap<Effect, Fin<double>>> s_states = Atom(HashMap<Effect, Fin<double>>());
    private static readonly Atom<Seq<Refusal>> s_refused = Atom(Seq<Refusal>());
    private static readonly Atom<long> s_returns = Atom(0L);
    private static readonly Ref<bool> s_trying = Ref(value: false);

    private static IO<SceneCache> Scenes { get; } = Scopes.PerSession(
        from renderer in GradeEffect.Renderer
        from scenes in Scopes.Acquired(IO.lift(() => new SceneCache(renderer, capacity: 6, history: (ulong)renderer.Textures.Budget / 32)))
        from closing in DocumentEvents.Closing.WithHeadless().Within(_ => IO.lift(scenes.Clear))
        from retry in DocumentEvents.Closing.Within(static _ => Retried, Delivery.Started)
        select scenes);

    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_states).Signal() + HostEvent.Of(s_refused).Signal();
    internal static HostEvent<long> Returned { get; } = HostEvent.Of(s_returns);

    internal static long Returns => s_returns.Value;

    // --- [SUPPLY]

    internal static IO<Unit> Follow
        => Scopes.Released(s_states.SwapIO(static _ => HashMap<Effect, Fin<double>>()).Map(unit) >> s_refused.SwapIO(static _ => Seq<Refusal>()).Map(unit))
            >> (ApplicationEvents.Fronted + (RenderEvents.Finished.Signal() | HostEvent.Empty<Unit>())).Within(static _ => Retried, Delivery.Started);

    internal static IO<EffectContext> Supplied(EffectChain chain, EffectContext context) => Supplied(chain, context, shown: context.Live || context.Rendering);

    internal static IO<EffectContext> Shown(EffectChain chain, EffectContext context) => Supplied(chain, context, shown: true);

    internal static Option<(string Text, bool Refused)> Note(Effect effect, QuantityFormat format) {
        return s_states.Value.Find(effect).Map(state => state.Match(
                Succ: share => (Wording.Write(format.Culture, "Solved.Under", ("percent", (int)double.Round(100d * share, MidpointRounding.ToEven))), false),
                Fail: LeftOut))
            || s_refused.Value.Find(held => held.Lacks(effect)).Map(held => LeftOut(held.Reason))
            || Conversions.Present(effect is Effect<Sea> { State.Waves.IsNone: true }, (Wording.Write(format.Culture, "Solved.Level"), false));

        (string, bool) LeftOut(Error error) => (Wording.Write(format.Culture, "Solved.LeftOut", ("reason", Reason(error, format))), true);
    }

    internal static bool SolvesAnew(Effect first, Effect second)
        => (first, second) switch {
            (Effect<VolumeScene> { State: var before }, Effect<VolumeScene> { State: var after }) => Flows(before).Map(static row => row.Flow) != Flows(after).Map(static row => row.Flow),
            (Effect<Sky> { State: var before }, Effect<Sky> { State: var after }) => Decks(before).Map(static row => row.Flow) != Decks(after).Map(static row => row.Flow),
            (Effect<Sea> { State: { Waves.IsSome: true } before }, Effect<Sea> { State: var after }) => (before.Wind, before.Fetch, before.Look.Depth, before.Clock) != (after.Wind, after.Fetch, after.Look.Depth, after.Clock),
            _ => false,
        };

    private static IO<Unit> Retried
        => (from busy in use(s_trying.Exchange(static _ => true), static busy => unless(busy, s_trying.Exchange(static _ => false).Map(unit)).As())
            from missed in IO.lift(() => busy ? Seq<Refusal>() : s_refused.Value)
            from tried in missed.Head.Traverse(last => missed.Tail.Filter(held => held.Holds(held.Effect, last.Asked))
                .Fold(last.Again, static (tried, next) => tried | @catch(static error => error.HasReason(MetalReason.OutOfMemory), _ => next.Again)) >> Returning).As()
            select unit).Bracket()
            | @catch(static error => error.HasReason(MetalReason.OutOfMemory), static _ => unitIO);

    private static IO<Unit> Returning => s_refused.SwapIO(static _ => Seq<Refusal>()).Map(unit) >> s_returns.SwapIO(static returns => returns + 1).Map(unit);

    private static IO<EffectContext> Supplied(EffectChain chain, EffectContext context, bool shown) {
        Seq<(Effect Effect, IO<Func<EffectContext, EffectSupply>> Solve)> solves = chain.Effects.Filter(static effect => effect.Runs)
            .Choose(effect => Solving(effect, context).Map(solve => (Effect: effect, Solve: solve))).Strict();
        Seq<Effect> asked = solves.Map(static row => row.Effect).Strict();
        return solves.MapM(row => Reported(row.Effect, asked, context, shown, row.Solve).Map(made => (row.Effect.Id, Fin.Succ(made)))
                | @catch(RhinoResults.NotCancelled, error => IO.pure((row.Effect.Id, Fin.Fail<Func<EffectContext, EffectSupply>>(error)))))
            .Map(made => context with { Solved = toHashMap(made) });
    }

    private static Option<IO<Func<EffectContext, EffectSupply>>> Solving(Effect effect, EffectContext context, bool clears = true) {
        Option<IProgress<double>> Progress() => clears ? Some<IProgress<double>>(new Share(effect)) : None;
        return effect switch {
            Effect<VolumeScene> { State: var scene } => Filled(scene),
            Effect<Sky> { State: var sky } => Flowing(sky.Clock, Decks(sky).Map(static deck => (deck.Number, FluidQuantity.Smoke, 1f, deck.Flow))),
            Effect<Sea> { State: { Waves: var waves } sea } => waves.Map(number =>
                from scenes in Scenes
                from at in scenes.Sea(Water(sea, context), sea.Clock.At(context).Held, Progress(), clears)
                select new Func<EffectContext, EffectSupply>(shown => new EffectSupply { Seas = [.. Enumerable.Repeat(at(sea.Clock.At(shown).Held), number)] })),
            _ => None,
        };

        static Seq<(int, FluidQuantity, float, SolvedScene.Flow)> Read(Volume volume, SolvedScene.Flow flow) {
            Seq<(Option<int> Number, FluidQuantity Quantity, float Gain)> numbers = [
                (volume.Density, FluidQuantity.Smoke, volume.Burning.IsSome ? 1f : 1f / SourceDensity), (volume.Temperature, FluidQuantity.Temperature, 1f), (volume.Burning, FluidQuantity.Burning, 1f),
            ];
            return numbers.Choose(row => row.Number.Map(number => (number, row.Quantity, row.Gain, flow))).Strict();
        }

        Option<IO<Func<EffectContext, EffectSupply>>> Filled(VolumeScene scene) {
            Seq<(Volume Volume, SolvedScene.Flow Flow)> flows = Flows(scene);
            Option<IO<Func<EffectContext, EffectSupply>>> filled = Flowing(scene.Clock, flows.Bind(static row => Read(row.Volume, row.Flow)));
            return scene.Volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? Some(
                from burning in IO.lift((from solve in filled from fire in flows.Find(static row => row.Volume.Burning.IsSome)
                                         select (Solve: solve, Fire: fire.Volume, fire.Flow)).ToFin(Wording.Reason(LocalText.Culture, "Solved.NoFire")))
                from given in burning.Solve
                from scenes in Scenes
                from embers in scenes.Sprites(burning.Flow, [ParticleLook.Ember with { Emissivity = ParticleLook.Ember.Emissivity.Value / (float)scene.White.CandelasPerSquareMeter }],
                    scene.Clock.At(context).Held, Progress(), clears, context.Working)
                select new Func<EffectContext, EffectSupply>(shown => {
                    EffectSupply supply = given(shown);
                    return supply with { Embers = Some<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>>((drawn, over, at) => drawn.With(burning.Fire, embers, supply.Volumes, over, at)) };
                })) : filled;
        }

        Option<IO<Func<EffectContext, EffectSupply>>> Flowing(
            EffectClock clock, Seq<(int Number, FluidQuantity Quantity, float Gain, SolvedScene.Flow Flow)> asked)
            => Some(asked.Strict()).Filter(static rows => !rows.IsEmpty).Map(rows =>
                from scenes in Scenes
                let now = clock.At(context).Held
                let progress = Progress()
                from solved in rows.MapM(row => scenes.Volume(row.Flow, row.Quantity, now, progress, clears).Map(at => (row.Number, row.Gain, At: at)))
                let indexed = solved.ToLookup(static row => row.Number)
                let given = toSeq(Range(1, solved.Fold(0, static (most, row) => int.Max(most, row.Number)))).Map(number => indexed[number].FirstOrDefault(solved[0])).Strict()
                select new Func<EffectContext, EffectSupply>(shown => {
                    NodaTime.Duration time = clock.At(shown).Held;
                    return new EffectSupply { Volumes = given.Map(row => row.At(time).Spread(row.Gain)).Strict() };
                }));
    }

    private static IO<T> Reported<T>(Effect effect, Seq<Effect> asked, EffectContext context, bool shown, IO<T> solve) {
        return IO.lift(() => shown ? s_refused.Value.Find(held => held.Holds(effect, asked)) : None)
            .Bind(refused => refused.Match(Some: held => Missed(held).Bind(_ => Omitted(held.Reason)), None: Solved));

        IO<Unit> Missed(Refusal refusal)
            => unless(s_refused.Value.Head.Exists(last => ReferenceEquals(last, refusal)), s_refused.SwapIO(held => held.Exists(row => ReferenceEquals(row, refusal))
                ? refusal.Cons(held.Filter(row => !ReferenceEquals(row, refusal))).Strict() : held).Map(unit)).As();

        IO<T> Solved()
            => ((from made in solve
                 from said in IO.lift(() => Said(effect, None))
                 from settled in when(!shown && s_refused.Value.Exists(held => held.Holds(effect, asked)), Returning).As()
                 select made)
                | @catch(RhinoResults.NotCancelled, error => Failed(error).Bind(_ => Omitted(error))))
            .Ensuring(IO.lift(() => s_states.Value.Find(effect).Exists(static held => held.IsSucc) ? Said(effect, None) : unit));

        IO<T> Omitted(Error error)
            => IO.fail<T>(Error.New(Wording.Write(LocalText.Culture, "Solved.Omitted", ("effect", effect.Kind.Name), ("reason", Reason(error, new QuantityFormat(LocalText.Culture)))), error));

        IO<Unit> Failed(Error error) {
            bool cramped = error.HasReason(MetalReason.OutOfMemory);
            return unless(s_refused.Value.Exists(held => held.Effect.Id == effect.Id) || s_states.Value.Find(effect).Exists(static held => held.IsFail), IO.lift(() => Session.Failed(error))).As()
                >> when(cramped, s_refused.SwapIO(held => new Refusal(effect, asked, error, Again()).Cons(held.Filter(row => !row.Holds(effect, asked))).Take(Refusals).Strict()).Map(unit)).As()
                >> IO.lift(() => Said(effect, Conversions.Present(!cramped, Fin.Fail<double>(error))));
        }

        IO<Unit> Again()
            => Solving(effect, new EffectContext(context.Extent, context.Working, context.Display) { Time = context.Time, Camera = context.Camera }, clears: false)
                .Map(static retried => retried.Map(unit)).IfNone(unitIO);
    }

    private static Unit Said(Effect effect, Option<Fin<double>> state)
        => ignore(s_states.Swap(held => state.Match(Some: next => held.AddOrUpdate(effect, next), None: () => held.Remove(effect))));

    private static string Reason(Error error, QuantityFormat format)
        => error.HasReason(MetalReason.OutOfMemory) ? Wording.Write(format.Culture, "Solved.NoRoom") : Wording.Refusal(error, format, format.Culture);

    // --- [SCENES]

    private static NodaTime.Duration Interval(EffectClock clock)
        => clock.Hold.Map(static hold => (NodaTime.Duration)hold).IfNone(static () => NodaTime.Duration.FromSeconds(1d / Clip.PicturesPerSecond));

    private static Seq<(Volume Volume, SolvedScene.Flow Flow)> Flows(VolumeScene scene) {
        NodaTime.Duration interval = Interval(scene.Clock);
        Option<Volume> fire = scene.Volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? scene.Volumes.Find(static volume => volume.Burning.IsSome) : None;
        return scene.Volumes.Filter(static volume => volume.Density.IsSome || volume.Burning.IsSome || volume.Temperature.IsSome)
            .Map(volume => (volume, Flow(volume, interval) with { Carried = fire.Filter(held => held.Density == volume.Density).Map(Embers) })).Strict();
    }

    private static Seq<(int Number, SolvedScene.Flow Flow)> Decks(Sky sky) {
        NodaTime.Duration interval = Interval(sky.Clock);
        return sky.Clouds.Choose(deck => deck.Body is CloudVolume body ? Some(((int)body.Grid, Flow(deck, body, interval))) : None).Strict();
    }

    private static Vector3 Size(Volume volume) => new((float)volume.SizeX.Meters, (float)volume.SizeY.Meters, (float)volume.SizeZ.Meters);
    private static Vector3 Size(CloudDeck deck, CloudVolume body) => new((float)body.SizeX.Meters, (float)deck.Depth.Meters, (float)body.SizeZ.Meters);
    private static float Longest(Vector3 size) => float.Max(size.X, float.Max(size.Y, size.Z));
    private static float SourceRadius(Vector3 size) => 0.12f * float.Min(size.X, size.Z);

    private static NodaTime.Duration Risen(Vector3 size, float radius, float warmth)
        => NodaTime.Duration.FromSeconds(double.Ceiling(double.Max(4d, 1.5d * size.Y / double.Sqrt(s_fluid.Gravity.Length() * warmth / AmbientFluid.Air.Temperature.Kelvins.ToDouble() * radius))));

    private static SimulationDomain Box(Vector3 size)
        => new(size) { Origin = new Vector3(-size.X / 2f, 0f, -size.Z / 2f), Lower = (DomainSide.Open, DomainSide.Closed, DomainSide.Open), Upper = (DomainSide.Open, DomainSide.Open, DomainSide.Open) };

    private static (ParticleDesign Design, uint Capacity) Embers(Volume fire) {
        double rate = double.Clamp(EmberRate * double.Pow(fire.Flame.Width.Meters.ToDouble(), 2d), 1d, 1 << 12);
        Vector3 weight = fire.Inward(s_fluid.Gravity);
        return (ParticleDesign.Embers with {
            Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, fire.Flame.Width / 2d), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(rate) }, ParticleBirth.Ember)],
            Forces = ParticleDesign.Embers.Forces.Map(force => force switch {
                ParticleGravity => new ParticleGravity {
                    AccelerationX = UnitsNet.Acceleration.FromMetersPerSecondSquared(weight.X),
                    AccelerationY = UnitsNet.Acceleration.FromMetersPerSecondSquared(weight.Y),
                    AccelerationZ = UnitsNet.Acceleration.FromMetersPerSecondSquared(weight.Z),
                },
                ParticleAir => ParticleAir.Still,
                _ => force,
            }).Strict(),
        }, BitOperations.RoundUpToPowerOf2((uint)double.Ceiling(EmberLife * rate) + 64u));
    }

    private static SolvedScene.Flow Flow(Volume volume, NodaTime.Duration interval) {
        Vector3 size = Size(volume);
        float radius = SourceRadius(size);
        AmbientFluid air = AmbientFluid.Air with { Temperature = volume.Air };
        SimulationShape bed = SimulationShape.Ball(Vector3.Zero, volume.Flame.Width / 2d);
        Option<Fuel> fuel = volume.Burning.Map(_ => Fire.Presets.Find(named => named.Value with { Brightness = volume.Fire.Brightness } == volume.Fire)
            .Bind(static named => Fuel.Presets.Find(burned => string.Equals(burned.Key, named.Key, StringComparison.Ordinal))).Map(static burned => burned.Value).IfNone(Fuel.Wood));
        return new(Box(size), new FluidResolution(UnitsNet.Length.FromMeters(Longest(size) / int.Max(volume.NoiseCells, 1))) { Steps = 16u }, s_fluid with {
            Medium = air,
            Gravity = volume.Inward(s_fluid.Gravity),
            Wind = volume.Inward(volume.Wind),
            Fuel = fuel,
            Sources = fuel.Match(
                Some: burned => Seq(
                    new FluidSource(bed) { Supply = FluidSupply.Total.Burner(volume.Flame.Height, volume.Flame.Width, burned) },
                    new FluidSource(bed) { Supply = Warmed(air, FlameWarmth) }),
                None: () => Seq(new FluidSource(SimulationShape.Ball(new Vector3(0f, radius, 0f), UnitsNet.Length.FromMeters(radius))) { Supply = Warmed(air, SmokeWarmth, SourceDensity) })),
        }, interval);
    }

    private static SolvedScene.Flow Flow(CloudDeck deck, CloudVolume body, NodaTime.Duration interval) {
        const int Thermals = CloudSpacings * CloudSpacings;
        Vector3 size = Size(deck, body);
        float radius = SourceRadius(size);
        return new(Box(size), new FluidResolution(UnitsNet.Length.FromMeters(Longest(size) / Cells)), s_fluid with {
            Gravity = -Vector3.UnitY * s_fluid.Gravity.Length(),
            Sources = toSeq(Range(0, Thermals)).Map(index => {
                (float across, float along) = float.SinCos(deck.Seed + index * float.Pi * (3f - float.Sqrt(5f)));
                float share = 0.36f * float.Sqrt(index / (float)Thermals);
                return new FluidSource(SimulationShape.Ball(new Vector3(share * size.X * across, 0f, share * size.Z * along), UnitsNet.Length.FromMeters(radius))) {
                    Supply = Warmed(AmbientFluid.Air, CloudWarmth * (1f - index / (2f * Thermals)), CloudWater),
                };
            }).Strict(),
        }, interval);
    }

    private static FluidSupply.Toward Warmed(AmbientFluid air, float warmth, float smoke = 0f) {
        UnitsNet.Frequency pace = UnitsNet.Frequency.FromPerSecond(20);
        return new(new Matter { Temperature = UnitsNet.Temperature.FromKelvins(air.Temperature.Kelvins + warmth), Smoke = UnitsNet.Density.FromKilogramsPerCubicMeter(smoke) },
            smoke > 0f ? MatterRates.Alike(pace) : new MatterRates { Temperature = pace });
    }

    private static Vector2 Ground(Vector3 world) => new(world.X, -world.Y);

    private static SolvedScene.Water Water(Sea sea, EffectContext context) {
        OceanFoam foam = new();
        float ring = (float)foam.Size.Meters;
        Vector3 eye = context.Camera.Map(static camera => camera.ViewToWorld.Translation).IfNone(Vector3.Zero);
        return new(OceanSea.Breeze with { Wind = sea.Wind, Fetch = sea.Fetch, Depth = sea.Look.Depth }, foam with { Center = ring * Vector2.Round(Ground(eye) / ring) }, Interval(sea.Clock));
    }

    // --- [EDITS]

    internal static Option<Property<Effect, bool>> Switch(Effect effect, Option<Workspace> room) {
        return effect switch {
            Effect<VolumeScene> { State.Volumes.IsEmpty: false } => Some(Of<VolumeScene>(static scene => scene.Volumes.ForAll(static volume => volume.Density.IsSome || volume.Form is VolumeForm.Sprites), (scene, on) => on
                ? Started(scene)
                : scene with { Volumes = scene.Volumes.Filter(static volume => volume.Form is not VolumeForm.Sprites).Map(Freed).Strict(), Clock = Stopped(scene.Clock) })),
            Effect<Sky> => Some(Of<Sky>(static sky => sky.Clouds.Exists(static deck => deck.Body is CloudVolume), (sky, on) => on ? Clouded(sky) : sky with { Clouds = sky.Clouds.Map(Rising).Strict(), Clock = Stopped(sky.Clock) })),
            Effect<Sea> => Some(Of<Sea>(static sea => sea.Waves.IsSome, (sea, on) => sea with {
                Waves = Conversions.Present(on, 1),
                Clock = on ? Running(sea.Clock, NodaTime.Duration.FromSeconds(12), Frame()) : Stopped(sea.Clock),
            })),
            _ => None,
        };

        Property<Effect, bool> Of<T>(Func<T, bool> read, Func<T, bool, T> written) where T : class, IEffect<T>
            => new(new Key.Named(nameof(SolvedMatter)), Wording.Write(LocalText.Culture, "Solved.Switch"), held => held is Effect<T> own ? Some(read(own.State)) : None) {
                Help = Wording.Write(LocalText.Culture, "Solved.Hint"),
                Write = Some<Func<Effect, bool, Fin<Effect>>>((held, on) => held is Effect<T> own ? own with { State = written(own.State, on) } : Fault.Of(FinishingReason.Missing, held.Id)),
            };

        NodaTime.Duration Frame()
            => NodaTime.Duration.FromSeconds(1d / room.Bind(static held => held.Chosen).Bind(static entry => entry.Series).Map(static series => series.Rate).IfNone(Clip.PicturesPerSecond));

        static Vector3 Metric(Point3d at, LengthUnit unit) {
            double meters = LengthUnit.Scale(in unit, in LengthUnit.Meters);
            return new((float)(meters * at.X), (float)(meters * at.Y), (float)(meters * at.Z));
        }

        VolumeScene Started(VolumeScene scene) {
            Option<Vector3> surface = room.Bind(held => held.Picture.Frame.Bind(shown => shown.SurfaceAt(held.View.Spot).Map(at => Metric(at, shown.Camera.Unit))));
            Seq<Volume> volumes = scene.Volumes.Fold((Made: Seq<Volume>(), Next: 1), (held, volume) => {
                Volume made = volume.Form is VolumeForm.Sprites ? volume : Numbered(volume, held.Next, surface);
                return (held.Made.Add(made), held.Next + (made.Burning.IsSome ? 3 : made.Density.IsSome ? 1 : 0));
            }).Made;
            NodaTime.Duration start = volumes.Filter(static volume => volume.Density.IsSome).Map(static volume => {
                Vector3 size = Size(volume);
                return volume.Burning.IsSome ? Risen(size, (float)volume.Flame.Width.Meters / 2f, FlameWarmth) : Risen(size, SourceRadius(size), SmokeWarmth);
            }).Fold(NodaTime.Duration.Zero, NodaTime.Duration.Max);
            return scene with {
                Volumes = volumes.Exists(static volume => volume.Burning.IsSome) && !volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? volumes.Add(Volume.Embers) : volumes,
                Clock = Running(scene.Clock, start, Frame()),
            };
        }

        static Volume Numbered(Volume volume, int number, Option<Vector3> surface) {
            Volume placed = volume with { Floor = volume.Floor == Vector3.Zero ? surface.IfNone(volume.Floor) : volume.Floor, NoiseCells = volume.NoiseCells > 1 ? volume.NoiseCells : Cells };
            (UnitsNet.Length width, UnitsNet.Length height) = (volume.Flame.Width, volume.Flame.Height);
            UnitsNet.Length side = UnitsNet.Length.FromMeters(double.Max(3d * width.Meters.ToDouble(), 1.2d * height.Meters.ToDouble()));
            return volume switch {
                { Burning.IsSome: true } => placed with { Density = number, Temperature = number + 1, Burning = number + 2 },
                { Form: VolumeForm.Flame } => placed.Solved(number, number + 1, number + 2) with { SizeX = side, SizeY = height * 2.2d, SizeZ = side },
                _ => placed with { Density = number },
            };
        }

        static Volume Freed(Volume volume)
            => volume.Burning.IsSome
                ? volume with { Form = VolumeForm.Flame, Density = None, Temperature = None, Burning = None, SizeX = UnitsNet.Length.Zero, SizeY = UnitsNet.Length.Zero, SizeZ = UnitsNet.Length.Zero }
                : volume with { Density = None };

        static CloudDeck Rising(CloudDeck deck)
            => (deck.Body, CloudDeck.Congestus.Body) is (CloudVolume { SizeX: var side }, CloudUpdrafts updrafts)
                ? deck with { Body = updrafts with { Spacing = side / CloudSpacings, Radius = updrafts.Radius * (side / CloudSpacings / updrafts.Spacing) } } : deck;

        Sky Clouded(Sky sky) {
            (Vector3 eye, Vector3 ahead) = room.Bind(static held => held.Picture.Frame).Map(static shown => {
                Point3d origin = shown.Camera.Frame.Origin;
                Vector3d way = shown.Camera.Target - origin;
                double length = double.Max(double.Hypot(way.X, way.Y), RhinoMath.ZeroTolerance);
                return (Metric(origin, shown.Camera.Unit), new Vector3((float)(way.X / length), (float)(way.Y / length), 0f));
            }).IfNone((Vector3.Zero, Vector3.UnitY));
            static bool Volumetric(CloudDeck deck) => deck.Body is CloudUpdrafts or CloudVolume;
            Seq<CloudDeck> decks = (sky.Clouds.Exists(Volumetric) ? sky.Clouds : sky.Clouds.Add(CloudDeck.Congestus))
                .Offsets(1u, static (next, deck) => Volumetric(deck) ? next + 1u : next, (deck, number) => deck.Body switch {
                    CloudVolume body => deck with { Body = body with { Grid = number } },
                    CloudUpdrafts updrafts => Boxed(deck, updrafts, number),
                    CloudSheet or CloudStreaks or CloudNoise or null => deck,
                }).Strict();
            return sky with {
                Clouds = decks,
                Clock = Running(sky.Clock, decks.Choose(static deck => deck.Body is CloudVolume body ? Some(Size(deck, body)) : None)
                    .Map(static size => Risen(size, SourceRadius(size), CloudWarmth)).Fold(NodaTime.Duration.Zero, NodaTime.Duration.Max), NodaTime.Duration.FromMilliseconds(250)),
            };

            CloudDeck Boxed(CloudDeck deck, CloudUpdrafts updrafts, uint number) {
                UnitsNet.Length side = updrafts.Spacing * CloudSpacings;
                double away = 3d * deck.BaseHeight.Meters.ToDouble() + side.Meters.ToDouble() / 2d;
                Vector2 middle = Ground(eye + (float)away * ahead);
                bool placed = deck.CenterX != UnitsNet.Length.Zero || deck.CenterZ != UnitsNet.Length.Zero;
                return deck with {
                    Body = new CloudVolume {
                        Grid = number, SizeX = side, SizeZ = side, Threshold = CloudWater / 10f, Softness = UnitsNet.Length.FromMeters(double.Max(side.Meters.ToDouble(), deck.Depth.Meters.ToDouble()) / Cells), Kind = CloudGrid.Density,
                    },
                    CenterX = placed ? deck.CenterX : UnitsNet.Length.FromMeters(middle.X),
                    CenterZ = placed ? deck.CenterZ : UnitsNet.Length.FromMeters(middle.Y),
                };
            }
        }

        static EffectClock Running(EffectClock clock, NodaTime.Duration start, NodaTime.Duration frame) => clock with { Clock = start, Hold = Hold.Clamped(frame) };

        static EffectClock Stopped(EffectClock clock) => clock with { Clock = NodaTime.Duration.Zero, Hold = None };
    }
}
