using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Metal;
using Rasm.Editing.Properties;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GradientPicture {
    // --- [ASKED]

    public Option<Picture> Slopes { get; init; }
    public Option<Picture> Guide { get; init; }
    public Option<Picture> Joints { get; init; }
    public Option<Picture> Curvature { get; init; }
    public Vector4 Load { get; init; }

    // --- [MET]

    public Option<Picture> Mask { get; init; }
    public Option<Picture> Held { get; init; }
    public Option<UnitsNet.Length> Fading { get; init; }
    public (PictureEdge Across, PictureEdge Down) Edges { get; init; }

    // --- [MEASURED]

    public (UnitsNet.Length Width, UnitsNet.Length Height) Pixel { get; init; } = (UnitsNet.Length.FromMeters(1), UnitsNet.Length.FromMeters(1));
    [Range(1, 4)] public uint Channels { get; init; } = 1u;
    [Range(0, 32)]
    [Usual(2, 10)]
    public uint Cycles { get; init; } = 8u;

    // --- [RUNS]

    public KernelRun Solved(PixelExtent extent) => Operation.Run(extent, Some(Reliefs.Version(Problem)), new KernelOutput.Picture(extent));

    public KernelRun Into(IMTLTexture texture)
        => Operation.Run(PixelExtent.Validated((int)texture.Width, (int)texture.Height).ThrowIfFail(), version: None, new KernelOutput.Updated(new KernelVolume.Held(TextureLease.Lent(texture))));

    private PlannedOperation Operation => PlannedOperation.Of(nameof(Planners.imaging_poisson_plan), Problem, imaging_poisson_role.result, [
        (imaging_poisson_role.source, Curvature), (imaging_poisson_role.slopes, Slopes), (imaging_poisson_role.guide, Guide), (imaging_poisson_role.mask, Mask), (imaging_poisson_role.held, Held),
        (imaging_poisson_role.joints, Joints),
    ]);

    private imaging_poisson_problem Problem => new() {
        load = Load, pitch = new Vector2((float)Pixel.Width.Meters, (float)Pixel.Height.Meters), screening = Fading.Map(static reach => (float)(1d / (reach.Meters * reach.Meters))).IfNone(0f),
        across = Edges.Across, down = Edges.Down, channels = Channels, cycles = Cycles,
    };
}
