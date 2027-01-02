using BitFaster.Caching;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class SimulationWorld : IDisposable {
    private delegate scheduling_status CreateCall<TRecord, TState>(simulation_world* world, TRecord* scene, TState** made, void** error) where TRecord : unmanaged where TState : unmanaged;

    private readonly Scoped<SemaphoreSlim> _turn = new(new SemaphoreSlim(1, 1));
    private readonly NativeResource _world;
    private readonly SimulationLibrary _library;
    private readonly MetalRenderer _renderer;

    public NodaTime.Duration Interval { get; }

    private SimulationWorld(MetalRenderer renderer, SimulationLibrary library, nint world, NodaTime.Duration interval) {
        (_renderer, Interval, _library) = (renderer, interval, library);
        _world = library.Held(renderer, world, static address => SimulationNative.simulation_world_destroy((simulation_world*)address));
    }

    public NodaTime.Duration Earliest => _world.Retained(static world => NodaTime.Duration.FromSeconds(SimulationNative.simulation_world_earliest_read((simulation_world*)world)));
    public Option<SimulationFrame> Latest => _world.Retained(Reached);

    public (NodaTime.Duration Longest, NodaTime.Duration Total, ulong PeakBytes) Usage {
        get {
            scheduling_usage usage = _library.Native.Retained(static library => SimulationNative.simulation_library_usage_read((simulation_library*)library));
            return (NodaTime.Duration.FromSeconds(usage.longest), NodaTime.Duration.FromSeconds(usage.seconds), usage.peak);
        }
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
        => Made<FluidScene, simulation_fluid_scene, simulation_fluid>(scene, static (renderer, held) => held.Bound(renderer), (world, stated, made, error) => {
            (simulation_domain domain, simulation_resolution cells) = (box.Record, resolution.Record);
            return SimulationNative.simulation_fluid_create(world, &domain, &cells, stated, made, error);
        }, &SimulationNative.simulation_fluid_edit, &SimulationNative.simulation_fluid_destroy, box);

    public IO<Solver<WaveScene>> Waves(SimulationDomain box, UnitsNet.Length cell, WaveScene scene)
        => Grid<WaveScene, simulation_wave_scene, simulation_waves>(box, cell, scene, static (renderer, held) => held.Bound(renderer),
            &SimulationNative.simulation_waves_create, &SimulationNative.simulation_waves_edit, &SimulationNative.simulation_waves_destroy);

    public IO<Solver<LiquidScene>> Liquid(SimulationDomain box, UnitsNet.Length cell, LiquidScene scene)
        => Grid<LiquidScene, simulation_liquid_scene, simulation_liquid>(box, cell, scene, static (renderer, held) => held.Bound(renderer),
            &SimulationNative.simulation_liquid_create, &SimulationNative.simulation_liquid_edit, &SimulationNative.simulation_liquid_destroy);

    public IO<Solver<ShallowWater>> Shallows(SimulationDomain box, UnitsNet.Length cell, ShallowWater scene)
        => Grid<ShallowWater, simulation_shallow_scene, simulation_shallow>(box, cell, scene, static (renderer, held) => held.Bound(renderer),
            &SimulationNative.simulation_shallow_create, &SimulationNative.simulation_shallow_edit, &SimulationNative.simulation_shallow_destroy);

    public IO<Solver<ReactionScene>> Growth(SimulationDomain box, UnitsNet.Length cell, ReactionScene scene)
        => Grid<ReactionScene, simulation_reaction_scene, simulation_reaction>(box, cell, scene, static (renderer, held) => held.Bound(renderer),
            &SimulationNative.simulation_reaction_create, &SimulationNative.simulation_reaction_edit, &SimulationNative.simulation_reaction_destroy);

    public IO<Solver<CrystalScene>> Crystals(SimulationDomain box, UnitsNet.Length cell, CrystalScene scene)
        => Grid<CrystalScene, simulation_crystal_scene, simulation_crystal>(box, cell, scene, static (renderer, held) => held.Bound(renderer),
            &SimulationNative.simulation_crystal_create, &SimulationNative.simulation_crystal_edit, &SimulationNative.simulation_crystal_destroy);

    private IO<Solver<TScene>> Grid<TScene, TRecord, TState>(
        SimulationDomain box, UnitsNet.Length cell, TScene scene, Func<MetalRenderer, TScene, IO<BoundScene<TRecord>>> bind,
        delegate*<simulation_world*, simulation_domain*, float, TRecord*, TState**, void**, scheduling_status> create,
        delegate*<TState*, TRecord*, void**, scheduling_status> edit, delegate*<TState*, void> destroy) where TRecord : unmanaged where TState : unmanaged
        => Made(scene, bind, (world, stated, made, error) => {
            simulation_domain domain = box.Record;
            return create(world, &domain, (float)cell.Meters, stated, made, error);
        }, edit, destroy);

    public IO<Solver<OceanSea>> Ocean(OceanSea sea, uint side = 256u)
        => Made<OceanSea, simulation_ocean_sea, simulation_ocean>(sea, static (_, held) => IO.pure(new BoundScene<simulation_ocean_sea>((_, _) => held.Parameters())),
            (world, stated, made, error) => SimulationNative.simulation_ocean_create(world, stated, side, made, error),
            &SimulationNative.simulation_ocean_edit, &SimulationNative.simulation_ocean_destroy);

    public IO<Solver<OceanFoam>> Foam(Solver<OceanSea> sea, OceanFoam foam, uint side = 512u)
        => Foaming(sea, foam, side, static water => new() { ocean = (simulation_ocean*)water });

    public IO<Solver<OceanFoam>> Foam(Solver<ShallowWater> water, OceanFoam foam, uint side = 512u)
        => Foaming(water, foam, side, static source => new() { shallow = (simulation_shallow*)source });

    public IO<Solver<OceanFoam>> Foam(Solver<LiquidScene> liquid, OceanFoam foam, uint side = 512u)
        => Foaming(liquid, foam, side, static source => new() { liquid = (simulation_liquid*)source });

    private IO<Solver<OceanFoam>> Foaming<T>(Solver<T> water, OceanFoam foam, uint side, Func<nint, simulation_foam_scene> surface)
        => Made<OceanFoam, simulation_foam_scene, simulation_foams>(foam, (_, held) => IO.pure(new BoundScene<simulation_foam_scene>((source, _) => surface(source) with { foam = held.Record }) { Followed = water.Read }),
            (world, stated, made, error) => SimulationNative.simulation_foams_create(world, stated, side, made, error),
            &SimulationNative.simulation_foams_edit, &SimulationNative.simulation_foams_destroy, capacity: side);

    public IO<Solver<ParticleDesign>> Particles(SimulationDomain box, uint capacity, ParticleDesign design) => Particles(box, capacity, design, None);
    public IO<Solver<ParticleDesign>> Particles(Solver<FluidScene> air, uint capacity, ParticleDesign design) => Particles(air.Domain, capacity, design, Some(air));

    private IO<Solver<ParticleDesign>> Particles(SimulationDomain box, uint capacity, ParticleDesign design, Option<Solver<FluidScene>> air)
        => Made<ParticleDesign, simulation_particle_design, simulation_particles>(design, (renderer, held) => held.Bound(renderer).Map(bound => air.Fold(bound, static (scene, fluid) => scene with { Followed = fluid.Read })),
            (world, stated, made, error) => {
                simulation_domain domain = box.Record;
                return SimulationNative.simulation_particles_create(world, &domain, capacity, stated, made, error);
            }, &SimulationNative.simulation_particles_edit, &SimulationNative.simulation_particles_destroy, box, capacity);

    private IO<Solver<TScene>> Made<TScene, TRecord, TState>(
        TScene scene, Func<MetalRenderer, TScene, IO<BoundScene<TRecord>>> bind, CreateCall<TRecord, TState> create,
        delegate*<TState*, TRecord*, void**, scheduling_status> edit, delegate*<TState*, void> destroy, SimulationDomain? box = null, uint capacity = 0u)
        where TRecord : unmanaged where TState : unmanaged
        => (from renderer in use(_renderer.With())
            from made in bind(renderer, scene).Bind(bound => IO.lift(() => _world.Retained(world => SimulationLibrary.Made(
                (state, error) => bound.Taken(stated => create((simulation_world*)world, stated, (TState**)state, error)), typeof(TScene))))).Bracket()
            select Solver<TScene>.Of(renderer, _library, made, bind, edit, destroy, box, capacity)).BracketFail();

    // --- [TIME]

    public IO<SimulationFrame> Open(Solver<FluidScene> flow, string path)
        => IO.lift(() => flow.Read(solver => SimulationLibrary.Made((frame, error) => {
            using PinnedMemory pins = new();
            return SimulationNative.simulation_fluid_open((simulation_fluid*)solver, pins.Text(path), (simulation_frame**)frame, error);
        }, path).Map(frame => new SimulationFrame(_library, frame, Interval))));

    public IO<SimulationFrame> Advance(NodaTime.Duration time, Option<IProgress<double>> progress = default)
        => use(_turn.CreateLifetime).Bind(turn => IO.liftAsync(environment => turn.Value.WaitAsync(environment.Token).ToUnit()).Using(
            _ => IO.liftAsync(environment => Task.Run(() => Advanced(time, progress, environment.Token), CancellationToken.None)).Bind(static outcome => IO.lift(outcome)),
            _ => IO.lift(() => ignore(turn.Value.Release())))).Bracket();

    private Fin<SimulationFrame> Advanced(NodaTime.Duration time, Option<IProgress<double>> progress, CancellationToken token)
        => NativeCall.Watched(progress.ValueUnsafe(), (cancelled, share) => _world.Retained(world =>
            SimulationLibrary.Called(error => SimulationNative.simulation_world_advance((simulation_world*)world, time.TotalSeconds, _library.Pace, cancelled, share, error), time)
                .Bind(_ => Reached(world).ToFin(Fault.Of(MetalReason.Missing, time)))), token);

    private Option<SimulationFrame> Reached(nint world)
        => (nint)SimulationNative.simulation_world_frame_read((simulation_world*)world) switch {
            0 => None,
            var frame => new SimulationFrame(_library, frame, Interval),
        };

    // --- [CLEANUP]

    public void Dispose() => ignore(CommandResources.Released([_turn, _world]));
}

public sealed class Solver<TScene> : IDisposable {
    private readonly Lock _gate = new();
    private readonly NativeResource _state;
    private readonly Func<Solver<TScene>, TScene, IO<Unit>> _edit;

    internal MetalRenderer Renderer { get; }
    internal SimulationDomain Domain { get; }
    internal uint Capacity { get; }

    private Solver(MetalRenderer renderer, SimulationLibrary library, nint made, Action<nint> destroy, Func<Solver<TScene>, TScene, IO<Unit>> edit, SimulationDomain domain, uint capacity) {
        (Renderer, _edit, Domain, Capacity) = (renderer, edit, domain, capacity);
        _state = library.Held(renderer, made, destroy);
    }

    internal static unsafe Solver<TScene> Of<TRecord, TState>(
        MetalRenderer renderer, SimulationLibrary library, nint made, Func<MetalRenderer, TScene, IO<BoundScene<TRecord>>> bind,
        delegate*<TState*, TRecord*, void**, scheduling_status> edit, delegate*<TState*, void> destroy, SimulationDomain? box, uint capacity)
        where TRecord : unmanaged where TState : unmanaged
        => new(renderer, library, made, address => destroy((TState*)address),
            (solver, scene) => bind(solver.Renderer, scene).Bind(bound => IO.lift(() => solver.Read(state => SimulationLibrary.Called(
                error => bound.Taken(stated => edit((TState*)state, stated, error)), typeof(TScene))))).Bracket(),
            box ?? new SimulationDomain(default), capacity);

    public IO<Unit> Edit(TScene scene) => _edit(this, scene);

    internal TResult Read<TResult>(Func<nint, TResult> read)
        => _state.Retained(state => {
            lock (_gate)
                return read(state);
        });

    public void Dispose() => _state.Dispose();
}

internal sealed unsafe record BoundScene<T>(Func<nint, PinnedMemory, T> Stated) where T : unmanaged {
    internal delegate scheduling_status Take(T* scene);

    internal Func<Func<nint, scheduling_status>, scheduling_status> Followed { get; init; } = static take => take(0);

    internal scheduling_status Taken(Take take)
        => Followed(other => {
            using PinnedMemory pins = new();
            T scene = Stated(other, pins);
            scheduling_status status = take(&scene);
            GC.KeepAlive(this);
            return status;
        });
}

public sealed record FluidPlayback(Seq<(NodaTime.Duration Shot, NodaTime.Duration Run)> Keys, bool Loop = false) {
    internal unsafe simulation_play Record(PinnedMemory pins)
        => new() {
            keys = new() {
                first = pins.Of<simulation_play_key>(Keys.Map(static key => new simulation_play_key { shot = key.Shot.TotalSeconds, run = key.Run.TotalSeconds }).ToArray()),
                count = (uint)Keys.Count,
            },
            loop = Loop.Flag,
        };

    public unsafe Fin<(NodaTime.Duration Time, double Rate)> At(NodaTime.Duration shot)
        => SimulationLibrary.Interface.Run(() => {
            using PinnedMemory pins = new();
            simulation_play play = Record(pins);
            simulation_play_time value = SimulationNative.simulation_play_at(&play, shot.TotalSeconds);
            return Fin.Succ((Time: NodaTime.Duration.FromSeconds(value.time), Rate: value.rate));
        });
}

internal sealed record LivingParticles(KernelRows Particles, KernelRows Homes, KernelRows Order, KernelRows Store, KernelRows Count, double Time) {
    internal static LivingParticles Of<T>(int capacity, double time, T particles, T homes, T order, T store, Func<simulation_particle_sprites_role, T, int, int, KernelRows> rows)
        => new(rows(simulation_particle_sprites_role.particles, particles, capacity, sizeof(simulation_particle)), rows(simulation_particle_sprites_role.homes, homes, capacity, sizeof(simulation_particle_home)),
            rows(simulation_particle_sprites_role.order, order, capacity, sizeof(uint)), rows(simulation_particle_sprites_role.store, store, 1, sizeof(simulation_particle_store)),
            rows(simulation_particle_sprites_role.store, store, 1, sizeof(uint)), time);
}

public sealed unsafe class SimulationFrame : IDisposable {
    private delegate scheduling_status ReadCall<TRecord>(void* solver, simulation_frame* frame, TRecord* found, void** error) where TRecord : unmanaged;

    private readonly NativeResource _frame;
    private readonly Scoped<NativeResource> _lifetime;
    private readonly CommandResources _resources;
    private readonly SimulationLibrary _library;
    private readonly NodaTime.Duration _interval;

    internal SimulationFrame(SimulationLibrary library, nint frame, NodaTime.Duration interval) {
        _frame = new(frame, static address => SimulationNative.simulation_frame_destroy((simulation_frame*)address), library.Native);
        _lifetime = new(_frame);
        _resources = new(_lifetime);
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
        => Grid<FluidScene, simulation_fluid, FluidQuantity>(flow, quantity, &SimulationNative.simulation_fluid_field_read);

    public IO<VolumeGrid> Volume(Solver<WaveScene> waves, WaveQuantity quantity)
        => Grid<WaveScene, simulation_waves, WaveQuantity>(waves, quantity, &SimulationNative.simulation_waves_field_read);

    public IO<VolumeGrid> Volume(Solver<LiquidScene> liquid, LiquidQuantity quantity)
        => Grid<LiquidScene, simulation_liquid, LiquidQuantity>(liquid, quantity, &SimulationNative.simulation_liquid_field_read);

    public IO<VolumeGrid> Volume(Solver<ShallowWater> water, ShallowQuantity quantity)
        => Grid<ShallowWater, simulation_shallow, ShallowQuantity>(water, quantity, &SimulationNative.simulation_shallow_field_read);

    public IO<VolumeGrid> Volume(Solver<ReactionScene> growth, ReactionQuantity quantity)
        => Grid<ReactionScene, simulation_reaction, ReactionQuantity>(growth, quantity, &SimulationNative.simulation_reaction_field_read);

    public IO<VolumeGrid> Volume(Solver<CrystalScene> growth, ReactionQuantity quantity)
        => Grid<CrystalScene, simulation_crystal, ReactionQuantity>(growth, quantity, &SimulationNative.simulation_crystal_field_read);

    private IO<VolumeGrid> Grid<TScene, TState, TQuantity>(Solver<TScene> solver, TQuantity quantity, delegate*<TState*, simulation_frame*, TQuantity, field_picture*, void**, scheduling_status> read)
        where TState : unmanaged where TQuantity : unmanaged, Enum
        => Of<TScene, field_picture, VolumeGrid>(solver, quantity, (state, frame, grid, error) => read((TState*)state, frame, quantity, grid, error),
            held => Lent(held.picture.texture, quantity).Map(cells => new VolumeGrid(cells, held)));

    // --- [PICTURES]

    public IO<(Picture Vectors, shading_motion_field Field)> Motion(Solver<FluidScene> flow)
        => Of<FluidScene, (shading_motion_field Field, nint Vectors), (Picture Vectors, shading_motion_field Field)>(flow, FluidQuantity.Motion,
            static (solver, frame, found, error) => SimulationNative.simulation_fluid_motion_read((simulation_fluid*)solver, frame, &found->Field, (void**)&found->Vectors, error),
            held => Texture(held.Vectors, FluidQuantity.Motion).Map(texture => (Vectors: Picture.Of(texture, new PixelContent.Values()), held.Field)));

    public IO<SeaRelief> Sea(Solver<OceanSea> sea, Option<Solver<OceanFoam>> foam = default, Option<(VolumeGrid Heights, UnitsNet.Length Highest)> ripples = default)
        => from waves in Of<OceanSea, simulation_ocean_planes, SeaRelief>(sea, typeof(OceanSea),
               static (solver, frame, found, error) => SimulationNative.simulation_ocean_planes_read((simulation_ocean*)solver, frame, found, error),
               held => (Lent(held.waves, typeof(OceanSea)), Lent(held.motion, typeof(OceanSea))).Apply((relief, motion) => new SeaRelief(relief, held.bands) { Motion = Some(motion) }).As())
           from white in foam.Traverse(solver => Of<OceanFoam, simulation_foam_planes, (KernelVolume Ages, effect_water_window Region)>(solver, typeof(OceanFoam),
               static (foams, frame, found, error) => SimulationNative.simulation_foams_planes_read((simulation_foams*)foams, frame, found, error),
               held => Lent(held.age, typeof(OceanFoam)).Map(ages => (Ages: ages, Region: held.window)))).As()
           select waves with { Foam = white, Ripples = ripples };

    public IO<(KernelVolume Surface, KernelVolume Emission, Option<KernelVolume> Contacts, Option<KernelRows> Particles)> WhiteWater(Solver<OceanFoam> foam)
        => Of<OceanFoam, simulation_foam_planes, (KernelVolume Surface, KernelVolume Emission, Option<KernelVolume> Contacts, Option<KernelRows> Particles)>(foam, typeof(simulation_foam_planes),
            static (solver, frame, found, error) => SimulationNative.simulation_foams_planes_read((simulation_foams*)solver, frame, found, error),
            held => from flow in Lent(held.current, typeof(OceanFoam))
                    from emission in Lent(held.release, typeof(OceanFoam))
                    from contacts in held.contacts is null ? Option<KernelVolume>.None : Lent(held.contacts, typeof(OceanFoam)).Map(static given => Some(given))
                    from particles in held.particles is null ? Option<KernelRows>.None : Buffer(held.particles, typeof(OceanFoam)).Map(static buffer =>
                        Some<KernelRows>(new KernelRows.Held(buffer, (int)(buffer.Length / (nuint)sizeof(simulation_particle)), sizeof(simulation_particle))))
                    select (flow, emission, contacts, particles));

    // --- [PARTICLES]

    public IO<(KernelRows Particles, KernelRows Homes, KernelRows Order, KernelRows Count)> Particles(Solver<ParticleDesign> particles)
        => Living(particles).Map(static held => (held.Particles, held.Homes, held.Order, held.Count));

    public IO<SpriteScene> Sprites(Solver<ParticleDesign> particles, ParticleView view, Option<Gamut> working = default, params Seq<ParticleLook> looks)
        => from living in Living(particles)
           from seen in ParticleView.Bound(particles.Renderer, looks.IsEmpty ? [ParticleLook.Dust] : looks, working.IfNone(Gamut.StandardRgb), particles.Domain, _interval)
           select seen(view, living);

    internal IO<LivingParticles> Living(Solver<ParticleDesign> particles) {
        return Of<ParticleDesign, simulation_particle_buffers, LivingParticles>(particles, typeof(ParticleDesign),
            static (solver, frame, found, error) => SimulationNative.simulation_particles_buffers_read((simulation_particles*)solver, frame, found, error),
            held => (Rows(held.particles), Rows(held.homes), Rows(held.order), Rows(held.store)).Apply((all, homes, order, store) =>
                LivingParticles.Of((int)particles.Capacity, held.time, all, homes, order, store, static (_, buffer, count, stride) => new KernelRows.Held(buffer, count, stride))).As());

        Fin<BufferLease> Rows(void* held) => Buffer(held, typeof(ParticleDesign));
    }

    // --- [READS]

    private IO<T> Of<TScene, TRecord, T>(Solver<TScene> solver, object subject, ReadCall<TRecord> call, Func<TRecord, Fin<T>> read) where TRecord : unmanaged
        => IO.lift(() => _frame.Retained(frame => solver.Read(state => {
            TRecord found = default;
            TRecord* held = &found;
            return SimulationLibrary.Called(error => call((void*)state, (simulation_frame*)frame, held, error), subject).Bind(_ => read(*held));
        })));

    private Fin<KernelVolume> Lent(void* texture, object subject) => Texture((nint)texture, subject).Map(static KernelVolume (held) => new KernelVolume.Held(held));

    private Fin<TextureLease> Texture(nint texture, object subject)
        => Held<IMTLTexture>(texture, subject).Map(held => _resources.Hold(TextureLease.Lent(held, owner: new CommandResources(_lifetime.CreateLifetime(), held))));

    private Fin<BufferLease> Buffer(void* buffer, object subject)
        => Held<IMTLBuffer>((nint)buffer, subject).Map(held => _resources.Hold(BufferLease.Lent(held, owner: new CommandResources(_lifetime.CreateLifetime(), held))));

    private static Fin<T> Held<T>(nint address, object subject) where T : class, INativeObject
        => Optional(Runtime.GetINativeObject<T>(address, owns: false)).ToFin(Fault.Of(MetalReason.Missing, subject));

    // --- [CLEANUP]

    public void Dispose() => _resources.Dispose();
}

internal sealed unsafe class SimulationLibrary : IDisposable {
    internal delegate scheduling_status LibraryCall(void** error);
    internal delegate scheduling_status MakeCall(void** made, void** error);

    internal static string ShaderResource { get; } = typeof(SimulationLibrary).Namespace!;
    internal static SchedulingInterface Interface { get; } = new(typeof(SimulationNative), static () => SimulationNative.simulation_interface_verify(SimulationNative.InterfaceDigest));

    internal NativeResource Native { get; }
    internal scheduling_pace Pace { get; }

    private SimulationLibrary(simulation_library* library, scheduling_pace pace) {
        Native = new((nint)library, static address => SimulationNative.simulation_library_destroy((simulation_library*)address));
        Pace = pace;
    }

    // --- [OPENING]

    internal static Fin<nint> Export(string planner) => Interface.Run<nint>(() => SimulationNative.Export(planner));

    internal NativeResource Held(MetalRenderer renderer, nint made, Action<nint> destroy)
        => new(made, address => {
            destroy(address);
            renderer.Dispose();
        }, Native);

    internal static IO<SimulationLibrary> Of(MetalRenderer renderer, PipelineFiles pipelines, Seq<string> shaders)
        => IO.lift(() => renderer.Opened((renderer.Pace, pipelines, shaders), queue => Interface.Run(() => Opened(queue, renderer, pipelines, shaders))));

    private static Fin<SimulationLibrary> Opened(IMTL4CommandQueue queue, MetalRenderer renderer, PipelineFiles pipelines, Seq<string> shaders) {
        using UnmanagedMemoryStream own = NativeCall.Shaders(typeof(SimulationLibrary).Assembly, ShaderResource);
        using PinnedMemory pins = new();
        scheduling_shaders[] sources = [new() { bytes = own.PositionPointer, size = (nuint)own.Length }, .. shaders.Map(path => new scheduling_shaders { path = pins.Text(path) })];
        scheduling_shaders* first = pins.Of<scheduling_shaders>(sources);
        scheduling_opening opening = pipelines.Opening(path => (nint)pins.Text(path), renderer.Textures);
        scheduling_opening* stated = &opening;
        return Made((library, error) => SimulationNative.simulation_library_open((void*)(nint)queue.Handle, first, (nuint)sources.Length, stated, (simulation_library**)library, error), renderer.Device.Name)
            .Map(library => new SimulationLibrary((simulation_library*)library, renderer.Pace.Parameters));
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

    // --- [CLEANUP]

    public void Dispose() => Native.Dispose();
}
