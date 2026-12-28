using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WORLD]

public sealed unsafe class SimulationWorld : IDisposable {
    private delegate scheduling_status CreateCall(simulation_world* world, void* scene, void** made, void** error);

    private readonly SemaphoreSlim _turn = new(1);
    private readonly NativeResource _world;
    private readonly SimulationLibrary _library;
    private readonly MetalRenderer _renderer;

    public NodaTime.Duration Interval { get; }

    private SimulationWorld(MetalRenderer renderer, SimulationLibrary library, nint world, NodaTime.Duration interval) {
        (_renderer, Interval, _library) = (renderer, interval, library);
        _world = library.Held(renderer, world, static address => SimulationNative.simulation_world_destroy((simulation_world*)address));
    }

    internal static IO<SimulationWorld> Of(MetalRenderer renderer, NodaTime.Duration interval, ulong history, PipelineFiles pipelines, Seq<string> shaders)
        => (from own in use(renderer.With())
            from library in SimulationLibrary.Of(own, pipelines, shaders)
            from made in IO.lift(() => library.Native.Retained(native => SimulationLibrary.Made((world, error) => {
                simulation_clock clock = new() { frame = interval.TotalSeconds, history = history };
                return SimulationNative.simulation_world_create((simulation_library*)native, &clock, (simulation_world**)world, error);
            }, interval)))
            select new SimulationWorld(own, library, made, interval)).BracketFail();

    // --- [SOLVERS]

    public IO<Solver<FluidScene>> Fluid(SimulationDomain box, FluidResolution resolution, FluidScene scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            (simulation_domain domain, simulation_resolution cells) = (box.Record, resolution.Record);
            return SimulationNative.simulation_fluid_create(world, &domain, &cells, (simulation_fluid_scene*)stated, (simulation_fluid**)made, error);
        }, static (fluid, stated, error) => SimulationNative.simulation_fluid_edit((simulation_fluid*)fluid, (simulation_fluid_scene*)stated, error),
            static fluid => SimulationNative.simulation_fluid_destroy((simulation_fluid*)fluid), box);

    public IO<Solver<WaveScene>> Waves(SimulationDomain box, UnitsNet.Length cell, WaveScene scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_waves_create(world, &domain, (float)cell.Meters, (simulation_wave_scene*)stated, (simulation_waves**)made, error);
        }, static (waves, stated, error) => SimulationNative.simulation_waves_edit((simulation_waves*)waves, (simulation_wave_scene*)stated, error),
            static waves => SimulationNative.simulation_waves_destroy((simulation_waves*)waves));

    public IO<Solver<LiquidScene>> Liquid(SimulationDomain box, UnitsNet.Length cell, LiquidScene scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_liquid_create(world, &domain, (float)cell.Meters, (simulation_liquid_scene*)stated, (simulation_liquid**)made, error);
        }, static (liquid, stated, error) => SimulationNative.simulation_liquid_edit((simulation_liquid*)liquid, (simulation_liquid_scene*)stated, error),
            static liquid => SimulationNative.simulation_liquid_destroy((simulation_liquid*)liquid));

    public IO<Solver<ShallowWater>> Shallows(SimulationDomain box, UnitsNet.Length cell, ShallowWater scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_shallow_create(world, &domain, (float)cell.Meters, (simulation_shallow_scene*)stated, (simulation_shallow**)made, error);
        }, static (water, stated, error) => SimulationNative.simulation_shallow_edit((simulation_shallow*)water, (simulation_shallow_scene*)stated, error),
            static water => SimulationNative.simulation_shallow_destroy((simulation_shallow*)water));

    public IO<Solver<ReactionScene>> Growth(SimulationDomain box, UnitsNet.Length cell, ReactionScene scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_reaction_create(world, &domain, (float)cell.Meters, (simulation_reaction_scene*)stated, (simulation_reaction**)made, error);
        }, static (growth, stated, error) => SimulationNative.simulation_reaction_edit((simulation_reaction*)growth, (simulation_reaction_scene*)stated, error),
            static growth => SimulationNative.simulation_reaction_destroy((simulation_reaction*)growth));

    public IO<Solver<CrystalScene>> Crystals(SimulationDomain box, UnitsNet.Length cell, CrystalScene scene)
        => Made(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_crystal_create(world, &domain, (float)cell.Meters, (simulation_crystal_scene*)stated, (simulation_crystal**)made, error);
        }, static (growth, stated, error) => SimulationNative.simulation_crystal_edit((simulation_crystal*)growth, (simulation_crystal_scene*)stated, error),
            static growth => SimulationNative.simulation_crystal_destroy((simulation_crystal*)growth));

    public IO<Solver<OceanSea>> Ocean(OceanSea sea, uint side = 256u)
        => Made(sea, static (_, held) => IO.pure(new BoundScene((_, pins) => (nint)pins.Of<simulation_ocean_sea>(new[] { held.Parameters() }))),
            (world, stated, made, error) => SimulationNative.simulation_ocean_create(world, (simulation_ocean_sea*)stated, side, (simulation_ocean**)made, error),
            static (ocean, stated, error) => SimulationNative.simulation_ocean_edit((simulation_ocean*)ocean, (simulation_ocean_sea*)stated, error),
            static ocean => SimulationNative.simulation_ocean_destroy((simulation_ocean*)ocean));

    public IO<Solver<OceanFoam>> Foam(Solver<OceanSea> sea, OceanFoam foam, uint side = 512u)
        => Foaming(sea, foam, side, static water => new() { ocean = (simulation_ocean*)water });

    public IO<Solver<OceanFoam>> Foam(Solver<ShallowWater> water, OceanFoam foam, uint side = 512u)
        => Foaming(water, foam, side, static source => new() { shallow = (simulation_shallow*)source });

    public IO<Solver<OceanFoam>> Foam(Solver<LiquidScene> liquid, OceanFoam foam, uint side = 512u)
        => Foaming(liquid, foam, side, static source => new() { liquid = (simulation_liquid*)source });

    private IO<Solver<OceanFoam>> Foaming<T>(Solver<T> water, OceanFoam foam, uint side, Func<nint, simulation_foam_scene> surface)
        => Made(foam, (_, held) => IO.pure(new BoundScene((source, pins) => (nint)pins.Of<simulation_foam_scene>(new[] { surface(source) with { foam = held.Record } })) { Followed = water.Read }), (world, stated, made, error) => SimulationNative.simulation_foams_create(world, (simulation_foam_scene*)stated, side, (simulation_foams**)made, error),
            static (foams, stated, error) => SimulationNative.simulation_foams_edit((simulation_foams*)foams, (simulation_foam_scene*)stated, error),
            static foams => SimulationNative.simulation_foams_destroy((simulation_foams*)foams), capacity: side);

    public IO<Solver<ParticleDesign>> Particles(SimulationDomain box, uint capacity, ParticleDesign design) => Particles(box, capacity, design, None);

    public IO<Solver<ParticleDesign>> Particles(Solver<FluidScene> air, uint capacity, ParticleDesign design) => Particles(air.Domain, capacity, design, Some(air));

    private IO<Solver<ParticleDesign>> Particles(SimulationDomain box, uint capacity, ParticleDesign design, Option<Solver<FluidScene>> air)
        => Made(design, (renderer, held) => held.Bound(renderer).Map(bound => air.Fold(bound, static (scene, fluid) => scene with { Followed = fluid.Read })), (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return SimulationNative.simulation_particles_create(world, &domain, capacity, (simulation_particle_design*)stated, (simulation_particles**)made, error);
        }, static (particles, stated, error) => SimulationNative.simulation_particles_edit((simulation_particles*)particles, (simulation_particle_design*)stated, error),
            static particles => SimulationNative.simulation_particles_destroy((simulation_particles*)particles), box, capacity);

    private IO<Solver<TScene>> Made<TScene>(
        TScene scene, Func<MetalRenderer, TScene, IO<BoundScene>> bind, CreateCall create, SimulationLibrary.EditCall edit, Action<nint> destroy, SimulationDomain? box = null, uint capacity = 0u)
        => (from renderer in use(_renderer.With())
            from bound in bind(renderer, scene)
            from made in IO.lift(() => _world.Retained(world => bound.Taken(stated => SimulationLibrary.Made((state, error) => create((simulation_world*)world, (void*)stated, state, error), typeof(TScene)))))
            select new Solver<TScene>(renderer, _library.Held(renderer, made, destroy), bind, edit) { Domain = box ?? new SimulationDomain(default), Capacity = capacity }).BracketFail();

    // --- [TIME]

    public NodaTime.Duration Earliest => _world.Retained(static world => NodaTime.Duration.FromSeconds(SimulationNative.simulation_world_earliest_read((simulation_world*)world)));

    public Option<SimulationFrame> Latest => _world.Retained(Reached);

    public IO<SimulationFrame> Open(Solver<FluidScene> flow, string path)
        => IO.lift(() => flow.Read(solver => SimulationLibrary.Made((frame, error) => {
            using PinnedMemory pins = new();
            return SimulationNative.simulation_fluid_open((simulation_fluid*)solver, pins.Text(path), (simulation_frame**)frame, error);
        }, path).Map(frame => new SimulationFrame(_library, frame, Interval))));

    public IO<SimulationFrame> Advance(NodaTime.Duration time, Option<IProgress<double>> progress = default)
        => (from turn in use(IO.liftAsync(environment => _turn.WaitAsync(environment.Token).ToUnit()), _ => _turn.Release())
            from outcome in IO.liftAsync(environment => Task.Run(() => NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => _world.Retained(world =>
                SimulationLibrary.Called(error => SimulationNative.simulation_world_advance((simulation_world*)world, time.TotalSeconds, _library.Pace, cancelled, share, error), time)
                    .Bind(_ => Reached(world).ToFin(Fault.Of(MetalReason.Missing, time)))), environment.Token), CancellationToken.None))
            from frame in IO.lift(outcome)
            select frame).Bracket();

    private Option<SimulationFrame> Reached(nint world)
        => (nint)SimulationNative.simulation_world_frame_read((simulation_world*)world) switch {
            0 => None,
            var frame => new SimulationFrame(_library, frame, Interval),
        };

    // --- [USAGE]

    public (NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes) Usage {
        get {
            scheduling_usage usage = _library.Native.Retained(static library => SimulationNative.simulation_library_usage_read((simulation_library*)library));
            return (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak);
        }
    }

    public void Dispose() => _world.Dispose();
}

// --- [SOLVERS]

public sealed unsafe class Solver<TScene> : IDisposable {
    private readonly Lock _gate = new();
    private readonly NativeResource _state;
    private readonly Func<MetalRenderer, TScene, IO<BoundScene>> _bind;
    private readonly SimulationLibrary.EditCall _edit;

    internal MetalRenderer Renderer { get; }

    internal SimulationDomain Domain { get; init; } = new(default);

    internal uint Capacity { get; init; }

    internal Solver(MetalRenderer renderer, NativeResource state, Func<MetalRenderer, TScene, IO<BoundScene>> bind, SimulationLibrary.EditCall edit)
        => (Renderer, _state, _bind, _edit) = (renderer, state, bind, edit);

    public IO<Unit> Edit(TScene scene)
        => _bind(Renderer, scene).Bind(bound => IO.lift(() => Read(state => bound.Taken(stated => SimulationLibrary.Called(error => _edit((void*)state, (void*)stated, error), typeof(TScene)).Map(static _ => (nint)0)))
            .Map(static _ => unit)));

    internal TResult Read<TResult>(Func<nint, TResult> read)
        => _state.Retained(state => {
            lock (_gate)
                return read(state);
        });

    public void Dispose() => _state.Dispose();
}

internal sealed record BoundScene(Func<nint, PinnedMemory, nint> Stated) {
    internal Func<Func<nint, Fin<nint>>, Fin<nint>> Followed { get; init; } = static take => take(0);

    internal Fin<nint> Taken(Func<nint, Fin<nint>> take)
        => Followed(other => {
            using PinnedMemory pins = new();
            Fin<nint> taken = take(Stated(other, pins));
            GC.KeepAlive(this);
            return taken;
        });
}

// --- [PLAYBACK]

public sealed record FluidPlayback(Seq<(NodaTime.Duration Shot, NodaTime.Duration Run)> Keys, bool Loop = false) {
    internal unsafe simulation_play Record(PinnedMemory pins)
        => new() {
            keys = new() {
                first = pins.Of<simulation_play_key>(Keys.Map(static key => new simulation_play_key { shot = key.Shot.TotalSeconds, run = key.Run.TotalSeconds }).ToArray()),
                count = (uint)Keys.Count,
            },
            loop = Loop ? 1u : 0u,
        };

    public unsafe (NodaTime.Duration Time, double Rate) At(NodaTime.Duration shot) {
        using PinnedMemory pins = new();
        simulation_play play = Record(pins);
        simulation_play_time value = SimulationNative.simulation_play_at(&play, shot.TotalSeconds);
        return (NodaTime.Duration.FromSeconds(value.time), value.rate);
    }
}

// --- [FRAMES]

internal sealed record LivingParticles(KernelRows Particles, KernelRows Homes, KernelRows Order, KernelRows Store, KernelRows Count, double Time);

public sealed unsafe class SimulationFrame : IDisposable {
    private delegate scheduling_status ReadCall<TRecord>(void* solver, simulation_frame* frame, TRecord* found, void** error) where TRecord : unmanaged;

    private readonly NativeResource _frame;
    private readonly SimulationLibrary _library;
    private readonly NodaTime.Duration _interval;

    internal SimulationFrame(SimulationLibrary library, nint frame, NodaTime.Duration interval) {
        _frame = new(frame, static address => SimulationNative.simulation_frame_destroy((simulation_frame*)address), library.Native);
        (_interval, _library) = (interval, library);
    }

    public NodaTime.Duration Time => _frame.Retained(static frame => NodaTime.Duration.FromSeconds(SimulationNative.simulation_frame_time_read((simulation_frame*)frame)));

    public IO<SimulationFrame> Play(Solver<FluidScene> flow, SimulationFrame later, NodaTime.Duration shot, FluidPlayback playback)
        => IO.lift(() => flow.Read(solver => _frame.Retained(before => later._frame.Retained(after => SimulationLibrary.Made((made, error) => {
            using PinnedMemory pins = new();
            simulation_play play = playback.Record(pins);
            return SimulationNative.simulation_fluid_play((simulation_fluid*)solver, (simulation_frame*)before, (simulation_frame*)after, &play, shot.TotalSeconds, (simulation_frame**)made, error);
        }, shot).Map(frame => new SimulationFrame(_library, frame, _interval))))));

    public IO<Unit> Keep(Solver<FluidScene> flow, string path)
        => IO.lift(() => flow.Read(solver => _frame.Retained(frame => SimulationLibrary.Called(error => {
            using PinnedMemory pins = new();
            return SimulationNative.simulation_fluid_keep((simulation_fluid*)solver, (simulation_frame*)frame, pins.Text(path), error);
        }, path))));

    // --- [VOLUMES]

    public IO<VolumeGrid> Volume(Solver<FluidScene> flow, FluidQuantity quantity)
        => Grid(flow, quantity, (solver, frame, grid, error) => SimulationNative.simulation_fluid_field_read((simulation_fluid*)solver, frame, quantity, grid, error));

    public IO<VolumeGrid> Volume(Solver<WaveScene> waves, WaveQuantity quantity)
        => Grid(waves, quantity, (solver, frame, grid, error) => SimulationNative.simulation_waves_field_read((simulation_waves*)solver, frame, quantity, grid, error));

    public IO<VolumeGrid> Volume(Solver<LiquidScene> liquid, LiquidQuantity quantity)
        => Grid(liquid, quantity, (solver, frame, grid, error) => SimulationNative.simulation_liquid_field_read((simulation_liquid*)solver, frame, quantity, grid, error));

    public IO<VolumeGrid> Volume(Solver<ShallowWater> water, ShallowQuantity quantity)
        => Grid(water, quantity, (solver, frame, grid, error) => SimulationNative.simulation_shallow_field_read((simulation_shallow*)solver, frame, quantity, grid, error));

    public IO<VolumeGrid> Volume(Solver<ReactionScene> growth, ReactionQuantity quantity)
        => Grid(growth, quantity, (solver, frame, grid, error) => SimulationNative.simulation_reaction_field_read((simulation_reaction*)solver, frame, quantity, grid, error));

    public IO<VolumeGrid> Volume(Solver<CrystalScene> growth, ReactionQuantity quantity)
        => Grid(growth, quantity, (solver, frame, grid, error) => SimulationNative.simulation_crystal_field_read((simulation_crystal*)solver, frame, quantity, grid, error));

    private IO<VolumeGrid> Grid<TScene>(Solver<TScene> solver, object quantity, ReadCall<field_picture> call)
        => Of(solver, quantity, call, held => Lent(held.picture.texture, quantity).Map(cells => new VolumeGrid(cells, held)));

    // --- [PICTURES]

    public IO<(Picture Vectors, shading_motion_field Field)> Motion(Solver<FluidScene> flow)
        => Of<FluidScene, (shading_motion_field Field, nint Vectors), (Picture Vectors, shading_motion_field Field)>(flow, FluidQuantity.Motion,
            static (solver, frame, found, error) => SimulationNative.simulation_fluid_motion_read((simulation_fluid*)solver, frame, &found->Field, (void**)&found->Vectors, error),
            static held => Held<IMTLTexture>(held.Vectors, FluidQuantity.Motion).Map(texture => (Vectors: Picture.Of(TextureLease.Lent(texture), new PixelContent.Values()), held.Field)));

    public IO<SeaRelief> Sea(Solver<OceanSea> sea, Option<Solver<OceanFoam>> foam = default, Option<(VolumeGrid Heights, UnitsNet.Length Highest)> ripples = default)
        => from waves in Of<OceanSea, simulation_ocean_planes, SeaRelief>(sea, typeof(OceanSea),
               static (solver, frame, found, error) => SimulationNative.simulation_ocean_planes_read((simulation_ocean*)solver, frame, found, error),
               static held => (Lent(held.waves, typeof(OceanSea)), Lent(held.motion, typeof(OceanSea))).Apply((relief, motion) => new SeaRelief(relief, held.bands) { Motion = Some(motion) }).As())
           from white in foam.Traverse(solver => Of<OceanFoam, simulation_foam_planes, (KernelVolume Ages, effect_water_window Region)>(solver, typeof(OceanFoam),
               static (foams, frame, found, error) => SimulationNative.simulation_foams_planes_read((simulation_foams*)foams, frame, found, error),
               static held => Lent(held.age, typeof(OceanFoam)).Map(ages => (Ages: ages, Region: held.window)))).As()
           select waves with { Foam = white, Ripples = ripples };

    public IO<(KernelVolume Surface, KernelVolume Emission, Option<KernelVolume> Contacts, Option<KernelRows> Particles)> WhiteWater(Solver<OceanFoam> foam)
        => Of<OceanFoam, simulation_foam_planes, (KernelVolume Surface, KernelVolume Emission, Option<KernelVolume> Contacts, Option<KernelRows> Particles)>(foam, typeof(simulation_foam_planes),
            static (solver, frame, found, error) => SimulationNative.simulation_foams_planes_read((simulation_foams*)solver, frame, found, error),
            static held => from flow in Lent(held.current, typeof(OceanFoam))
                           from emission in Lent(held.release, typeof(OceanFoam))
                           from contacts in held.contacts is null ? Option<KernelVolume>.None : Lent(held.contacts, typeof(OceanFoam)).Map(static given => Some(given))
                           from particles in held.particles is null ? Option<KernelRows>.None : Held<IMTLBuffer>((nint)held.particles, typeof(OceanFoam)).Map(static buffer =>
                               Some<KernelRows>(new KernelRows.Held(BufferLease.Lent(buffer), (int)(buffer.Length / (nuint)sizeof(simulation_particle)), sizeof(simulation_particle))))
                           select (flow, emission, contacts, particles));

    // --- [PARTICLES]

    public IO<(KernelRows Particles, KernelRows Homes, KernelRows Order, KernelRows Count)> Particles(Solver<ParticleDesign> particles)
        => Living(particles).Map(static held => (held.Particles, held.Homes, held.Order, held.Count));

    public IO<SpriteScene> Sprites(Solver<ParticleDesign> particles, ParticleView view) => Living(particles).Bind(living => view.Seen(particles, living, _interval));

    internal IO<LivingParticles> Living(Solver<ParticleDesign> particles) {
        int capacity = (int)particles.Capacity;
        return Of<ParticleDesign, simulation_particle_buffers, LivingParticles>(particles, typeof(ParticleDesign),
            static (solver, frame, found, error) => SimulationNative.simulation_particles_buffers_read((simulation_particles*)solver, frame, found, error),
            held => (Buffer(held.particles), Buffer(held.homes), Buffer(held.order), Buffer(held.store)).Apply((all, homes, order, store) => new LivingParticles(
                Rows<simulation_particle>(all, capacity), Rows<simulation_particle_home>(homes, capacity), Rows<uint>(order, capacity), Rows<simulation_particle_store>(store, 1), Rows<uint>(store, 1), held.time)).As());

        static Fin<IMTLBuffer> Buffer(void* held) => Held<IMTLBuffer>((nint)held, typeof(ParticleDesign));

        static KernelRows Rows<T>(IMTLBuffer buffer, int count) where T : unmanaged => new KernelRows.Held(BufferLease.Lent(buffer), count, sizeof(T));
    }

    // --- [READS]

    private IO<T> Of<TScene, TRecord, T>(Solver<TScene> solver, object subject, ReadCall<TRecord> call, Func<TRecord, Fin<T>> read) where TRecord : unmanaged
        => IO.lift(() => _frame.Retained(frame => solver.Read(state => {
            TRecord found = default;
            TRecord* held = &found;
            return SimulationLibrary.Called(error => call((void*)state, (simulation_frame*)frame, held, error), subject).Bind(_ => read(*held));
        })));

    private static Fin<KernelVolume> Lent(void* texture, object subject) => Held<IMTLTexture>((nint)texture, subject).Map(static held => (KernelVolume)new KernelVolume.Held(TextureLease.Lent(held)));

    private static Fin<T> Held<T>(nint address, object subject) where T : class, INativeObject
        => Optional(Runtime.GetINativeObject<T>(address, owns: false)).ToFin(Fault.Of(MetalReason.Missing, subject));

    public void Dispose() => _frame.Dispose();
}

// --- [LIBRARY]

internal sealed unsafe class SimulationLibrary : IDisposable {
    internal delegate scheduling_status LibraryCall(void** error);

    internal delegate scheduling_status MakeCall(void** made, void** error);

    internal delegate scheduling_status EditCall(void* solver, void* scene, void** error);

    internal NativeResource Native { get; }

    internal static string ShaderResource { get; } = typeof(SimulationLibrary).Namespace!;

    internal scheduling_pace Pace { get; }

    private SimulationLibrary(simulation_library* library, scheduling_pace pace) {
        Native = new((nint)library, static address => SimulationNative.simulation_library_destroy((simulation_library*)address));
        Pace = pace;
    }

    // --- [OPENING]

    internal NativeResource Held(MetalRenderer renderer, nint made, Action<nint> destroy)
        => new(made, address => {
            destroy(address);
            renderer.Dispose();
        }, Native);

    internal static IO<SimulationLibrary> Of(MetalRenderer renderer, PipelineFiles pipelines, Seq<string> shaders)
        => IO.lift(() => renderer.Opened((renderer.Pace, pipelines, shaders), queue => Try.lift(() => Opened(queue, renderer, pipelines, shaders)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(SimulationNative), inner: error) : error)));

    private static Fin<SimulationLibrary> Opened(IMTL4CommandQueue queue, MetalRenderer renderer, PipelineFiles pipelines, Seq<string> shaders) {
        using UnmanagedMemoryStream own = NativeCall.Shaders(typeof(SimulationLibrary).Assembly, ShaderResource);
        using PinnedMemory pins = new();
        scheduling_shaders[] sources = [new() { bytes = own.PositionPointer, size = (nuint)own.Length }, .. shaders.Map(path => new scheduling_shaders { path = pins.Text(path) })];
        scheduling_shaders* first = pins.Of<scheduling_shaders>(sources);
        (nint function, nint context) = renderer.Textures.NativeRoom;
        scheduling_opening opening = new() {
            archives = Named(pipelines.Folder), shipped = Named(pipelines.Shipped), script = Named(pipelines.Script),
            memory = new scheduling_memory { room = (delegate* unmanaged[Cdecl]<void*, ulong, ulong>)function, context = (void*)context },
        };
        scheduling_opening* stated = &opening;
        return SimulationNative.simulation_interface_verify(SimulationNative.InterfaceDigest).Answered(error: null, typeof(SimulationNative))
            .Bind(_ => Made((library, error) => SimulationNative.simulation_library_open(Pointer(queue), first, (nuint)sources.Length, stated, (simulation_library**)library, error), renderer.Device.Name))
            .Map(library => new SimulationLibrary((simulation_library*)library, renderer.Pace.Parameters));

        sbyte* Named(Option<string> path) => (sbyte*)path.Map(held => (nint)pins.Text(held)).IfNone(0);
    }

    // --- [CALLS]

    internal static Fin<Unit> Called(LibraryCall call, object subject) {
        void* error = null;
        scheduling_status status = call(&error);
        GC.KeepAlive(call);
        return status.Answered(error, subject);
    }

    internal static Fin<nint> Made(MakeCall make, object subject) {
        void* state = null;
        void** made = &state;
        return Called(error => make(made, error), subject).Map(_ => (nint)(*made));
    }

    internal static void* Pointer(INativeObject held) => (void*)(nint)held.Handle;

    internal static void* Pointer<T>(Option<T> held) where T : INativeObject => (void*)held.Map(static value => (nint)value.Handle).IfNone(0);

    public void Dispose() => Native.Dispose();
}
