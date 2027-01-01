using System.Runtime.CompilerServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SolvedScene(NodaTime.Duration Interval) {
    public sealed record Flow(SimulationDomain Box, FluidResolution Resolution, FluidScene Scene, NodaTime.Duration Interval) : SolvedScene(Interval) {
        public Option<(ParticleDesign Design, uint Capacity)> Carried { get; init; }
    }

    public sealed record Water(OceanSea Sea, OceanFoam Foam, NodaTime.Duration Interval) : SolvedScene(Interval);

    internal Func<NodaTime.Duration, NodaTime.Duration> Moment => time => Interval * (long)double.Round(double.Max(time / Interval, 0d), MidpointRounding.AwayFromZero);
}

public sealed class SceneCache(MetalRenderer renderer, int capacity, ulong history) : IDisposable {
    private sealed record Standing<TSolver>(SimulationWorld World, TSolver Solver, Seq<IDisposable> Parts) : IDisposable {
        internal UInt128 Name { get; } = Unsafe.BitCast<Guid, UInt128>(Guid.NewGuid());

        public void Dispose() => ignore(CommandResources.Released(Parts));
    }

    private readonly IScopedAsyncCache<SolvedScene.Flow, Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> _flows =
        Kept<SolvedScene.Flow, (Solver<FluidScene>, Option<Solver<ParticleDesign>>)>(capacity);

    private readonly IScopedAsyncCache<SolvedScene.Water, Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> _waters = Kept<SolvedScene.Water, (Solver<OceanSea>, Solver<OceanFoam>)>(capacity);

    // --- [MOMENTS]

    public IO<Func<NodaTime.Duration, VolumeGrid>> Volume(SolvedScene.Flow flow, FluidQuantity quantity, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true) {
        IO<Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> standing = Leased(_flows, flow, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from reading in frame.Volume(world.Solver.Fluid, quantity).Map(static stated => stated.Reading with { picture = new field_picture_slot { form = field_picture_form.volume } })
                       select (Reading: reading, Cells: Cells(world.Name, (uint)quantity, standing, (reached, solver) => reached.Volume(solver.Fluid, quantity).Map(static KernelResource (grid) => grid.Cells)))).Bracket()
            .Map(grid => flow.Moment.Compose(moment => new VolumeGrid(grid.Cells(moment), grid.Reading with { time = (float)moment.TotalSeconds }))), clears);
    }

    public IO<Func<NodaTime.Duration, SeaRelief>> Sea(SolvedScene.Water water, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true) {
        IO<Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> standing = Leased(_waters, water, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from bands in frame.Sea(world.Solver.Sea).Map(static stated => stated.Bands)
                       let side = world.Solver.Foam.Capacity
                       let waves = Cells(world.Name, 0u, standing, static (reached, solver) => reached.Sea(solver.Sea).Map(static KernelResource (relief) => relief.Waves))
                       let foam = Cells(world.Name, 1u, standing, static (reached, solver) => reached.Sea(solver.Sea, Some(solver.Foam))
                           .Bind(static relief => IO.lift(relief.Foam.Map(static KernelResource (white) => white.Ages).ToFin(Fault.Of(MetalReason.Missing, typeof(OceanFoam))))))
                       select (Bands: bands, Side: side, Waves: waves, Foam: foam)).Bracket()
            .Map(sea => water.Moment.Compose(moment => new SeaRelief(sea.Waves(moment), sea.Bands) { Foam = (sea.Foam(moment), Region(sea.Bands, sea.Side, moment)) })), clears);

        unsafe effect_water_window Region(effect_water_bands bands, uint side, NodaTime.Duration time) {
            simulation_foam rings = water.Foam.Record;
            return SimulationNative.simulation_foam_window(&rings, &bands, side, time.TotalSeconds);
        }
    }

    public IO<Func<NodaTime.Duration, Camera, Option<SurroundingVolumes>, SpriteScene>> Sprites(
        SolvedScene.Flow flow, Seq<ParticleLook> looks, NodaTime.Duration now, Option<IProgress<double>> progress = default, bool clears = true, Option<Gamut> working = default) {
        IO<Standing<(Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried)>> standing = Leased(_flows, flow, Opened);
        return Roomed((from world in standing
                       from particles in IO.lift(Carried(world.Solver))
                       from frame in use(world.World.Advance(now, progress))
                       from living in frame.Living(particles)
                       from seen in ParticleView.Bound(renderer, looks, working.IfNone(Gamut.StandardRgb), flow.Box, flow.Interval)
                       select (Seen: seen, Rows: Living(world.Name, living.Particles.Count))).Bracket()
            .Map<Func<NodaTime.Duration, Camera, Option<SurroundingVolumes>, SpriteScene>>(static view => (time, camera, around) => view.Seen(new ParticleView(camera) { Volumes = around }, view.Rows(time))), clears);

        Func<NodaTime.Duration, LivingParticles> Living(UInt128 name, int count)
            => flow.Moment.Compose(moment => LivingParticles.Of<Func<LivingParticles, KernelRows>>(count, moment.TotalSeconds,
                static held => held.Particles, static held => held.Homes, static held => held.Order, static held => held.Store,
                (role, read, size, stride) => Rows(name, role, read, size, stride, moment)));

        KernelRows Rows(UInt128 name, simulation_particle_sprites_role role, Func<LivingParticles, KernelRows> read, int size, int stride, NodaTime.Duration time) {
            (UInt128 key, IO<IGpuResource> opened) = Reached(name, SimulationNative.simulation_quantity_count + (uint)role, standing, time,
                (reached, solver) => IO.lift(Carried(solver)).Bind(reached.Living).Map(KernelResource (living) => read(living)));
            return new KernelRows.Deferred(key, size, stride, opened);
        }

        static Fin<Solver<ParticleDesign>> Carried((Solver<FluidScene> Fluid, Option<Solver<ParticleDesign>> Carried) solver) => solver.Carried.ToFin(Fault.Of(MetalReason.Missing, typeof(ParticleDesign)));
    }

    private Func<NodaTime.Duration, KernelVolume> Cells<TSolver>(UInt128 name, uint number, IO<Standing<TSolver>> standing, Func<SimulationFrame, TSolver, IO<KernelResource>> read)
        => time => {
            (UInt128 key, IO<IGpuResource> opened) = Reached(name, number, standing, time, read);
            return new KernelVolume.Deferred(key, opened);
        };

    private (UInt128 Key, IO<IGpuResource> Opened) Reached<TSolver>(
        UInt128 name, uint number, IO<Standing<TSolver>> standing, NodaTime.Duration time, Func<SimulationFrame, TSolver, IO<KernelResource>> read)
        => (name ^ ((UInt128)number << 96) ^ (UInt128)time.ToInt128Nanoseconds(), Roomed((from world in standing
                                                                                          from frame in use(world.World.Advance(time))
                                                                                          from found in read(frame, world.Solver)
                                                                                          from lent in IO.lift((found switch {
                                                                                              KernelVolume.Held { Resource: TextureLease texture } => texture.Retain().Map(static IGpuResource (held) => held),
                                                                                              KernelRows.Held { Resource: BufferLease buffer } => buffer.Retain().Map(static IGpuResource (held) => held),
                                                                                              _ => Option<IGpuResource>.None,
                                                                                          }).ToFin(Fault.Of(MetalReason.Unsupported, found.GetType())))
                                                                                          select lent).Bracket()));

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

    private IO<T> Roomed<T>(IO<T> solving, bool clears = true) => solving | @catch(error => clears && error.HasReason(MetalReason.OutOfMemory), _ => IO.lift(Clear) >> solving);

    private static IO<Standing<TSolver>> Leased<TScene, TSolver>(IScopedAsyncCache<TScene, Standing<TSolver>> worlds, TScene scene, Func<TScene, IO<Standing<TSolver>>> opened) where TScene : SolvedScene {
        return use(IO.liftVAsync(environment => worlds.ScopedGetOrAddAsync(scene, missing => MadeAsync(missing, environment)))).Map(static lease => lease.Value);

        async Task<Scoped<Standing<TSolver>>> MadeAsync(TScene missing, EnvIO environment) => new(await opened(missing).RunAsync(environment).ConfigureAwait(false));
    }

    private static IScopedAsyncCache<TScene, Standing<TSolver>> Kept<TScene, TSolver>(int capacity) where TScene : SolvedScene
        => new ConcurrentLruBuilder<TScene, Standing<TSolver>>().WithCapacity(capacity).AsScopedCache().WithAtomicGetOrAdd().AsAsyncCache().Build();

    // --- [CLEANUP]

    public void Clear() {
        _flows.Clear();
        _waters.Clear();
    }

    public void Dispose() => Clear();
}
