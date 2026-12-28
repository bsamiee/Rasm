using System.ComponentModel;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ImageNetworks {
    extension(NetworkLayer layer) {
        [Description("Weights and biases to supply for this layer, given the number of pictures from the preceding layer")]
        public int WeightCount(int previous = 0)
            => (int)NetworkSizes.imaging_neural_weight_count(NetworkSizes.imaging_neural_pass_after((uint)previous, layer.Parameters()));

        private imaging_neural_layer Parameters() => new() {
            guides = (uint)layer.Guides, targets = layer.Weighs ? 1u : (uint)layer.Targets, weighs = layer.Weighs.Flag,
            width = (uint)layer.Width, hidden = (uint)layer.Hidden, side = (uint)layer.Side, slope = layer.Slope, spacing = layer.Spacing,
            narrowing = layer.Narrowing, widening = layer.Widening, kept = layer.Kept,
        };
    }

    [Description("The four-channel targets of the last layer in order, computed together at the requested size")]
    public static Fin<Seq<Picture>> Evaluated(this ImageNetwork network, PixelExtent extent, params Seq<Picture> guides)
        => network.Layers.Last.ToFin(Fault.Of(ImagingReason.NoSamples, network)).Map(last => {
            Seq<imaging_neural_role> targets = toSeq(Range(0, int.Clamp((int)last.Parameters().targets, 1, InternalMetalTypes.imaging_neural_pictures)))
                .Map(static index => imaging_neural_role.target + (uint)index).Strict();
            KernelRun run = Stated(network, guides, targets, None, None).Run(extent, version: None, targets.Map<KernelOutput>(static _ => new KernelOutput.Picture()));
            return targets.Map((_, index) => last.Weighs && last.Guides > 0 && !guides.IsEmpty
                ? new Picture.Kernel(run, index) { Stated = guides[0].Content } : run.Values(index)).Strict();
        });

    internal static PlannedOperation Stated(NetworkGrade grade, Picture input)
        => Stated(grade.Network, grade.Guides, [imaging_neural_role.graded], input, new imaging_neural_grade {
            light = grade.Working.Weights, range = grade.Range, stops = grade.Stops, strength = grade.Strength, across = (uint)grade.Grid.Width, down = (uint)grade.Grid.Height,
        });

    private static unsafe PlannedOperation Stated(ImageNetwork network, Seq<Picture> guides, Seq<imaging_neural_role> targets, Option<Picture> picture, Option<imaging_neural_grade> grade)
        => PlannedOperation.Of(nameof(Planners.imaging_neural_plan), pins => new imaging_neural_network {
            layers = pins.Of<imaging_neural_layer>(network.Layers.Map(static layer => layer.Parameters()).ToArray()), layer_count = (nuint)network.Layers.Count,
            weights = pins.Of(network.Weights), weight_count = (nuint)network.Weights.Length, grade = pins.Of(grade),
        }, targets, [
            (imaging_neural_role.picture, picture),
            .. guides.Take(InternalMetalTypes.imaging_neural_pictures).Map(static (guide, index) => (imaging_neural_role.guide + (uint)index, new PlannedSource(guide))),
        ]);
}
