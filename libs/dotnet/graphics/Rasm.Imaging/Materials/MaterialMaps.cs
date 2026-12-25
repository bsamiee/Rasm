using System.Drawing;
using System.Numerics;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialMaps {
    private readonly struct Evaluating(MaterialMaps maps, Func<material_texel, Vector4> value, Vector4[] pixels) : IAction {
        public void Invoke(int i) => pixels[i] = value(maps.Texel(i));
    }

    public material_texel Uniform { get; }
    public ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> Planes { get; }
    public Point DisplayOrigin { get; init; }
    public UnitsNet.Length Span { get; init; }

    private MaterialMaps(material_texel uniform, ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> planes) => (Uniform, Planes) = (uniform, planes);

    public PixelExtent Extent => Planes[0].Pixels.Extent;
    public Rectangle Window => Planes[0].Pixels.Window;

    public static Fin<MaterialMaps> Of(material_texel uniform, HashMap<material_property, PixelFrame> planes)
        => from first in toSeq(planes.Values).Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(planes)))
           from valid in uniform.Validated()
           from aligned in Fault.Unless(toSeq(planes.Values).ForAll(plane => (plane.Window, plane.Extent) == (first.Window, first.Extent)),
               ImagingReason.Mismatch, planes.Map(static plane => plane.Window))
           let raised = planes.Find(material_property.height).Fold(planes, static (held, height) => held.TryAdd(material_property.coat_height, height))
           select new MaterialMaps(valid, [.. toSeq(raised.Map(static (property, pixels) => (property.Channel, Pixels: Measured(property.Channel, pixels))).Values)
               .OrderBy(static plane => plane.Channel.Property)]);

    private static PixelFrame Measured(MaterialChannel channel, PixelFrame pixels) {
        PixelFrame straight = pixels.UInt32Samples.IsSome ? pixels.Map(pixels.Content, identity) : pixels.Straight;
        ColorEncoding linear = ColorMetadata.LinearSrgb.Encoding;
        return straight.Content.Encoding.Filter(stated => channel.Color && stated != linear).Match(
            Some: stated => straight.Map(new PixelContent.Colors(AlphaConvention.Straight, linear), stated.Transform(linear)),
            None: () => straight);
    }

    public Option<PixelFrame> Plane(material_property property) => toSeq(Planes).Find(plane => plane.Channel.Property == property).Map(static plane => plane.Pixels);

    public Option<material_texel> Sample(Point texel)
        => Window.Contains(texel) ? Some(Texel((texel.Y - Window.Y) * Window.Width + texel.X - Window.X)) : None;

    public PixelFrame Evaluate(PixelContent content, Func<material_texel, Vector4> value) {
        PixelFrame shape = Planes[0].Pixels;
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(shape.Size.Width * shape.Size.Height);
        ParallelHelper.For(0, pixels.Length, new Evaluating(this, value, pixels), 1 << 12);
        return new PixelFrame(shape.Origin, shape.Size, shape.Extent, content, pixels);
    }

    private material_texel Texel(int index) {
        material_texel texel = Uniform;
        foreach ((MaterialChannel channel, PixelFrame pixels) in Planes.AsSpan()) {
            if (!channel.Derived)
                pixels.Block.Slice(4 * index, channel.Lanes).CopyTo(MaterialTexels.At(ref texel, channel));
        }

        return texel;
    }
}
