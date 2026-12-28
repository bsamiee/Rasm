using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal unsafe Fin<Unit> Solved(SimulationLibrary library) {
        Fin<Unit> solved = library.Native.Retained(native => SimulationLibrary.Called(error => {
            simulation_potential stated = new() {
                problem = new simulation_potential_problem {
                    load = Load, pitch = (float)Pixel.Meters, screening = Fading.Map(static reach => (float)reach.Meters).Map(static meters => 1f / (meters * meters)).IfNone(0f), edge = (simulation_side)Edge, channels = Channels, cycles = Cycles,
                },
                source = SimulationLibrary.Pointer(Curvature), slopes = SimulationLibrary.Pointer(Slopes), guide = SimulationLibrary.Pointer(Guide),
                mask = SimulationLibrary.Pointer(Mask), held = SimulationLibrary.Pointer(Held), result = SimulationLibrary.Pointer(Result),
            };
            return NativeMethods.simulation_potential_solve((simulation_library*)native, &stated, library.Pace, error);
        }, nameof(GradientPicture)));
        GC.KeepAlive(this);
        return solved;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MetalRendererSimulation {
    extension(MetalRenderer renderer) {
        [Description("A set of solvers with one clock and the pace of this renderer, which go on when it closes. The interval leads from one state to the next, 24 to a second without one. "
            + "The history is the bytes kept for earlier states, and 0 keeps the present and the one before it, for a world that only runs forward. "
            + "Shader libraries are searched beside the solvers' own")]
        public IO<SimulationWorld> World(Option<NodaTime.Duration> interval = default, ulong history = 1UL << 30, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default)
            => SimulationWorld.Of(renderer, interval.IfNone(static () => NodaTime.Duration.FromSeconds(1d / 24d)), history, pipelines ?? new PipelineFiles(), shaderLibraries);

        public IO<Unit> Solve(GradientPicture picture, PipelineFiles? pipelines = null, Seq<string> shaderLibraries = default)
            => SimulationLibrary.Of(renderer, pipelines ?? new PipelineFiles(), shaderLibraries).Bind(library => IO.lift(() => picture.Solved(library)));
    }
}
