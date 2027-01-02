using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DepositLayer {
    Picture = (int)vector_deposit_role.picture, Deposit = (int)vector_deposit_role.deposits, Contact = (int)vector_deposit_role.contacts,
}

public sealed record VectorDeposit(VectorMedium Medium, VectorPage Page, Picture Coverage, PixelExtent Extent) {
    public Option<Picture> Places { get; init; }
    public Option<Picture> Earlier { get; init; }
    public Option<Picture> Heights { get; init; }
    public Seq<VectorSample> Samples { get; init; }
    public Matrix3x2 Frame { get; init; } = Matrix3x2.Identity;
    public float Length { get; init; } = float.PositiveInfinity;
    public uint Stroke { get; init; }

    public HashMap<DepositLayer, Picture> Drawn(Vector4 color, params Seq<DepositLayer> layers) {
        Seq<DepositLayer> written = layers.IsEmpty ? [DepositLayer.Picture, DepositLayer.Deposit, DepositLayer.Contact] : layers.Distinct().Strict();
        KernelRun run = PlannedOperation.Of(nameof(NativeMethods.vector_deposit_plan), pins => Stated(pins, color),
            written.Map(static layer => (vector_deposit_role)layer),
            [(vector_deposit_role.strokes, Coverage), (vector_deposit_role.places, Places), (vector_deposit_role.earlier, Earlier), (vector_deposit_role.heights, Heights)])
            .Run(Extent, None, written.Map(static KernelOutput (_) => new KernelOutput.Picture()));
        return toHashMap(written.Map((layer, index) => (layer, layer is DepositLayer.Picture ? run.Picture(index) : run.Values(index))));
    }

    private unsafe vector_deposit Stated(PinnedMemory pins, Vector4 color) => new() {
        medium = Medium.Parameters(), page = Page.Parameters(),
        request = new vector_deposit_request { frame = Frame, color = color, length = Length, stroke = Stroke, sample_count = (uint)Samples.Count },
        samples = pins.Of<vector_pen_sample>(Samples.Map(static sample => sample.Parameters()).ToArray()),
    };
}
