using System.ComponentModel;
using System.Runtime.InteropServices;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Imaging;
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
    public sealed record Flow(SimulationDomain Box, FluidResolution Resolution, FluidScene Scene, NodaTime.Duration Interval) : SolvedScene(Interval);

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

    private readonly IScopedAsyncCache<SolvedScene.Flow, Standing<Solver<FluidScene>>> _flows = Kept<SolvedScene.Flow, Solver<FluidScene>>(capacity);
    private readonly IScopedAsyncCache<SolvedScene.Water, Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> _waters = Kept<SolvedScene.Water, (Solver<OceanSea>, Solver<OceanFoam>)>(capacity);

    // --- [MOMENTS]

    [Description("A quantity of a flow at every moment, for the pictures of a shot. One moment is solved before this answers and tells how the cells are read. "
        + "Any other is solved as a picture that reads it is drawn and held until its commands end, so pictures drawn one after another hold one moment each")]
    public IO<Func<NodaTime.Duration, VolumeGrid>> Volume(SolvedScene.Flow flow, FluidQuantity quantity, NodaTime.Duration now, Option<IProgress<double>> progress = default) {
        IO<Standing<Solver<FluidScene>>> standing = Leased(_flows, flow, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from stated in frame.Volume(world.Solver, quantity)
                       let cells = Deferred(flow, world.Name, (uint)quantity, standing, (reached, solver) => reached.Volume(solver, quantity).Map(static grid => grid.Cells))
                       select new Func<NodaTime.Duration, VolumeGrid>(time => new VolumeGrid(cells(time), stated.Reading with {
                           picture = new field_picture_slot { form = field_picture_form.volume },
                           time = (float)flow.Moment(time).TotalSeconds,
                       }))).Bracket());
    }

    [Description("A sea at every moment in the same way, with the foam on it")]
    public IO<Func<NodaTime.Duration, SeaRelief>> Sea(SolvedScene.Water water, NodaTime.Duration now, Option<IProgress<double>> progress = default) {
        IO<Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> standing = Leased(_waters, water, Opened);
        return Roomed((from world in standing
                       from frame in use(world.World.Advance(now, progress))
                       from stated in frame.Sea(world.Solver.Sea)
                       let side = world.Solver.Foam.Capacity
                       let waves = Deferred(water, world.Name, 0u, standing, static (reached, solver) => reached.Sea(solver.Sea).Map(static relief => relief.Waves))
                       let foam = Deferred(water, world.Name, 1u, standing, static (reached, solver) => reached.Sea(solver.Sea, Some(solver.Foam))
                           .Bind(static relief => IO.lift(relief.Foam.Map(static white => white.Ages).ToFin(Fault.Of(MetalReason.Missing, typeof(OceanFoam))))))
                       select new Func<NodaTime.Duration, SeaRelief>(time => new SeaRelief(waves(time), stated.Bands) { Foam = (foam(time), Region(stated.Bands, side, time)) })).Bracket());

        unsafe effect_water_window Region(effect_water_bands bands, uint side, NodaTime.Duration time) {
            simulation_foam rings = water.Foam.Record;
            return NativeMethods.simulation_foam_window(&rings, &bands, side, water.Moment(time).TotalSeconds);
        }
    }

    [Description("What is read of a world at every moment. The number tells one thing read of it from another")]
    private Func<NodaTime.Duration, KernelVolume> Deferred<TSolver>(SolvedScene scene, UInt128 name, uint number, IO<Standing<TSolver>> standing, Func<SimulationFrame, TSolver, IO<KernelVolume>> read)
        => time => new KernelVolume.Deferred(name ^ ((UInt128)number << 96) ^ (UInt128)scene.Moment(time).ToInt128Nanoseconds(), Roomed(standing.Bind(world =>
            (from frame in use(world.World.Advance(scene.Moment(time)))
             from cells in read(frame, world.Solver)
             from lent in IO.lift(cells is KernelVolume.Held { Resource: TextureLease { Texture: var texture } }
                 ? Fin.Succ<IGpuResource>(TextureLease.Lent(texture, owner: frame)) : Fault.Of(MetalReason.Unsupported, cells.GetType()))
             select lent).BracketFail()).Bracket()));

    // --- [WORLDS]

    private IO<Standing<Solver<FluidScene>>> Opened(SolvedScene.Flow flow)
        => (from world in use(renderer.World(flow.Interval, history))
            from fluid in use(world.Fluid(flow.Box, flow.Resolution, flow.Scene))
            select new Standing<Solver<FluidScene>>(world, fluid, [fluid, world])).BracketFail();

    private IO<Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>> Opened(SolvedScene.Water water)
        => (from world in use(renderer.World(water.Interval, history))
            from sea in use(world.Ocean(water.Sea))
            from foam in use(world.Foam(sea, water.Foam))
            select new Standing<(Solver<OceanSea> Sea, Solver<OceanFoam> Foam)>(world, (sea, foam), [foam, sea, world])).BracketFail();

    [Description("Once more with the room of every world no picture reads now, where a Mac has none left")]
    private IO<T> Roomed<T>(IO<T> solving) => solving | @catch(MetalReason.OutOfMemory.IsCauseOf, _ => IO.lift(Clear) >> solving);

    private static IO<Standing<TSolver>> Leased<TScene, TSolver>(IScopedAsyncCache<TScene, Standing<TSolver>> worlds, TScene scene, Func<TScene, IO<Standing<TSolver>>> opened) where TScene : SolvedScene {
        return use(IO.liftVAsync(_ => worlds.ScopedGetOrAddAsync(scene, MadeAsync))).Map(static lease => lease.Value);

        async Task<Scoped<Standing<TSolver>>> MadeAsync(TScene missing) => new(await opened(missing).RunAsync().ConfigureAwait(false));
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
