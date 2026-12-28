using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PictureRegion {
    private readonly struct Averaging(PixelFrame picture, Func<Vector4, Vector4> light, Matrix4x4 seen, PixelExtent extent, int taps, Vector4[] texels) : IAction {
        public void Invoke(int i) {
            (int row, int column) = int.DivRem(i, extent.Width);
            ReadOnlySpan2D<Vector4> pixels = picture.View.Span;
            Vector2 corner = new((float)column * taps + 0.5f, (float)row * taps + 0.5f);
            Vector2 whole = new((float)extent.Width * taps, (float)extent.Height * taps);
            Vector4 sum = Vector4.Zero;
            for (int tap = 0; tap < taps * taps; tap++) {
                (int down, int across) = int.DivRem(tap, taps);
                Vector4 at = Vector4.Transform((corner + new Vector2(across, down)) / whole, seen);
                (int x, int y) = (int.CreateSaturating(float.Floor(at.X / at.W - picture.Origin.X)), int.CreateSaturating(float.Floor(at.Y / at.W - picture.Origin.Y)));
                Vector4 color = x >= 0 && x < pixels.Width && y >= 0 && y < pixels.Height ? light(pixels[y, x]) : Vector4.Zero;
                sum += color * new Vector4(new Vector3(color.W), 1f);
            }

            texels[i] = sum.W > 0f ? new Vector4(sum.AsVector3() / sum.W, sum.W / (taps * taps)) : Vector4.Zero;
        }
    }

    private PictureRegion(FrameQuad corners, float proportion) => (Corners, Proportion) = (corners, proportion);

    public FrameQuad Corners { get; }

    public float Proportion { get; }

    public Option<UnitsNet.Length> Width { get; init; }

    // --- [CHOOSING]

    public static PictureRegion Whole(PixelExtent picture) => Of(new RectangleF(0f, 0f, picture.Width, picture.Height)).ThrowIfFail();

    public static Fin<PictureRegion> Of(RectangleF box)
        => FrameQuad.Validated(new(box.Left, box.Top), new(box.Right, box.Top), new(box.Right, box.Bottom), new(box.Left, box.Bottom))
            .Map(corners => new PictureRegion(corners, float.Abs(box.Width / box.Height)));

    public static PictureRegion Straightened(
        FrameQuad corners, PixelExtent picture, Option<float> focalLength = default) {
        Vector2 center = picture.Point(new Vector2(0.5f));
        float longest = int.Max(picture.Width, picture.Height);
        (Vector2 Run, float Depth) across = Side(corners.Homography.X);
        (Vector2 Run, float Depth) down = Side(corners.Homography.Y);
        float width = across.Run.Length();
        float height = down.Run.Length();
        float scale = focalLength.Map(focal => longest / focal).IfNone(Estimated);
        return new PictureRegion(corners, float.Hypot(width * scale, across.Depth) / float.Hypot(height * scale, down.Depth));

        (Vector2 Run, float Depth) Side(Vector4 direction) => ((direction.AsVector2() - center * direction.W) / longest, direction.W);

        float Estimated() {
            const float UsualFocalLength = 0.75f;
            float lean = Vector2.Dot(across.Run, down.Run);
            float uncertainty = 0.05f * width * height;
            float weight = uncertainty * uncertainty;
            float inverseSquare = (weight / (UsualFocalLength * UsualFocalLength) - lean * across.Depth * down.Depth) / (weight + lean * lean);
            return float.Sqrt(float.MaxNumber(0.01f, inverseSquare));
        }
    }

    public Fin<PictureRegion> Sized(Vector2 from, Vector2 to, UnitsNet.Length known) {
        double meters = (double)known.Meters * Proportion / ((Placed(to) - Placed(from)) * new Vector2(Proportion, 1f)).Length();
        return Fault.Unless(meters is > 0d and < double.PositiveInfinity, ImagingReason.Range, (from, to, known)).Map(_ => this with { Width = UnitsNet.Length.FromMeters(meters) });

        Vector2 Placed(Vector2 point) {
            Vector4 at = Vector4.Transform(point, Corners.Inverse);
            return at.AsVector2() / at.W;
        }
    }

    // --- [READING]

    public Fin<PixelFrame> Swatch(PixelFrame picture, int shortSide = 256) {
        (float width, float height) = Sides(float.Min);
        float rows = float.Min(float.Min(height, width / Proportion), float.Min(shortSide / float.Min(1f, Proportion), 3f * shortSide / float.Max(1f, Proportion)));
        ColorEncoding linear = ColorEncoding.Linear(Gamut.StandardRgb);
        return from encoding in picture.Content.Encoding.ToFin(Fault.Of(ImagingReason.Missing, picture.Content))
               from extent in PixelExtent.Validated(int.Max(1, (int)float.Round(rows * Proportion, MidpointRounding.ToEven)), int.Max(1, (int)rows))
               let decoded = encoding == linear ? static color => color : encoding.Transform(linear)
               select Averaged(extent, picture.Content is PixelContent.Colors { Alpha: var alpha }
                   ? alpha.Map(
                       straight: decoded, associated: color => decoded(default(Unassociating).Invoke(color)), opaque: color => decoded(color with { W = 1f }))
                   : decoded);

        (float Width, float Height) Sides(Func<float, float, float> chosen)
            => (chosen(Vector2.Distance(Corners.TopLeft, Corners.TopRight), Vector2.Distance(Corners.BottomLeft, Corners.BottomRight)),
                chosen(Vector2.Distance(Corners.TopLeft, Corners.BottomLeft), Vector2.Distance(Corners.TopRight, Corners.BottomRight)));

        PixelFrame Averaged(PixelExtent extent, Func<Vector4, Vector4> light) {
            (float widest, float tallest) = Sides(float.Max);
            float footprint = float.Max(widest / extent.Width, tallest / extent.Height);
            int taps = (int)float.Clamp(float.Ceiling(footprint < 2f ? 2f * footprint : footprint), 1f, 64f);
            Vector4[] texels = new Vector4[extent.Width * extent.Height];
            ParallelHelper.For(0, texels.Length, new Averaging(picture, light, Corners.Homography, extent, taps, texels), 1 << 10);
            return new PixelFrame(default, extent, extent, new PixelContent.Colors(AlphaConvention.Straight, linear), texels);
        }
    }
}
