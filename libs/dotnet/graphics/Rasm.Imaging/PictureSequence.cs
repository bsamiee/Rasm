using System.ComponentModel;
using System.Drawing;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Pictures of one size at a steady rate, each made when it is drawn")]
public sealed record PictureSequence(PixelExtent Extent, [property: Description("Pictures a second")] double Rate, Func<int, Picture> Picture) {
    [Description("How many it holds. None where it has no last one")]
    public Option<int> Count { get; init; }

    [Description("Number of the picture that shows at a time, below 0 before the first")]
    public int At(NodaTime.Duration time) => At(time, Rate);

    [Description("A picture of it by number, cut to the shape of another size and scaled to it")]
    internal Picture Covering(int index, PixelExtent extent) {
        double scale = double.Max((double)extent.Width / Extent.Width, (double)extent.Height / Extent.Height);
        Size kept = new(int.Clamp((int)double.Round(extent.Width / scale), 1, Extent.Width), int.Clamp((int)double.Round(extent.Height / scale), 1, Extent.Height));
        Picture whole = Picture(index);
        Picture cut = kept == new Size(Extent.Width, Extent.Height)
            ? whole
            : new Rasm.Imaging.Picture.Filtered(whole, new ImageFilter.Crop(new Rectangle(new Point((Extent.Width - kept.Width) / 2, (Extent.Height - kept.Height) / 2), kept)));
        return kept == new Size(extent.Width, extent.Height) ? cut : new Rasm.Imaging.Picture.Filtered(cut, new ImageFilter.Scale(extent, Sampling.Lanczos));
    }

    [Description("Names a picture without reading it")]
    internal UInt128 Key(int index) => Picture(index) is Rasm.Imaging.Picture.Image { Source: ImageSource.Deferred read } ? read.Key : (UInt128)(uint)index;

    internal static int At(NodaTime.Duration time, double rate) => int.CreateSaturating(double.Floor(time.TotalSeconds * rate + 1e-6d));
}
