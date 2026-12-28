using System.ComponentModel;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A scene with the time from one state to the next. Equal ones solve the same frames, whichever way a moment is reached")]
public closed record SolvedScene(NodaTime.Duration Interval) {
    [Description("Smoke, fire, wind or ink in water")]
    public sealed record Flow(SimulationDomain Box, FluidResolution Resolution, FluidScene Scene, NodaTime.Duration Interval) : SolvedScene(Interval) {
        [Description("Particles its air carries, as the embers of a fire, and the most of them at once")]
        public Option<(ParticleDesign Design, uint Capacity)> Carried { get; init; }
    }

    [Description("A sea with the white water its crests leave")]
    public sealed record Water(OceanSea Sea, OceanFoam Foam, NodaTime.Duration Interval) : SolvedScene(Interval);

    [Description("Time of the frame a time falls on")]
    internal NodaTime.Duration Moment(NodaTime.Duration time) => Interval * (long)double.Round(double.Max(time / Interval, 0d), MidpointRounding.AwayFromZero);
}

// --- [CACHE]

[Description("Worlds of the scenes a host draws, each named by its scene, with the last ones used kept for the pictures to come. One that made room for another solves the same frames again once a picture asks for them. "
    + "The history is the bytes each keeps for earlier frames")]
public sealed class SceneCache(MetalRenderer renderer, int capacity, ulong history) : IDisposable {
    private sealed record Standing<TSolver>(SimulationWorld World, TSolver Solver, Seq<IDisposable> Parts) : IDisposable {
        [Description("Names its frames, so what a picture draws from one of them is found again for the next picture")]
        internal UInt128 Name { get; } = MemoryMarshal.Read<UInt128>(Guid.NewGuid().ToByteArray());

        public void Dispose() => Parts.Iter(static part => part.Dispose());
    }

    private readonly IScopedAsyncCache<SolvedScene.Flow, Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> _flows =
        Kept<SolvedScene.Flow, (Solver<FluidScene>, Option<Solver<ParticleDesign>>)>(capacity);

    private readonly IScopedAsyncCache<SolvedScene.Water, Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> _waters = Kept<SolvedScene.Water, (Solver<OceanSea>, Solver<OceanFoam>)>(capacity);

    // --- [MOMENTS]

    [Description("A quantity of a flow at every moment, for the pictures of a shot. One moment is solved before this answers and tells how the cells are read. "
        + "Any other is solved as a picture that reads it is drawn and held until its commands end, so pictures drawn one after another hold one moment each")]
    public IO<Func<NodaTime.Duration, VolumeGrid>> Volume(SolvedScene.Flow flow, FluidQuantity quantity, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true) {
        IO<Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> standing = Leased(_flows, flow, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from stated in frame.Volume(world.Solver.Fluid, quantity)
                       let cells = Cells(flow, world.Name, (uint)quantity, standing, (reached, solver) => reached.Volume(solver.Fluid, quantity).Map(static KernelResource (grid) => grid.Cells))
                       select new Func<NodaTime.Duration, VolumeGrid>(time => new VolumeGrid(cells(time), stated.Reading with {
                           picture = new field_picture_slot { form = field_picture_form.volume },
                           time = (float)flow.Moment(time).TotalSeconds,
                       }))).Bracket(), clears);
    }

    [Description("A sea at every moment in the same way, with the foam on it")]
    public IO<Func<NodaTime.Duration, SeaRelief>> Sea(SolvedScene.Water water, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true) {
        IO<Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> standing = Leased(_waters, water, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from stated in frame.Sea(world.Solver.Sea)
                       let side = world.Solver.Foam.Capacity
                       let waves = Cells(water, world.Name, 0u, standing, static (reached, solver) => reached.Sea(solver.Sea).Map(static KernelResource (relief) => relief.Waves))
                       let foam = Cells(water, world.Name, 1u, standing, static (reached, solver) => reached.Sea(solver.Sea, Some(solver.Foam))
                           .Bind(static relief => IO.lift(relief.Foam.Map(static KernelResource (white) => white.Ages).ToFin(Fault.Of(MetalReason.Missing, typeof(OceanFoam))))))
                       select new Func<NodaTime.Duration, SeaRelief>(time => new SeaRelief(waves(time), stated.Bands) { Foam = (foam(time), Region(stated.Bands, side, time)) })).Bracket(), clears);

        unsafe effect_water_window Region(effect_water_bands bands, uint side, NodaTime.Duration time) {
            simulation_foam rings = water.Foam.Record;
            return NativeMethods.simulation_foam_window(&rings, &bands, side, water.Moment(time).TotalSeconds);
        }
    }

    [Description("The particles a flow carries at every moment in the same way, as a camera sees them, lit and hidden by the volumes around them where those are given. The camera stands in the axes the flow is solved in")]
    public IO<Func<NodaTime.Duration, Camera, Option<SurroundingVolumes>, SpriteScene>> Sprites(SolvedScene.Flow flow, Seq<ParticleLook> looks, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true) {
        IO<Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> standing = Leased(_flows, flow, Opened);
        return Roomed((from world in standing
                       from particles in IO.lift(Carried(world.Solver))
                       from frame in use(world.World.Advance(now, progress))
                       from living in frame.Living(particles)
                       from bound in ParticleView.Bound(renderer, looks, Gamut.StandardRgb)
                       select new Func<NodaTime.Duration, Camera, Option<SurroundingVolumes>, SpriteScene>((time, camera, around) => new ParticleView(camera) { Looks = looks, Volumes = around }.Seen(bound, particles, new LivingParticles(
                           Rows(world.Name, 0u, living.Particles, static held => held.Particles, time), Rows(world.Name, 1u, living.Homes, static held => held.Homes, time), Rows(world.Name, 2u, living.Order, static held => held.Order, time),
                           Rows(world.Name, 3u, living.Store, static held => held.Store, time), Rows(world.Name, 4u, living.Count, static held => held.Count, time), flow.Moment(time).TotalSeconds), flow.Interval))).Bracket(), clears);

        KernelRows Rows(UInt128 name, uint number, KernelRows stated, Func<LivingParticles, KernelRows> read, NodaTime.Duration time) {
            (UInt128 key, IO<IGpuResource> opened) = Reached(flow, name, (1u << 16) + number, standing, time, (reached, solver) => IO.lift(Carried(solver)).Bind(reached.Living).Map(KernelResource (living) => read(living)));
            return new KernelRows.Deferred(key, stated.Count, stated.Stride, opened);
        }

        static Fin<Solver<ParticleDesign>> Carried((Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried) solver) => solver.Carried.ToFin(Fault.Of(MetalReason.Missing, typeof(ParticleDesign)));
    }

    private Func<NodaTime.Duration, KernelVolume> Cells<TSolver>(SolvedScene scene, UInt128 name, uint number, IO<Standing<TSolver>> standing, Func<SimulationFrame, TSolver, IO<KernelResource>> read)
        => time => {
            (UInt128 key, IO<IGpuResource> opened) = Reached(scene, name, number, standing, time, read);
            return new KernelVolume.Deferred(key, opened);
        };

    [Description("What is read of a world at a moment, with a name for it. The number tells one thing read of the world from another")]
    private (UInt128 Key, IO<IGpuResource> Opened) Reached<TSolver>(
        SolvedScene scene, UInt128 name, uint number, IO<Standing<TSolver>> standing, NodaTime.Duration time, Func<SimulationFrame, TSolver, IO<KernelResource>> read)
        => (name ^ ((UInt128)number << 96) ^ (UInt128)scene.Moment(time).ToInt128Nanoseconds(), Roomed(standing.Bind(world =>
            (from frame in use(world.World.Advance(scene.Moment(time)))
             from found in read(frame, world.Solver)
             from lent in IO.lift(found switch {
                 KernelVolume.Held { Resource: TextureLease { Texture: var texture } } => Fin.Succ<IGpuResource>(TextureLease.Lent(texture, owner: frame)),
                 KernelRows.Held { Resource: BufferLease { Buffer: var buffer } } => BufferLease.Lent(buffer, owner: frame),
                 _ => Fault.Of(MetalReason.Unsupported, found.GetType()),
             })
             select lent).BracketFail()).Bracket()));

    // --- [WORLDS]

    private IO<Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> Opened(SolvedScene.Flow flow)
        => (from world in use(renderer.World(flow.Interval, history))
            from fluid in use(world.Fluid(flow.Box, flow.Resolution, flow.Scene))
            from carried in flow.Carried.Traverse(particles => use(world.Particles(fluid, particles.Capacity, particles.Design))).As()
            select new Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>(world, (fluid, carried), [.. carried.ToSeq(), fluid, world])).BracketFail();

    private IO<Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> Opened(SolvedScene.Water water)
        => (from world in use(renderer.World(water.Interval, history))
            from sea in use(world.Ocean(water.Sea))
            from foam in use(world.Foam(sea, water.Foam))
            select new Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>(world, (sea, foam), [foam, sea, world])).BracketFail();

    [Description("Once more with the room of every world no picture reads now, where a Mac has none left. A caller that spares them gets an answer from the room there is")]
    private IO<T> Roomed<T>(IO<T> solving, bool clears = true) => solving | @catch(error => clears && error.HasReason(MetalReason.OutOfMemory), _ => IO.lift(Clear) >> solving);

    private static IO<Standing<TSolver>> Leased<TScene, TSolver>(IScopedAsyncCache<TScene, Standing<TSolver>> worlds, TScene scene, Func<TScene, IO<Standing<TSolver>>> opened) where TScene : SolvedScene {
        return use(IO.liftVAsync(environment => worlds.ScopedGetOrAddAsync(scene, missing => MadeAsync(missing, environment)))).Map(static lease => lease.Value);

        async Task<Scoped<Standing<TSolver>>> MadeAsync(TScene missing, EnvIO environment) => new(await opened(missing).RunAsync(environment).ConfigureAwait(false));
    }

    private static IScopedAsyncCache<TScene, Standing<TSolver>> Kept<TScene, TSolver>(int capacity) where TScene : SolvedScene
        => new ConcurrentLruBuilder<TScene, Standing<TSolver>>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    [Description("Lets go of every world. Pictures under way keep those they read")]
    public void Clear() {
        _flows.Clear();
        _waters.Clear();
    }

    public void Dispose() => Clear();
}
