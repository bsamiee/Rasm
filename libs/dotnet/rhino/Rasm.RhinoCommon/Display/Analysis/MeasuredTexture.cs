using System.Drawing;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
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
        => Enumerable.Range(0, Values.Height).Aggregate(Option<Interval>.None, (held, row) => ColorScale.Spanned(held, Values.Span.GetRowSpan(row), RhinoMath.IsValidSingle));

    // --- [PICTURE]

    public Fin<DisplayImage.Pixels> Picture
        => from filled in Fault.Unless(!Values.IsEmpty, RhinoReason.Missing, nameof(Values))
           from color in Colors.Argb
           select Colored(color);

    private DisplayImage.Pixels Colored(Func<double, int> color) {
        int stride = Values.Width * sizeof(int);
        int missing = Colors.Missing.ToArgb();
        byte[] pixels = GC.AllocateUninitializedArray<byte>(stride * Values.Height);
        _ = Parallel.For(0, Values.Height, row => {
            ReadOnlySpan<float> source = Values.Span.GetRowSpan(row);
            Span<int> target = MemoryMarshal.Cast<byte, int>(pixels.AsSpan(row * stride, stride));
            for (int column = 0; column < source.Length; column++)
                target[column] = RhinoMath.IsValidSingle(source[column]) ? color(source[column]) : missing;
        });
        return new DisplayImage.Pixels(pixels, new Size(Values.Width, Values.Height)) { BottomUp = BottomUp };
    }

    internal Fin<string> Load()
        => Picture.Bind(static picture => picture.Painted).Bind(static picture => {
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
               use(IO.lift(() => Picture.Bind(static picture => picture.Painted))).Bind(static picture => IO.lift(() => Named(picture)).OnMainThread).Bracket(),
               static name => IO.lift(() => ignore(TextureCache.Remove(name))).OnMainThread)
           from shading in Scopes.Acquired(IO.lift(() => WithTexture<DisplayMaterial>(owner: null, name, picture => {
               using Material material = new() { DiffuseColor = Color.White, DisableLighting = true, AlphaTransparency = true };
               return material.SetTexture(picture, TextureType.Bitmap) ? new DisplayMaterial(material) : Fault.Of(RhinoReason.Declined, name);
           })).OnMainThread)
           select new Graphic.Geometry(shading, shapes);

    internal Fin<Unit> Shade(RhinoObject obj, DisplayPipelineAttributes attributes, string name)
        => WithTexture(obj, name, picture => {
            attributes.ShadeVertexColors = false;
            return Calls.Each(Seq(attributes.FrontMaterial, attributes.BackMaterial), (face, index) =>
                WithTextures(toSeq(face.GetTextures()), static textures => textures.Map(static held => held.TextureType).Distinct().Strict())
                    .Traverse(role => Fault.Unless(face.RemoveTexture(role), RhinoReason.Declined, role, index)).As().Bind(_ => {
                        (face.Diffuse, face.DisableLighting, face.Transparency, face.Reflectivity) = (Color.White, true, 0d, 0d);
                        return Fault.Unless(face.SetTexture(picture, TextureType.Bitmap), RhinoReason.Declined, name, index);
                    })).Map(static _ => unit);
        });

    private static T WithTextures<T>(Seq<Texture> textures, Func<Seq<Texture>, T> read) {
        try {
            return read(textures);
        } finally {
            _ = Calls.Disposed(textures);
        }
    }

    private Fin<T> WithTexture<T>(RhinoObject? owner, string name, Func<Texture, Fin<T>> draw) {
        RhinoDoc? document = owner?.Document;
        using Material? worn = FollowsMaterial ? owner?.GetMaterial(frontMaterial: true) : null;
        using SimulatedTexture placement = WithTextures(toSeq(worn?.GetTextures() ?? []), textures => textures.Head.Match(
            Some: like => new SimulatedTexture(document, like),
            None: () => new SimulatedTexture(document) { ProjectionMode = SimulatedTexture.ProjectionModes.MappingChannel, MappingChannel = Channel, Repeating = false }));
        _ = Placement.Iter(place => place(placement));
        using Texture picture = placement.Texture();
        TextureFilter filter = Colors is ColorScale.Continuous { Ramp: not ColorRamp.Stepped } ? TextureFilter.Linear : TextureFilter.Nearest;
        (picture.FileName, picture.TextureType, picture.TextureCombineMode) = (name, TextureType.Bitmap, TextureCombineMode.Modulate);
        (picture.Enabled, picture.ApplyUvwTransform, picture.TreatAsLinear) = (true, true, false);
        (picture.MinFilter, picture.MagFilter) = (filter, filter);
        return draw(picture);
    }
}
