using System.ComponentModel;
using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Lay a stroke on the tooth of the page. Coverage carries pressure in green and lean in blue and alpha. Places gives the distance along the stroke, offset, half width and heading")]
public sealed record VectorDeposit(VectorMedium Medium, VectorPage Page, Picture Coverage, PixelExtent Extent) {
    public Option<Picture> Places { get; init; }
    public Option<Picture> Earlier { get; init; }
    public Option<Picture> Heights { get; init; }
    public Seq<VectorSample> Samples { get; init; }
    public Matrix3x2 Frame { get; init; } = Matrix3x2.Identity;
    public float Length { get; init; } = float.PositiveInfinity;
    public uint Stroke { get; init; }

    [Description("Premultiplied picture of the mark, then the deposit and contact that a painting follows")]
    public (Picture Picture, Picture Deposit, Picture Contact) Drawn(Vector4 color) {
        KernelRun run = PlannedOperation.Of(nameof(NativeMethods.vector_deposit_plan), pins => Stated(pins, color),
            Seq(vector_deposit_role.picture, vector_deposit_role.deposits, vector_deposit_role.contacts),
            [(vector_deposit_role.strokes, Coverage), (vector_deposit_role.places, Places), (vector_deposit_role.earlier, Earlier), (vector_deposit_role.heights, Heights)])
            .Run(Extent, None, new KernelOutput.Picture(), new KernelOutput.Picture(), new KernelOutput.Picture());
        return (run.Picture(), run.Values(1), run.Values(2));
    }

    private unsafe vector_deposit Stated(PinnedMemory pins, Vector4 color) => new() {
        medium = Medium.Parameters(), page = Page.Parameters(),
        request = new vector_deposit_request { frame = Frame, color = color, length = Length, stroke = Stroke, sample_count = (uint)Samples.Count },
        samples = pins.Of<vector_pen_sample>(Samples.Map(static sample => sample.Parameters()).ToArray()),
    };
}
