using System.Drawing;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeasuredTexture(ReadOnlyMemory2D<float> Values, ColorScale Colors) {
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

    private Fin<Bitmap> Painted
        => from picture in Picture
           from stride in picture.Stride
           from bitmap in new PixelView(picture.Size, stride, picture.Format, picture.Data.Span, picture.BottomUp).ToBitmap()
           select bitmap;

    internal Fin<string> Load()
        => Painted.Bind(static picture => {
            using (picture)
                return Named(picture);
        });

    private static Fin<string> Named(Bitmap picture) {
        string name = Guid.NewGuid().ToString("N");
        return Try.lift(() => TextureCache.Set(name, picture)).Run().Bind(held => Fault.Unless(held, RhinoReason.Declined, name)).Map(_ => name);
    }

    // --- [SHAPES]

    public IO<Graphic.Geometry> On(params Seq<GeometryBase> shapes)
        => from name in Scopes.Acquired(
               use(IO.lift(() => Painted)).Bind(static picture => IO.lift(() => Named(picture)).OnMainThread).Bracket(),
               static name => IO.lift(() => ignore(TextureCache.Remove(name))).OnMainThread)
           from shading in Scopes.Acquired(IO.lift(Fin<DisplayMaterial> () => {
               using SimulatedTexture placement = Laid(None);
               using Texture picture = Drawn(placement, name);
               using Material material = new() { DiffuseColor = Color.White, DisableLighting = true, AlphaTransparency = true };
               return material.SetTexture(picture, TextureType.Bitmap) ? new DisplayMaterial(material) : Fault.Of(RhinoReason.Declined, name);
           }).OnMainThread)
           select new Graphic.Geometry(shading, shapes);

    internal Fin<Unit> Shade(RhinoObject obj, DisplayPipelineAttributes attributes, string name) {
        using SimulatedTexture placement = Laid(Some(obj));
        using Texture picture = Drawn(placement, name);
        attributes.ShadeVertexColors = false;
        return Calls.Each(Seq(attributes.FrontMaterial, attributes.BackMaterial), (face, index) => {
            _ = toSeq(face.GetTextures()).Map(static held => held.TextureType).Strict().Iter(role => ignore(face.RemoveTexture(role)));
            (face.Diffuse, face.DisableLighting, face.Transparency, face.Reflectivity) = (Color.White, true, 0d, 0d);
            return Fault.Unless(face.SetTexture(picture, TextureType.Bitmap), RhinoReason.Declined, name, index);
        }).Map(static _ => unit);
    }

    private SimulatedTexture Laid(Option<RhinoObject> owner) {
        RhinoDoc? document = owner.Bind(static obj => Optional(obj.Document)).ValueUnsafe();
        using Material? worn = owner.Filter(_ => FollowsMaterial).Bind(static obj => Optional(obj.GetMaterial(frontMaterial: true))).ValueUnsafe();
        SimulatedTexture placement = toSeq(worn?.GetTextures() ?? []).Head.Match(
            Some: like => new SimulatedTexture(document, like),
            None: () => new SimulatedTexture(document) { ProjectionMode = SimulatedTexture.ProjectionModes.MappingChannel, MappingChannel = Channel, Repeating = false });
        return Placement.Iter(place => place(placement)).Return(placement);
    }

    private Texture Drawn(SimulatedTexture placement, string name) {
        Texture picture = placement.Texture();
        TextureFilter filter = Colors is ColorScale.Continuous { Ramp: not ColorRamp.Stepped } ? TextureFilter.Linear : TextureFilter.Nearest;
        (picture.FileName, picture.TextureType, picture.TextureCombineMode) = (name, TextureType.Bitmap, TextureCombineMode.Modulate);
        (picture.Enabled, picture.ApplyUvwTransform, picture.TreatAsLinear) = (true, true, false);
        (picture.MinFilter, picture.MagFilter) = (filter, filter);
        return picture;
    }
}
