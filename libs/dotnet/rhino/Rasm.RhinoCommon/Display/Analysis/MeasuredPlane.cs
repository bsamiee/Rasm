using System.Drawing;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeasuredPlane(ReadOnlyMemory2D<float> Values, ColorScale Colors) {
    public bool BottomUp { get; init; }
    public int Channel { get; init; } = 1;
    public bool FollowsMaterial { get; init; }
    public Option<Action<SimulatedTexture>> Placement { get; init; }

    public Option<Interval> Domain
        => Enumerable.Range(0, Values.Height).Aggregate(Option<Interval>.None, (held, row) => ColorScale.Spanned(held, Values.Span.GetRowSpan(row)));

    // --- [PICTURE]

    public Fin<DisplayImage.Pixels> Picture
        => from filled in Fault.Unless(!Values.IsEmpty, RhinoReason.Missing, nameof(Values))
           from color in Colors.Argb
           select Colored(color);

    private DisplayImage.Pixels Colored(Func<double, int> color) {
        int stride = Values.Width * sizeof(int);
        byte[] pixels = GC.AllocateUninitializedArray<byte>(stride * Values.Height);
        _ = Parallel.For(0, Values.Height, row => {
            ReadOnlySpan<float> source = Values.Span.GetRowSpan(row);
            Span<int> target = MemoryMarshal.Cast<byte, int>(pixels.AsSpan(row * stride, stride));
            for (int column = 0; column < source.Length; column++)
                target[column] = color(source[column]);
        });
        return new DisplayImage.Pixels(pixels, new Size(Values.Width, Values.Height)) { BottomUp = BottomUp };
    }

    // --- [TEXTURE]

    internal Fin<string> Load(string name)
        => from picture in Picture
           from stride in picture.Stride
           from bitmap in new PixelView(picture.Size, stride, picture.Format, picture.Data.Span, picture.BottomUp).ToBitmap()
           from loaded in Try.lift(Fin<string> () => {
               using (bitmap)
                   return TextureCache.Set(name, bitmap) ? name : Fault.Of(RhinoReason.Declined, name);
           }).Run()
           select loaded;

    internal Fin<Unit> Shade(RhinoObject obj, DisplayPipelineAttributes attributes, string name) {
        using Material? worn = FollowsMaterial ? obj.GetMaterial(frontMaterial: true) : null;
        using SimulatedTexture placement = toSeq(worn?.GetTextures() ?? []).Head.Match(
            Some: like => new SimulatedTexture(obj.Document, like),
            None: () => new SimulatedTexture(obj.Document) { ProjectionMode = SimulatedTexture.ProjectionModes.MappingChannel, MappingChannel = Channel, Repeating = false });
        Placement.Iter(place => place(placement));
        using Texture picture = placement.Texture();
        TextureFilter filter = Colors is ColorScale.Continuous { Ramp: not ColorRamp.Stepped } ? TextureFilter.Linear : TextureFilter.Nearest;
        (picture.FileName, picture.TextureType, picture.TextureCombineMode) = (name, TextureType.Bitmap, TextureCombineMode.Modulate);
        (picture.Enabled, picture.ApplyUvwTransform, picture.TreatAsLinear) = (true, true, false);
        (picture.MinFilter, picture.MagFilter) = (filter, filter);
        attributes.ShadeVertexColors = false;
        return Calls.Each(Seq(attributes.FrontMaterial, attributes.BackMaterial), (face, index) => {
            _ = toSeq(face.GetTextures()).Map(static held => held.TextureType).Strict().Iter(role => ignore(face.RemoveTexture(role)));
            (face.Diffuse, face.DisableLighting, face.Transparency, face.Reflectivity) = (Color.White, true, 0d, 0d);
            return Fault.Unless(face.SetTexture(picture, TextureType.Bitmap), RhinoReason.Declined, name, index);
        }).Map(static _ => unit);
    }
}
