using System.ComponentModel;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pictures of one size at a steady rate, each made when it is drawn")]
public sealed record PictureSequence(PixelExtent Extent, [property: Description("Pictures a second")] double Rate, Func<int, Picture> Picture) {
    [Description("How many it holds. None where it has no last one")]
    public Option<int> Count { get; init; }

    [Description("Number of the picture that shows at a time, below 0 before the first")]
    public int At(NodaTime.Duration time) => At(time, Rate);

    internal static int At(NodaTime.Duration time, double rate) => int.CreateSaturating(double.Floor(time.TotalSeconds * rate + 1e-6d));
}
