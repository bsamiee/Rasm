using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialMaps {
    private readonly struct Evaluating(MaterialMaps maps, Func<material_texel, Vector4> value, Vector4[] pixels) : IAction {
        public void Invoke(int i) => pixels[i] = value(maps.Texel(i));
    }

    private readonly ImmutableArray<(material_property Property, PixelFrame Pixels)> _planes;

    public material_texel Uniform { get; }
    public Point DisplayOrigin { get; init; }

    private MaterialMaps(material_texel uniform, ImmutableArray<(material_property Property, PixelFrame Pixels)> planes) => (Uniform, _planes) = (uniform, planes);

    public Seq<(material_property Property, PixelFrame Pixels)> Planes => toSeq(_planes);
    public PixelExtent Extent => _planes[0].Pixels.Extent;
    public Rectangle Window => _planes[0].Pixels.Window;

    public static Fin<MaterialMaps> Of(material_texel uniform, HashMap<material_property, PixelFrame> planes)
        => from first in planes.Values.ToSeq().Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(planes)))
           from valid in uniform.Validated()
           from aligned in Fault.Unless(planes.Values.ForAll(plane => (plane.Window, plane.Extent) == (first.Window, first.Extent)),
               ImagingReason.Mismatch, planes.Map(static plane => plane.Window))
           let raised = planes.Find(material_property.coat_height).IsSome ? planes
               : planes.Find(material_property.height).Fold(planes, static (held, height) => held.Add(material_property.coat_height, height))
           select new MaterialMaps(valid, [.. raised.AsEnumerable().OrderBy(static plane => plane.Key).Select(static plane => (plane.Key, plane.Value.Straight))]);

    public Option<PixelFrame> Plane(material_property property) => Planes.Find(plane => plane.Property == property).Map(static plane => plane.Pixels);

    public Option<material_texel> Sample(Point texel)
        => Window.Contains(texel) ? Some(Texel((texel.Y - Window.Y) * Window.Width + texel.X - Window.X)) : None;

    public PixelFrame Evaluate(PixelContent content, Func<material_texel, Vector4> value) {
        PixelFrame shape = _planes[0].Pixels;
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(shape.Size.Width * shape.Size.Height);
        ParallelHelper.For(0, pixels.Length, new Evaluating(this, value, pixels), 1 << 12);
        return new PixelFrame(shape.Origin, shape.Size, shape.Extent, content, pixels);
    }

    private material_texel Texel(int index) {
        material_texel texel = Uniform;
        foreach ((material_property property, PixelFrame pixels) in _planes.AsSpan())
            texel = property.Channel is { IsStored: true, Lanes: var lanes } ? texel.With(property, pixels.Block.Slice(4 * index, lanes)) : texel;
        return texel;
    }
}
