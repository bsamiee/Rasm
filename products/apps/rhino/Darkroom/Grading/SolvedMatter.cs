using System.ComponentModel;
using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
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

[Description("Smoke, fire, clouds and seas an effect asks to be solved, by the numbers in its settings. The settings alone name a solve, so a picture, a print and a film show the same frames")]
internal static class SolvedMatter {
    private sealed class Share(Action<double> said) : IProgress<double> {
        public void Report(double value) => said(value);
    }

    [Description("Where a box goes that nobody has placed: on what shows at the held place, or for clouds ahead of the camera. In meters, with the time of one frame")]
    private sealed record Setting(Option<Vector3> Surface, Vector3 Eye, Vector3 Ahead, NodaTime.Duration Frame) {
        internal static Setting Of(Option<Workspace> room) {
            NodaTime.Duration frame = NodaTime.Duration.FromNanoseconds((long)(1e9d / room.Bind(static held => held.Chosen).Bind(static entry => entry.Series).Map(static series => series.Rate).IfNone(24d)));
            return room.Bind(held => held.Picture.Frame.Map(shown => {
                double meters = LengthUnit.Scale(shown.Camera.Unit, in LengthUnit.Meters);
                Vector3 Metric(Vector3d at) => new((float)(meters * at.X), (float)(meters * at.Y), (float)(meters * at.Z));
                Vector3d ahead = shown.Camera.Target - shown.Camera.Frame.Origin;
                return new Setting(shown.SurfaceAt(held.View.Spot).Map(at => Metric((Vector3d)at)), Metric((Vector3d)shown.Camera.Frame.Origin),
                    Metric(new Vector3d(ahead.X, ahead.Y, 0d) / (meters * double.Max(double.Hypot(ahead.X, ahead.Y), RhinoMath.ZeroTolerance))), frame);
            })).IfNone(() => new Setting(None, Vector3.Zero, Vector3.UnitY, frame));
        }
    }

    [Description("A solve that found no room beside the others its picture asked for, with the way to try it again")]
    private sealed record Refusal(Effect Effect, Seq<Effect> Asked, Error Reason, IO<Unit> Again) {
        [Description("Whether the same is asked for again. A solve that changed, or one turned off beside it, can have made room")]
        internal bool Holds(Effect effect, Seq<Effect> asked) => Lacks(effect) && Asked.Count == asked.Count && Asked.Zip(asked).ForAll(static pair => Same(pair.First, pair.Second));

        internal bool Lacks(Effect effect) => Same(Effect, effect);

        private static bool Same(Effect first, Effect second) => first.Id == second.Id && !SolvesAnew(first, second);
    }

    private const int Cells = 96;
    private const int Worlds = 6;
    private const int Refusals = 16;
    private const ulong HistoryShare = 32;
    private const float Gravity = 9.81f;
    private const float SourceShare = 0.12f;
    private const float SourceDensity = 0.01f;
    private const float SmokeWarmth = 60f;
    private const float FlameWarmth = 900f;
    private const double EmberRate = 700d;
    private const double EmberLife = 12d;
    private const float CloudWarmth = 10f;
    private const float CloudWater = 0.001f;
    private const float CloudEdge = 0.1f;
    private const float CloudSpacings = 3f;
    private const int Thermals = 9;
    private static readonly NodaTime.Duration s_cloudFrame = NodaTime.Duration.FromMilliseconds(250);
    private static readonly NodaTime.Duration s_seaStart = NodaTime.Duration.FromSeconds(12);

    private static readonly Atom<HashMap<Effect, Fin<double>>> s_states = Atom(HashMap<Effect, Fin<double>>());
    private static readonly Atom<Seq<Refusal>> s_refused = Atom(Seq<Refusal>());
    private static readonly Atom<long> s_returns = Atom(0L);
    private static int s_trying;
    private static readonly Lazy<Fin<SceneCache>> s_scenes = new(static () => GradeEffect.Renderer
        .Map(static renderer => new SceneCache(renderer, Worlds, (ulong)renderer.Device.RecommendedMaxWorkingSetSize / HistoryShare)).RunSafe());

    static SolvedMatter()
        => RhinoDoc.CloseDocument += static (_, _) => ignore(s_scenes.IsValueCreated ? s_scenes.Value.Iter(static scenes => scenes.Clear()) : unit);

    // --- [SUPPLY]

    [Description("A solve under way moved on by a tenth, ended, failed or found room")]
    internal static HostEvent<Unit> Changed { get; } = HostEvent.Of(s_states).Signal() + HostEvent.Of(s_refused).Signal();

    [Description("An effect that was left out for want of memory has been solved after all, so the pictures are drawn once more")]
    internal static HostEvent<long> Returned { get; } = HostEvent.Of(s_returns);

    [Description("How often that was, which a picture is known by beside its revision")]
    internal static long Returns => s_returns.Value;

    [Description("Tries what found no room once more, when Rhino is looked at again and when a document or a render gives its memory back")]
    internal static IO<Unit> Follow
        => (ApplicationEvents.Fronted + DocumentEvents.Closing.Signal() + (RenderEvents.Finished.Signal() | HostEvent.Empty<Unit>())).Within(static _ => Retried, Delivery.Started);

    [Description("One try at a time, of the solves the last picture went without, stands for every picture that waits. It takes no room from what others solve, and the pictures stay as they are unless one of them finds some")]
    private static IO<Unit> Retried
        => (from first in use(static () => Interlocked.Exchange(ref s_trying, 1) is 0, static first => when(first, IO.lift(static () => ignore(Interlocked.Exchange(ref s_trying, 0)))).As())
            from missed in IO.lift(() => s_refused.Value.Filter(_ => first).Strict())
            from tried in missed.Head.Traverse(last => missed.Tail.Filter(held => held.Holds(held.Effect, last.Asked))
                .Fold(last.Again, static (tried, next) => tried | @catch(static error => error.HasReason(MetalReason.OutOfMemory), _ => next.Again)) >> Returning).As()
            select unit).Bracket()
            | @catch(static error => error.HasReason(MetalReason.OutOfMemory), static _ => unitIO);

    private static IO<Unit> Returning => s_refused.SwapIO(static _ => Seq<Refusal>()).Map(unit) >> s_returns.SwapIO(static returns => returns + 1).Map(unit);

    [Description("Solves what the effects of a chain ask for at the moment of a picture. One that fails is left out, and the picture is drawn without it")]
    internal static IO<EffectContext> Supplied(EffectChain chain, EffectContext context) => Supplied(chain, context, shown: context.Live || context.Rendering);

    [Description("The same for a frame that is only looked at, in whole or in part. It goes without a solve that has found no room, so no edit waits for it to fail again")]
    internal static IO<EffectContext> Shown(EffectChain chain, EffectContext context) => Supplied(chain, context, shown: true);

    private static IO<EffectContext> Supplied(EffectChain chain, EffectContext context, bool shown) {
        Seq<(Effect Effect, Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>> Solve)> solves = chain.Effects.Filter(static effect => effect.Runs)
            .Choose(effect => Solving(effect, context).Map(solve => (Effect: effect, Solve: solve))).Strict();
        Seq<Effect> asked = solves.Map(static row => row.Effect).Strict();
        return solves.MapM(row => Reported(row.Effect, asked, context, shown, row.Solve).Map(made => (row.Effect.Id, made)))
            .Map(made => context with { Solved = toHashMap(made) });
    }

    private static Option<Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>>> Solving(Effect effect, EffectContext context, bool clears = true) {
        return effect switch {
            Effect<VolumeScene> { State: var scene } => scene.Volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? Some(Sparked(scene)) : Filled(scene),
            Effect<Sky> { State: var sky } => Flowing(sky.Clock, sky.Clouds.Choose(deck => deck.Body is CloudVolume body
                ? Some(((int)body.Grid, FluidQuantity.Smoke, 1f, Flow(deck, body, Interval(sky.Clock)))) : None)),
            Effect<Sea> { State: { Waves: var waves } sea } => waves.Map<Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>>>(number => progress =>
                from scenes in IO.lift(static () => s_scenes.Value)
                from at in scenes.Sea(Water(sea, context), sea.Clock.At(context).Held, Some(progress), clears)
                select new Func<EffectContext, EffectSupply>(shown => new EffectSupply { Seas = toSeq(Range(0, number)).Map(_ => at(sea.Clock.At(shown).Held)).Strict() })),
            _ => None,
        };

        static Seq<(int, FluidQuantity, float, SolvedScene.Flow)> Read(Volume volume, SolvedScene.Flow flow) {
            Seq<(Option<int> Number, FluidQuantity Quantity, float Gain)> numbers = [
                (volume.Density, FluidQuantity.Smoke, volume.Burning.IsSome ? 1f : 1f / SourceDensity), (volume.Temperature, FluidQuantity.Temperature, 1f), (volume.Burning, FluidQuantity.Burning, 1f),
            ];
            return numbers.Choose(row => row.Number.Map(number => (number, row.Quantity, row.Gain, flow))).Strict();
        }

        Option<Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>>> Filled(VolumeScene scene) => Flowing(scene.Clock, scene.Volumes.Bind(volume => Read(volume, Flow(scene, volume))));

        Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>> Sparked(VolumeScene scene)
            => progress =>
                from burning in IO.lift((from solve in Filled(scene) from fire in Burning(scene) select (Solve: solve, Fire: fire)).ToFin(Wording.Reason(LocalText.Culture, "Solved.NoFire")))
                from given in burning.Solve(progress)
                from scenes in IO.lift(static () => s_scenes.Value)
                from embers in scenes.Sprites(Flow(scene, burning.Fire), [ParticleLook.Ember with { Emissivity = ParticleLook.Ember.Emissivity.Value / (float)scene.White.CandelasPerSquareMeter }],
                    scene.Clock.At(context).Held, Some(progress), clears)
                select new Func<EffectContext, EffectSupply>(shown => {
                    EffectSupply supply = given(shown);
                    return supply with { Embers = Some<Func<VolumeScene, Picture, EffectContext, Fin<Picture>>>((drawn, over, at) => drawn.With(burning.Fire, embers, supply.Volumes, over, at)) };
                });

        Option<Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>>> Flowing(
            EffectClock clock, Seq<(int Number, FluidQuantity Quantity, float Gain, SolvedScene.Flow Flow)> asked)
            => Some(asked.Strict()).Filter(static rows => !rows.IsEmpty).Map<Func<IProgress<double>, IO<Func<EffectContext, EffectSupply>>>>(rows => progress =>
                from scenes in IO.lift(static () => s_scenes.Value)
                from solved in rows.MapM(row => scenes.Volume(row.Flow, row.Quantity, clock.At(context).Held, Some(progress), clears).Map(at => (row.Number, row.Gain, At: at)))
                let given = toSeq(Range(1, solved.Fold(0, static (most, row) => int.Max(most, row.Number)))).Choose(number => solved.Find(row => row.Number == number) || solved.Head).Strict()
                select new Func<EffectContext, EffectSupply>(shown => new EffectSupply { Volumes = given.Map(row => row.At(clock.At(shown).Held).Spread(row.Gain)).Strict() }));
    }

    private static IO<Fin<T>> Reported<T>(Effect effect, Seq<Effect> asked, EffectContext context, bool shown, Func<IProgress<double>, IO<T>> solve) {
        return IO.lift(() => s_refused.Value.Find(held => shown && held.Holds(effect, asked)))
            .Bind(refused => refused.Match(Some: held => Missed(held).Map(_ => Omitted(held.Reason)), None: Solved));

        IO<Unit> Missed(Refusal refusal)
            => unless(s_refused.Value.Head.Exists(last => ReferenceEquals(last, refusal)), s_refused.SwapIO(held => held.Exists(row => ReferenceEquals(row, refusal))
                ? refusal.Cons(held.Filter(row => !ReferenceEquals(row, refusal))).Strict() : held).Map(unit)).As();

        IO<Fin<T>> Solved()
            => ((from made in solve(new Share(share => Said(share < 1d ? Some(Fin.Succ(double.Floor(10d * share) / 10d)) : None)))
                 from said in IO.lift(() => Said(None))
                 from settled in Settled()
                 select Fin.Succ(made))
                | @catch(RhinoResults.NotCancelled, error => Failed(error).Map(_ => Omitted(error))))
            .Ensuring(IO.lift(() => s_states.Value.Find(effect).Exists(static held => held.IsSucc) ? Said(None) : unit));

        IO<Unit> Settled() => when(!shown && s_refused.Value.Exists(held => held.Holds(effect, asked)), Returning).As();

        Fin<T> Omitted(Error error)
            => Fin.Fail<T>(Error.New(Wording.Write(LocalText.Culture, "Solved.Omitted", ("effect", effect.Kind.Name), ("reason", Reason(error, new QuantityFormat(LocalText.Culture)))), error));

        IO<Unit> Failed(Error error) {
            bool cramped = error.HasReason(MetalReason.OutOfMemory);
            return unless(s_refused.Value.Exists(held => held.Effect.Id == effect.Id) || s_states.Value.Find(effect).Exists(static held => held.IsFail), IO.lift(() => Session.Failed(error))).As()
                >> when(cramped, s_refused.SwapIO(held => new Refusal(effect, asked, error, Again()).Cons(held.Filter(row => !row.Holds(effect, asked))).Take(Refusals).Strict()).Map(unit)).As()
                >> IO.lift(() => Said(Conversions.Present(!cramped, Fin.Fail<double>(error))));
        }

        IO<Unit> Again()
            => Solving(effect, new EffectContext(context.Extent, context.Working, context.Display) { Time = context.Time, Camera = context.Camera }, clears: false)
                .Map(static retried => retried(new Share(static _ => { })).Map(static _ => unit)).IfNone(unitIO);

        Unit Said(Option<Fin<double>> state) => ignore(s_states.Swap(held => state.Match(Some: next => held.AddOrUpdate(effect, next), None: () => held.Remove(effect))));
    }

    [Description("What a person reads at the effect: how far its solve is, why it was left out, or that its water lies level")]
    internal static Option<(string Text, bool Refused)> Note(Effect effect, QuantityFormat format) {
        return s_states.Value.Find(effect).Map(state => state.Match(
                Succ: share => (Wording.Write(format.Culture, "Solved.Under", ("percent", (int)double.Round(100d * share, MidpointRounding.ToEven))), false),
                Fail: LeftOut))
            || s_refused.Value.Find(held => held.Lacks(effect)).Map(held => LeftOut(held.Reason))
            || Conversions.Present(effect is Effect<Sea> { State.Waves.IsNone: true }, (Wording.Write(format.Culture, "Solved.Level"), false));

        (string, bool) LeftOut(Error error) => (Wording.Write(format.Culture, "Solved.LeftOut", ("reason", Reason(error, format))), true);
    }

    private static string Reason(Error error, QuantityFormat format)
        => error.HasReason(MetalReason.OutOfMemory) ? Wording.Write(format.Culture, "Solved.NoRoom") : Wording.Refusal(error, format, format.Culture);

    [Description("Whether another value of a setting asks for another solve, which a row of small pictures would each wait for")]
    internal static bool SolvesAnew(Effect first, Effect second)
        => (first, second) switch {
            (Effect<VolumeScene> { State: var before }, Effect<VolumeScene> { State: var after }) => Flows(before) != Flows(after),
            (Effect<Sky> { State: var before }, Effect<Sky> { State: var after }) => Decks(before) != Decks(after),
            (Effect<Sea> { State: { Waves.IsSome: true } before }, Effect<Sea> { State: var after }) => (before.Wind, before.Fetch, before.Look.Depth, before.Clock) != (after.Wind, after.Fetch, after.Look.Depth, after.Clock),
            _ => false,
        };

    // --- [SCENES]

    private static NodaTime.Duration Interval(EffectClock clock) => clock.Hold.Map(static hold => (NodaTime.Duration)hold).IfNone(static () => NodaTime.Duration.FromSeconds(1d / 24d));

    private static Seq<SolvedScene.Flow> Flows(VolumeScene scene) => scene.Volumes.Filter(static volume => volume.Density.IsSome).Map(volume => Flow(scene, volume)).Strict();

    [Description("The fire whose embers a scene shows, its first")]
    private static Option<Volume> Burning(VolumeScene scene) => scene.Volumes.Find(static volume => volume.Burning.IsSome);

    private static Seq<SolvedScene.Flow> Decks(Sky sky) => sky.Clouds.Choose(deck => deck.Body is CloudVolume body ? Some(Flow(deck, body, Interval(sky.Clock))) : None).Strict();

    private static Vector3 Size(Volume volume) => new((float)volume.SizeX.Meters, (float)volume.SizeY.Meters, (float)volume.SizeZ.Meters);

    private static float Longest(Vector3 size) => float.Max(size.X, float.Max(size.Y, size.Z));

    private static float SourceRadius(Vector3 size) => SourceShare * float.Min(size.X, size.Z);

    [Description("Time in which matter so warm has risen through its box and turned over there, the moment a still shows and a film starts at")]
    private static NodaTime.Duration Risen(Vector3 size, float radius, float warmth)
        => NodaTime.Duration.FromSeconds(double.Ceiling(double.Max(4d, 1.5d * size.Y / double.Sqrt(Gravity * warmth / AmbientFluid.Air.Temperature.Kelvins.ToDouble() * radius))));

    [Description("A box about the middle of its floor, y up, closed below alone")]
    private static SimulationDomain Box(Vector3 size)
        => new(size) { Origin = new Vector3(-size.X / 2f, 0f, -size.Z / 2f), Lower = (DomainSide.Open, DomainSide.Closed, DomainSide.Open), Upper = (DomainSide.Open, DomainSide.Open, DomainSide.Open) };

    private static SolvedScene.Flow Flow(VolumeScene scene, Volume volume)
        => Flow(volume, Interval(scene.Clock)) with {
            Carried = scene.Volumes.Exists(static held => held.Form is VolumeForm.Sprites) ? Burning(scene).Filter(fire => fire.Density == volume.Density).Map(Embers) : None,
        };

    [Description("Char that leaves the bed of a fire on its air, more of it the larger the bed")]
    private static (ParticleDesign Design, uint Capacity) Embers(Volume fire) {
        double rate = double.Clamp(EmberRate * double.Pow(fire.Flame.Width.Meters.ToDouble(), 2d), 1d, 1 << 12);
        Vector3 weight = fire.Inward(new Vector3(0f, 0f, -Gravity));
        return (ParticleDesign.Embers with {
            Sources = [new ParticleSource.Emitted(SimulationShape.Ball(Vector3.Zero, fire.Flame.Width / 2d), ParticleEmission.Steady with { Rate = UnitsNet.Frequency.FromPerSecond(rate) }, ParticleBirth.Ember)],
            Forces = ParticleDesign.Embers.Forces.Map<ParticleForce>(force => force switch {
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
        Option<Fuel> fuel = Conversions.Present(volume.Burning.IsSome, Fire.Presets.Find(named => named.Value with { Brightness = volume.Fire.Brightness } == volume.Fire)
            .Bind(static named => Fuel.Presets.Find(burned => string.Equals(burned.Key, named.Key, StringComparison.Ordinal))).Map(static burned => burned.Value).IfNone(Fuel.Wood));
        return new(Box(size), new FluidResolution(UnitsNet.Length.FromMeters(Longest(size) / int.Max(volume.NoiseCells, 1))) { Steps = 16u }, new FluidScene {
            Medium = air, Gravity = volume.Inward(new Vector3(0f, 0f, -Gravity)), Wind = volume.Inward(volume.Wind), Fuel = fuel,
            Sources = fuel.Match(
                Some: burned => Seq(
                    new FluidSource(bed) { Supply = FluidSupply.Total.Burner(volume.Flame.Height, volume.Flame.Width, burned) },
                    new FluidSource(bed) { Supply = Warmed(air, FlameWarmth) }),
                None: () => Seq(new FluidSource(SimulationShape.Ball(new Vector3(0f, radius, 0f), UnitsNet.Length.FromMeters(radius))) { Supply = Warmed(air, SmokeWarmth, SourceDensity) })),
        }, interval);
    }

    [Description("Warm air of several thermals that carries the water of the cloud up. They lie in a spiral that fills the floor, each a little weaker than the one before it")]
    private static SolvedScene.Flow Flow(CloudDeck deck, CloudVolume body, NodaTime.Duration interval) {
        Vector3 size = new((float)body.SizeX.Meters, (float)deck.Depth.Meters, (float)body.SizeZ.Meters);
        float radius = SourceRadius(size);
        return new(Box(size), new FluidResolution(UnitsNet.Length.FromMeters(Longest(size) / Cells)), new FluidScene {
            Gravity = new Vector3(0f, -Gravity, 0f),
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

    [Description("The sea of the wind, the fetch and the depth its effect states. Its foam lies about the eye, by whole rings, so a camera that moves within one asks for no other solve")]
    private static SolvedScene.Water Water(Sea sea, EffectContext context) {
        OceanFoam foam = new();
        float ring = (float)foam.Size.Meters;
        Vector3 eye = context.Camera.Map(static camera => camera.ViewToWorld.Translation).IfNone(Vector3.Zero);
        return new(OceanSea.Breeze with { Wind = sea.Wind, Fetch = sea.Fetch, Depth = sea.Look.Depth }, foam with { Center = ring * Vector2.Round(new Vector2(eye.X, -eye.Y) / ring) }, Interval(sea.Clock));
    }

    // --- [SWITCH]

    [Description("Turns the solve of an effect on and off. Turned on, it gets a box where none was placed, one state for each frame of the film, and a start at which its matter has formed")]
    internal static Option<Property<Effect, bool>> Switch(Effect effect, Option<Workspace> room) {
        return effect switch {
            Effect<VolumeScene> { State.Volumes.IsEmpty: false } => Some(Of<VolumeScene>(static scene => scene.Volumes.ForAll(static volume => volume.Density.IsSome || volume.Form is VolumeForm.Sprites), (scene, on) => on
                ? Started(scene with {
                    Volumes = Sparking(scene.Volumes.Fold((Made: Seq<Volume>(), Next: 1), (held, volume) => {
                        Volume made = volume.Form is VolumeForm.Sprites ? volume : Numbered(volume, held.Next);
                        return (held.Made.Add(made), held.Next + (made.Burning.IsSome ? 3 : made.Density.IsSome ? 1 : 0));
                    }).Made)
                })
                : scene with { Volumes = scene.Volumes.Filter(static volume => volume.Form is not VolumeForm.Sprites).Map(Freed).Strict(), Clock = Stopped(scene.Clock) })),
            Effect<Sky> => Some(Of<Sky>(static sky => sky.Clouds.Exists(static deck => deck.Body is CloudVolume), (sky, on) => on ? Clouded(sky) : sky with { Clouds = sky.Clouds.Map(Rising).Strict(), Clock = Stopped(sky.Clock) })),
            Effect<Sea> => Some(Of<Sea>(static sea => sea.Waves.IsSome, (sea, on) => sea with { Waves = Conversions.Present(on, 1), Clock = on ? Running(sea.Clock, s_seaStart, Setting.Of(room).Frame) : Stopped(sea.Clock) })),
            _ => None,
        };

        Property<Effect, bool> Of<T>(Func<T, bool> read, Func<T, bool, T> written) where T : class, IEffect<T>
            => new(new Key.Named(nameof(SolvedMatter)), Wording.Write(LocalText.Culture, "Solved.Switch"), held => held is Effect<T> own ? Some(read(own.State)) : None) {
                Help = Wording.Write(LocalText.Culture, "Solved.Hint"),
                Write = Some<Func<Effect, bool, Fin<Effect>>>((held, on) => held is Effect<T> own ? own with { State = written(own.State, on) } : Fault.Of(FinishingReason.Missing, held.Id)),
            };

        VolumeScene Started(VolumeScene scene)
            => scene with {
                Clock = Running(scene.Clock, scene.Volumes.Filter(static volume => volume.Density.IsSome).Map(static volume => volume.Burning.IsSome ? Risen(Size(volume), (float)volume.Flame.Width.Meters / 2f, FlameWarmth)
                    : Risen(Size(volume), SourceRadius(Size(volume)), SmokeWarmth)).Fold(NodaTime.Duration.Zero, NodaTime.Duration.Max), Setting.Of(room).Frame),
            };

        static Seq<Volume> Sparking(Seq<Volume> volumes)
            => volumes.Exists(static volume => volume.Burning.IsSome) && !volumes.Exists(static volume => volume.Form is VolumeForm.Sprites) ? volumes.Add(Volume.Embers) : volumes;

        Volume Numbered(Volume volume, int number) {
            Volume placed = volume with { Floor = volume.Floor == Vector3.Zero ? Setting.Of(room).Surface.IfNone(volume.Floor) : volume.Floor, NoiseCells = volume.NoiseCells > 1 ? volume.NoiseCells : Cells };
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
            Setting setting = Setting.Of(room);
            Seq<CloudDeck> decks = (sky.Clouds.Exists(static deck => deck.Body is CloudUpdrafts or CloudVolume) ? sky.Clouds : sky.Clouds.Add(CloudDeck.Congestus))
                .Fold((Made: Seq<CloudDeck>(), Next: 1u), (held, deck) => {
                    Option<CloudDeck> made = deck.Body switch {
                        CloudVolume body => Some(deck with { Body = body with { Grid = held.Next } }),
                        CloudUpdrafts updrafts => Some(Boxed(deck, updrafts, held.Next)),
                        _ => None,
                    };
                    return (held.Made.Add(made.IfNone(deck)), made.IsSome ? held.Next + 1u : held.Next);
                }).Made;
            return sky with {
                Clouds = decks,
                Clock = Running(sky.Clock, decks.Choose(static deck => deck.Body is CloudVolume body ? Some(new Vector3((float)body.SizeX.Meters, (float)deck.Depth.Meters, (float)body.SizeZ.Meters)) : None)
                    .Map(static size => Risen(size, SourceRadius(size), CloudWarmth)).Fold(NodaTime.Duration.Zero, NodaTime.Duration.Max), s_cloudFrame),
            };

            CloudDeck Boxed(CloudDeck deck, CloudUpdrafts updrafts, uint number) {
                UnitsNet.Length side = updrafts.Spacing * CloudSpacings;
                double away = 3d * deck.BaseHeight.Meters.ToDouble() + side.Meters.ToDouble() / 2d;
                Vector3 middle = setting.Eye + (float)away * setting.Ahead;
                bool placed = deck.CenterX != UnitsNet.Length.Zero || deck.CenterZ != UnitsNet.Length.Zero;
                return deck with {
                    Body = new CloudVolume {
                        Grid = number, SizeX = side, SizeZ = side, Threshold = CloudEdge * CloudWater, Softness = UnitsNet.Length.FromMeters(double.Max(side.Meters.ToDouble(), deck.Depth.Meters.ToDouble()) / Cells), Kind = CloudGrid.Density,
                    },
                    CenterX = placed ? deck.CenterX : UnitsNet.Length.FromMeters(middle.X),
                    CenterZ = placed ? deck.CenterZ : UnitsNet.Length.FromMeters(-middle.Y),
                };
            }
        }

        static EffectClock Running(EffectClock clock, NodaTime.Duration start, NodaTime.Duration frame) => clock with { Clock = start, Hold = Hold.Create(frame) };

        static EffectClock Stopped(EffectClock clock) => clock with { Clock = NodaTime.Duration.Zero, Hold = None };
    }
}
