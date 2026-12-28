using System.ComponentModel;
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

[Description("The smoothest picture that bends as asked: heights from the slopes of a normal map, a dome under a mask, a patch without a seam. Every picture it reads has the pixels of the result")]
public sealed record GradientPicture {
    // --- [ASKED]

    [Description("Slopes to the right and down to rise from, in the first two channels")] public Option<Picture> Slopes { get; init; }
    [Description("Picture whose changes from pixel to pixel the result repeats")] public Option<Picture> Guide { get; init; }
    [Description("How much the change from the pixel on the left counts, and from the one above, in red and green. 0 cuts two pixels apart, so a part with cuts all round finds a level of its own. Omit where every change counts whole")]
    public Option<Picture> Joints { get; init; }
    [Description("Curvature asked of each channel, for each square meter")] public Option<Picture> Curvature { get; init; }
    [Description("Curvature asked of each channel everywhere, for each square meter. A negative one raises a dome")] public Vector4 Load { get; init; }

    // --- [MET]

    [Description("Coverage of what is solved, in its first channel. The rest keeps the held picture")] public Option<Picture> Mask { get; init; }
    [Description("Picture the result meets at the rim of the mask, 0 without one")] public Option<Picture> Held { get; init; }
    [Description("Distance over which a change fades toward the held picture. Omit for one that never does")] public Option<UnitsNet.Length> Fading { get; init; }
    [Description("What the left and right edges do, and the top and bottom ones")] public (PictureEdge Across, PictureEdge Down) Edges { get; init; }

    // --- [MEASURED]

    [Description("Width and height of a pixel. One meter states every length in pixels")]
    public (UnitsNet.Length Width, UnitsNet.Length Height) Pixel { get; init; } = (UnitsNet.Length.FromMeters(1), UnitsNet.Length.FromMeters(1));
    [Description("Channels solved, each by itself")][Range(1, 4)] public uint Channels { get; init; } = 1u;
    [Description("Multigrid cycles. 8 leave under a thousandth of the error, whatever the mask. Slopes alone also take 2 where they hold noise or cuts, and 0 for the picture they add up to, which is exact where they are of one surface")]
    [Range(0, 32)]
    [Usual(2, 10)]
    public uint Cycles { get; init; } = 8u;

    // --- [RUNS]

    [Description("The run that solves it in this size. Its values are numbers, as heights are, and its picture is light, as a patch is. Nothing runs until one of them is drawn")]
    public KernelRun Solved(PixelExtent extent) => Operation.Run(extent, Some(Reliefs.Version(Problem)), new KernelOutput.Picture(extent));

    [Description("The run that solves it into a texture, for the commands of a host, a place on its Metal 4 queue or a kernel that goes on from the result")]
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
