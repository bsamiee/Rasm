using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Textures;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SimulationClock([property: Description("Time from one state to the next")] NodaTime.Duration Frame) {
    public static SimulationClock Film { get; } = new(NodaTime.Duration.FromSeconds(1d / 24d));

    [Description("Bytes kept for earlier states. 0 keeps the present and the one before it, for a world that only runs forward")]
    public ulong History { get; init; } = 1UL << 30;

    internal simulation_clock Record => new() { frame = Frame.TotalSeconds, history = History };
}

[Description("Solvers that share one clock, so waves meet the smoke of their own instant whichever way time runs")]
public sealed unsafe class SimulationWorld : IDisposable {
    internal delegate scheduling_status Factory<TState>(simulation_world* world, TState** made, void** error) where TState : unmanaged;

    private readonly Lock _gate = new();
    private readonly NativeResource _world;
    private readonly SimulationLibrary _library;

    internal MetalRenderer Renderer { get; }

    private SimulationWorld(MetalRenderer renderer, SimulationLibrary library, nint world)
        => (Renderer, _library, _world) = (renderer, library, library.Held(renderer, world, static address => NativeMethods.simulation_world_destroy((simulation_world*)address)));

    internal static IO<SimulationWorld> Of(MetalRenderer renderer, SimulationClock clock, Option<SimulationSettings> settings)
        => SimulationLibrary.Owned(renderer, settings, (own, library) => library.Made<simulation_world, SimulationWorld>(nameof(SimulationWorld), (native, world, error) => {
            simulation_clock stated = clock.Record;
            return NativeMethods.simulation_world_create(native, &stated, world, error);
        }, world => new SimulationWorld(own, library, world)));

    // --- [SOLVERS]

    [Description("Smoke, fire, wind or ink in water")]
    public IO<FluidSimulation> Fluid(SimulationDomain domain, FluidResolution resolution, FluidScene scene) => FluidSimulation.Of(this, _library, domain, resolution, scene);

    [Description("Waves over water, a drum or air, in a sheet or a volume")]
    public IO<WaveSimulation> Waves(SimulationDomain domain, UnitsNet.Length cell, WaveScene scene) => WaveSimulation.Of(this, _library, domain, cell, scene);

    [Description("Open sea under a wind, with this many waves along a side of each band, a power of 2 from 16 to 1024")]
    public IO<OceanSimulation> Ocean(OceanSea sea, uint side = 256u) => OceanSimulation.Of(this, _library, sea, side);

    [Description("White water where the crests of a sea of this world break, kept on rings of this many cells a side")]
    public IO<FoamSimulation> Foam(OceanSimulation sea, OceanFoam foam, uint side = 512u) => FoamSimulation.Of(this, _library, sea, foam, side);

    internal IO<TSolver> Made<TState, TSolver>(string solver, Factory<TState> create, Func<MetalRenderer, nint, TSolver> own) where TState : unmanaged
        => (from renderer in use(Renderer.With())
            from made in _library.Made<TState, TSolver>(
                solver, (_, state, error) => _world.Retained(world => create((simulation_world*)world, state, error)), state => own(renderer, state))
            select made).BracketFail();

    // --- [TIME]

    [Description("Earliest time from which every later one can be solved again")]
    public NodaTime.Duration Earliest => _world.Retained(static world => NodaTime.Duration.FromSeconds(NativeMethods.simulation_world_earliest_read((simulation_world*)world)));

    [Description("Last whole frame, which any thread may take while the next is solved")]
    public Option<SimulationFrame> Latest => _world.Retained(Reached);

    [Description("Brings every solver to the frame nearest to a time, earlier or later, and hands out that frame. Cancelled, the world stands where it stood")]
    public IO<SimulationFrame> Advance(NodaTime.Duration time, Option<IProgress<double>> progress = default)
        => IO.liftAsync(environment => Task.Run(() => NativeCall.Watched(environment.Token, progress.ValueUnsafe(), (cancelled, share) => _world.Retained(world => {
            lock (_gate)
                return SimulationLibrary.Called(error => NativeMethods.simulation_world_advance((simulation_world*)world, time.TotalSeconds, _library.Pace, cancelled, share, error), time)
                    .Bind(_ => Reached(world).ToFin(Fault.Of(MetalReason.Missing, time)));
        })), CancellationToken.None)).Bind(static outcome => IO.lift(outcome));

    private Option<SimulationFrame> Reached(nint world)
        => (nint)NativeMethods.simulation_world_frame_read((simulation_world*)world) switch {
            0 => None,
            var frame => new SimulationFrame(_library, frame),
        };

    // --- [CLEANUP]

    [Description("Frames taken from it stay whole until they are disposed themselves")]
    public void Dispose() => _world.Dispose();
}

[Description("Every solver at one time. Nothing in it changes while it is held. Dispose it once the GPU has drawn what reads it")]
public sealed unsafe class SimulationFrame : IDisposable {
    private readonly NativeResource _frame;

    internal SimulationFrame(SimulationLibrary library, nint frame)
        => _frame = new NativeResource(frame, static address => NativeMethods.simulation_frame_destroy((simulation_frame*)address), library.Native);

    public NodaTime.Duration Time => Read(static frame => NodaTime.Duration.FromSeconds(NativeMethods.simulation_frame_time_read((simulation_frame*)frame)));

    internal T Read<T>(Func<nint, T> read) => _frame.Retained(read);

    public void Dispose() => _frame.Dispose();
}

[Description("One quantity of a solver in one frame, with its unit, its place in the scene and what lies past its box. Its texture is whole for as long as the frame is held")]
public sealed record SolvedVolume(IMTLTexture Texture, field_picture Reading, SimulationFrame Frame) {
    [Description("The quantity as a kernel of the caller's own reads it, to slice, grade or draw it as a picture. Hold the frame until that work has ended")]
    public KernelVolume Volume => new KernelVolume.Held(TextureLease.Lent(Texture));

    [Description("The quantity as fog, smoke, fire and clouds take it, with its unit and its box")]
    public VolumeGrid Grid => new(Volume, Reading);
}

[Description("The smoothest picture that bends as asked: heights from the slopes of a normal map, a dome under a mask, a patch without a seam")]
public sealed record GradientPicture([property: Description("Texture that receives it")] IMTLTexture Result) {
    [Description("Slopes across and down to rise from, in the first two channels")]
    public Option<IMTLTexture> Slopes { get; init; }

    [Description("Picture whose changes from pixel to pixel the result repeats")]
    public Option<IMTLTexture> Guide { get; init; }

    [Description("Curvature asked of each channel, for each square meter")]
    public Option<IMTLTexture> Curvature { get; init; }

    [Description("Curvature asked of each channel everywhere, for each square meter. A negative one raises a dome")]
    public Vector4 Load { get; init; }

    [Description("Coverage of what is solved, in its first channel. The rest keeps the held picture")]
    public Option<IMTLTexture> Mask { get; init; }

    [Description("Picture the result meets at the rim of the mask")]
    public Option<IMTLTexture> Held { get; init; }

    [Description("Side of a pixel. One meter states every length in pixels")]
    public UnitsNet.Length Pixel { get; init; } = UnitsNet.Length.FromMeters(1);

    [Description("Distance over which a change fades toward the held picture. Omit for one that never does")]
    public Option<UnitsNet.Length> Fading { get; init; }

    [Description("Closed lets nothing cross the border, open holds it at the held picture and periodic repeats")]
    public DomainSide Edge { get; init; }

    [Range(1, 4)] public uint Channels { get; init; } = 1u;

    [Description("Multigrid cycles. 8 leave under a thousandth of the error, whatever the mask")]
    [Range(1, 32)] public uint Cycles { get; init; } = 8u;

    internal unsafe simulation_potential Record
        => new() {
            problem = new potential_problem {
                load = Load, pitch = (float)Pixel.Meters, screening = Fading.Map(static reach => (float)reach.Meters).Map(static meters => 1f / (meters * meters)).IfNone(0f), edge = (simulation_side)Edge, channels = Channels,
            },
            cycles = Cycles, source = SimulationLibrary.Pointer(Curvature), slopes = SimulationLibrary.Pointer(Slopes), guide = SimulationLibrary.Pointer(Guide),
            mask = SimulationLibrary.Pointer(Mask), held = SimulationLibrary.Pointer(Held), result = SimulationLibrary.Pointer(Result),
        };
}

[Description("Grains over a picture and inside the smoke around them, which a plan of volumes draws first")]
public sealed record GrainPicture(picture_scene Scene, ParticleSimulation Particles, [property: Description("Texture that receives the finished picture")] IMTLTexture Target) {
    [Description("Picture of what lies behind")]
    public Option<IMTLTexture> Background { get; init; }

    [Description("Depth of that picture, which hides what lies beyond it")]
    public Option<IMTLTexture> Depth { get; init; }

    [Description("Light of the volumes around the grains")]
    public Option<IMTLTexture> Light { get; init; }

    [Description("Share of light those volumes let pass")]
    public Option<IMTLTexture> Transmission { get; init; }

    [Description("Light of the volumes up to each slice of distance")]
    public Option<IMTLTexture> FroxelLight { get; init; }

    [Description("Share of light that passes up to each slice")]
    public Option<IMTLTexture> FroxelTransmission { get; init; }

    [Description("Light that arrives inside the volumes, in place of the sun and the sky")]
    public Option<IMTLTexture> FroxelFluence { get; init; }
}
