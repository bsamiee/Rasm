using System.Drawing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Materials.Interchange;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialMaps {
    private static readonly Seq<(MaterialChannel Parent, MaterialChannel Part)> s_parts = material_texel.Stored.Bind(parent =>
        toSeq(MaterialListing.Current.Channels).Filter(parent.Covers).Map(part => (parent, part))).Strict();

    private readonly MaterialValues _values;
    public material_texel Uniform => _values.Texel;
    public Seq<MaterialChannel> Constants { get; }
    public ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> Planes { get; }
    public Point DisplayOrigin { get; init; }
    public UnitsNet.Length Span { get; init; }
    public (WrapMode Across, WrapMode Down) Edges { get; init; } = (WrapMode.Periodic, WrapMode.Periodic);
    public Option<string> UvMap { get; init; }
    public Map<string, string> Fields { get; init; }

    private readonly ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> _stored;

    private MaterialMaps(MaterialValues values, ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> planes) {
        (_values, Planes) = (values, planes);
        _stored = [.. planes.Where(static plane => !plane.Channel.Derived)];
        Seq<MaterialChannel> constants = values.Properties.Distinct().Map(static property => property.Channel).Strict();
        Constants = constants.Filter(channel => !channel.Derived && !constants.Exists(wider => wider.Covers(channel))).Strict();
    }

    public PixelExtent Extent => Planes[0].Pixels.Extent;
    public Rectangle Window => Planes[0].Pixels.Window;
    public UnitsNet.Length Pitch => Span / Extent.Width;
    public UnitsNet.Length Depth => Pitch * Extent.Height;

    internal static (MaterialValues Values, Seq<(material_property Property, PixelFrame Pixels)> Planes) Collected(
        (MaterialValues Values, Seq<(material_property Property, PixelFrame Pixels)> Planes) held, (material_property Property, PixelFrame Pixels) plane) {
        PixelExtent size = plane.Pixels.Size;
        MaterialValues values = held.Values.Measured(plane.Property, size.Width, () => plane.Pixels.Block.AsSpan2D(size.Height, size.Width * 4));
        return (values, held.Planes switch {
            [] => [plane],
            _ when values.Includes(plane.Property) => held.Planes,
            [var first] when held.Values.Includes(first.Property) => [plane],
            _ => held.Planes.Add(plane),
        });
    }

    public static Fin<MaterialMaps> Of(material_texel uniform, HashMap<material_property, PixelFrame> planes = default)
        => Of(MaterialValues.Of(uniform, toHashSet(planes.Keys)), planes);

    public static Fin<MaterialMaps> Of(MaterialValues uniform, HashMap<material_property, PixelFrame> planes = default)
        => from valid in uniform.Texel.Validated()
           from images in planes.IsEmpty
               ? uniform.Properties.Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(planes))).Bind(property =>
                   PixelFrame.Row([valid.Values(property)], new PixelContent.Values()).Map(frame => HashMap((property, frame))))
               : planes
           let first = images.Values.First()
           from aligned in Fault.Unless(toSeq(images.Values).ForAll(plane => (plane.Window, plane.Extent) == (first.Window, first.Extent)),
               ImagingReason.Mismatch, images.Map(static plane => plane.Window))
           let coated = images.ContainsKey(material_property.coat_height) || uniform.Includes(material_property.coat_height)
           let raised = images.Find(material_property.height).Filter(_ => !coated).Fold(images, static (held, height) => held.Add(material_property.coat_height, height))
           let values = (!coated && uniform.Includes(material_property.height)) switch {
               true => uniform with { Texel = valid with { coat_height = valid.height }, Properties = uniform.Properties.Add(material_property.coat_height) },
               false => uniform,
           }
           let samples = raised.Map(static (property, pixels) => Measured(pixels, property.Channel.Color))
           let merged = s_parts.Fold((Values: values, Planes: samples), Overlay)
           select new MaterialMaps(merged.Values, [.. toSeq(merged.Planes.Map(static (property, pixels) => (property.Channel, Pixels: pixels)).Values)
               .OrderBy(static plane => plane.Channel.Property)]);

    private static (MaterialValues Values, HashMap<material_property, PixelFrame> Planes) Overlay(
        (MaterialValues Values, HashMap<material_property, PixelFrame> Planes) maps, (MaterialChannel Parent, MaterialChannel Part) channels) {
        (MaterialChannel parent, MaterialChannel part) = channels;
        Option<PixelFrame> whole = maps.Planes.Find(parent.Property);
        Option<PixelFrame> fragment = maps.Planes.Find(part.Property);
        return (whole || fragment).Filter(_ => (whole.IsSome || maps.Values.Includes(parent.Property)) && (fragment.IsSome || maps.Values.Includes(part.Property)))
            .Map(size => (
                maps.Values with { Properties = maps.Values.Properties.Filter(property => property != parent.Property && property != part.Property).Strict() },
                maps.Planes.Remove(part.Property).AddOrUpdate(parent.Property, Combined(size)))).IfNone(maps);

        PixelFrame Combined(PixelFrame size) {
            Func<int, Vector4> background = Source(whole, parent.Property);
            Func<int, Vector4> foreground = Source(fragment, part.Property);
            int offset = (int)part.Property - (int)parent.Property;
            return size.Sampled(new PixelContent.Values(), index => {
                Vector4 value = background(index);
                Vector4 overlay = foreground(index);
                MemoryMarshal.CreateReadOnlySpan(in overlay.X, part.Lanes).CopyTo(MemoryMarshal.CreateSpan(ref value.X, 4)[offset..]);
                return value;
            });
        }

        Func<int, Vector4> Source(Option<PixelFrame> samples, material_property property)
            => samples.Match<Func<int, Vector4>>(
                Some: frame => index => frame[index],
                None: () => {
                    Vector4 value = maps.Values.Texel.Values(property);
                    return _ => value;
                });
    }

    internal static PixelFrame Measured(PixelFrame pixels, bool color, Option<ColorEncoding> fallback = default) {
        PixelFrame straight = color ? pixels.Straight : pixels;
        ColorEncoding linear = ColorMetadata.LinearSrgb.Encoding;
        return (straight.Content.Encoding || fallback).Filter(stated => color && stated != linear).Match(
            Some: stated => straight.Map(new PixelContent.Values(), stated.Transform(linear)),
            None: () => straight switch {
                { UInt32Samples.IsSome: true } => straight.Map(new PixelContent.Values(), identity),
                { Content: PixelContent.Values } => straight,
                _ => straight.As(new PixelContent.Values()),
            });
    }

    public Option<PixelFrame> Plane(material_property property) => toSeq(Planes).Find(plane => plane.Channel.Property == property).Map(static plane => plane.Pixels);

    internal Option<Vector4> Constant(MaterialChannel channel)
        => Constants.Find(held => held.Property == channel.Property || (held.Covers(channel) && Plane(channel.Property).IsNone)).Map(_ => Uniform.Values(channel.Property));

    internal Option<float> Constant(MaterialChannel channel, int lane)
        => channel.Derived switch {
            true => None,
            false when _values.Components.Contains((int)channel.Property + lane) => Uniform.Values(channel.Property)[lane],
            false => Constant(channel).Map(value => value[lane]),
        };

    internal Seq<(TextureLane Lane, float Value)> Components => _values.Omitted(toSeq(Planes).Map(static plane => plane.Channel.Property));

    internal Option<(PixelFrame Pixels, int Offset)> Samples(MaterialChannel channel)
        => Plane(channel.Property).Map(static pixels => (Pixels: pixels, Offset: 0)) || toSeq(_stored).Find(plane => plane.Channel.Covers(channel))
            .Map(plane => (plane.Pixels, Offset: (int)channel.Property - (int)plane.Channel.Property));

    public Option<material_texel> Sample(Point texel)
        => Window.Contains(texel) switch {
            true => Some(Texel((texel.Y - Window.Y) * Window.Width + texel.X - Window.X, Uniform, _stored)),
            false => None,
        };

    public Option<Vector4> Sample(Point texel, material_property property)
        => Plane(property).Filter(_ => property.Channel.Derived && Window.Contains(texel))
            .Map(frame => MaterialTexels.Padded(frame.Block.Slice(4 * ((texel.Y - Window.Y) * Window.Width + texel.X - Window.X), property.Channel.Lanes)))
            || Sample(texel).Map(sample => sample.Values(property));

    public PixelFrame Evaluate(PixelContent content, Func<material_texel, Vector4> value) => Evaluate(content, _stored, (texel, _) => value(texel));

    public PixelFrame Evaluate(PixelContent content, Seq<material_property> properties, Func<material_texel, Vector4> value)
        => Evaluate(content, Sources(properties), (texel, _) => value(texel));

    public Fin<PixelFrame> Evaluate(PixelContent content, material_property input, Seq<material_property> properties, Func<material_texel, Vector4, Vector4> value, bool compact = false) {
        Option<PixelFrame> direct = Plane(input).Filter(_ => input.Channel.Derived);
        ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> planes = Sources(input.Cons(properties));
        bool constant = planes.All(plane => _values.Includes(plane.Channel.Property));
        return direct.Match(
            Some: frame => constant ? frame.Map(content, signal => value(Uniform, signal))
                : Evaluate(content, planes, (texel, i) => value(texel, frame[i])),
            None: () => compact && constant ? PixelFrame.Row([value(Uniform, Uniform.Values(input))], content)
                : Evaluate(content, planes, (texel, _) => value(texel, texel.Values(input))));
    }

    private ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> Sources(Seq<material_property> properties) {
        Seq<material_property> required = properties.Bind(static property => property.Sources).Distinct().Strict();
        return [.. _stored.Where(plane => required.Exists(property =>
            plane.Channel.Property == property || plane.Channel.Covers(property.Channel) || property.Channel.Covers(plane.Channel)))];
    }

    private PixelFrame Evaluate(PixelContent content, ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> planes, Func<material_texel, int, Vector4> value)
        => Planes[0].Pixels.Sampled(content, index => value(Texel(index, Uniform, planes), index));

    private static material_texel Texel(int index, material_texel texel, ImmutableArray<(MaterialChannel Channel, PixelFrame Pixels)> planes) {
        foreach ((MaterialChannel channel, PixelFrame pixels) in planes.AsSpan())
            pixels.Block.Slice(4 * index, channel.Lanes).CopyTo(MaterialTexels.At(ref texel, channel));

        return texel;
    }
}
