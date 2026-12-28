using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Storage.Digests;
using Rasm.Traversals;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialMaps {
    private readonly unsafe struct Evaluating(Action<int, int, Span<Vector4>> row, Vector4* pixels, Rectangle region, Point origin) : IAction {
        public void Invoke(int i) => row(region.Y - origin.Y + i, region.X - origin.X, new Span<Vector4>(pixels + (long)i * region.Width, region.Width));
    }

    private const int BlockTexels = 64;
    private static readonly PixelExtent s_texel = PixelExtent.Validated(1, 1).ThrowIfFail();

    private readonly ImmutableArray<PropertyPlane> _stored;
    private readonly HashSet<int> _stated;
    private readonly material_texel _least;
    private readonly material_texel _most;
    private readonly Func<material_property, LaneRange> _derived;

    public PixelExtent Extent { get; }
    public Rectangle Window { get; }
    public MaterialValues Values { get; }
    public ImmutableArray<PropertyPlane> Planes { get; }
    public MapPlacement Placement { get; init; }
    public Point DisplayOrigin { get; init; }
    public Map<string, string> Fields { get; init; }

    private MaterialMaps(PixelExtent extent, Rectangle window, MaterialValues values, Seq<PropertyPlane> planes, MapPlacement placement) {
        Seq<PropertyPlane> stored = planes.Filter(static plane => !plane.Channel.Derived).Strict();
        (Extent, Window, Placement) = (extent, window, placement);
        Planes = [.. planes.OrderBy(static plane => plane.Channel.Property)];
        Values = stored.Fold(values, static (held, plane) => held.Without(plane.Channel.Property));
        HashSet<int> stated = Values.Lanes.TryAddRange(stored.Bind(static plane => toSeq(plane.Channel.Property.Lanes)));
        bool raised = stated.Contains((int)material_property.height) && !stated.Contains((int)material_property.coat_height);
        _stated = raised ? stated.Add((int)material_property.coat_height) : stated;
        _stored = [.. stored, .. stored.Find(plane => raised && plane.Channel.Property is material_property.height).Map(static plane => plane.Seen(material_property.coat_height.Channel)).ToSeq()];
        (_least, _most) = toSeq(_stored).Fold((Least: Values.Texel, Most: Values.Texel), static (held, plane) =>
            (held.Least.With(plane.Channel.Property, plane.Range.Least), held.Most.With(plane.Channel.Property, plane.Range.Most)));
        _derived = memoUnsafe<material_property, LaneRange>(property => Range(property, [], static (_, value) => value));
    }

    public Option<UnitsNet.Length> Pitch => Placement switch {
        MapPlacement.Tile tile => tile.Width.Map(width => width / Extent.Width),
        MapPlacement.Unwrapped map => map.Pitch,
        MapPlacement.Constant => None,
    };

    // --- [CREATION]

    public static Fin<MaterialMaps> Of(MaterialValues values, Seq<PropertyPlane> planes = default) {
        Seq<PropertyPlane> held = planes.Strict();
        return from unique in Fault.Unless(held.Map(static plane => plane.Channel.Property).Distinct().Count == held.Count, ImagingReason.Repeated, held.Map(static plane => plane.Channel.Name))
               from aligned in Fault.Unless(held.Map(static plane => (plane.Window, plane.Extent)).Distinct().Count <= 1, ImagingReason.Mismatch, held.Map(static plane => plane.Window))
               let maps = held.Head.Match(
                   Some: first => Assembled(first.Extent, first.Window, values, held, new MapPlacement.Tile()),
                   None: () => new MaterialMaps(s_texel, new Rectangle(0, 0, 1, 1), values, [], new MapPlacement.Constant()))
               from valid in maps.Values.Texel.Validated()
               select maps;
    }

    public static Fin<MaterialMaps> Of(PixelExtent extent, Rectangle window, Seq<material_property> properties, Func<int, material_texel> texel) {
        ImmutableArray<MaterialChannel> channels = [.. properties.Distinct().Map(static property => property.Channel)];
        return Fault.Unless(!channels.IsEmpty && window is { Width: > 0, Height: > 0 }, ImagingReason.NoSamples, (window, properties)).Bind(valid => {
            ImmutableArray<LaneRange> ranges = ParallelEnumerable.Range(0, window.Height).Select(Measured)
                .Aggregate(static (held, next) => [.. held.Zip(next, static (range, more) => range.Joined(more))]);
            Seq<PropertyPlane> planes = toSeq(channels).Map((channel, index) => PropertyPlane.Of(channel, extent, window, ranges[index])).Strict();
            _ = Parallel.For(0, window.Height, row => Formed(row, (left, index, values) => planes[index].Write(row, left, values)));
            return Of(MaterialValues.Empty, planes);
        });

        ImmutableArray<LaneRange> Measured(int row) {
            Option<LaneRange>[] ranges = new Option<LaneRange>[channels.Length];
            Formed(row, (_, index, values) => ranges[index] = Some(ranges[index].Fold(LaneRange.Of(MemoryMarshal.Cast<Vector4, float>(values), 4), static (next, held) => held.Joined(next))));
            return [.. toSeq(ranges).Somes()];
        }

        void Formed(int row, Action<int, int, ReadOnlySpan<Vector4>> take) {
            using SpanOwner<Vector4> values = SpanOwner<Vector4>.Allocate(channels.Length * BlockTexels);
            for (int left = 0; left < window.Width; left += BlockTexels) {
                int count = int.Min(BlockTexels, window.Width - left);
                for (int at = 0; at < count; at++) {
                    material_texel formed = texel((row * window.Width) + left + at);
                    for (int index = 0; index < channels.Length; index++)
                        values.Span[(index * BlockTexels) + at] = formed.Values(channels[index].Property);
                }

                for (int index = 0; index < channels.Length; index++)
                    take(left, index, values.Span.Slice(index * BlockTexels, count));
            }
        }
    }

    private static MaterialMaps Assembled(PixelExtent extent, Rectangle window, MaterialValues values, Seq<PropertyPlane> planes, MapPlacement placement) {
        (Seq<PropertyPlane> constant, Seq<PropertyPlane> varying) = toSeq(planes.GroupBy(static plane => Widest(plane.Channel).Property))
            .Bind(group => Whole(group.Key.Channel, values, toSeq(group).Strict())).Strict().Partition(static plane => plane.Range.IsConstant && !plane.Channel.Derived);
        return new(extent, window, constant.Fold(values, static (held, plane) => held.With(plane.Channel.Property, plane.Range)), varying.Strict(), placement);
    }

    private static MaterialChannel Widest(MaterialChannel channel) => material_texel.Stored.Find(wider => wider.Covers(channel)).IfNone(channel);

    private static Seq<PropertyPlane> Whole(MaterialChannel channel, MaterialValues values, Seq<PropertyPlane> planes) {
        bool known = channel.Property.Lanes.All(lane => values.Lanes.Contains(lane) || planes.Exists(plane => plane.Channel.Property.Lanes.Contains(lane)));
        return known && planes.Exists(plane => plane.Channel.Property != channel.Property) ? [Overlaid(toSeq(planes.OrderByDescending(static plane => plane.Channel.Lanes)).Strict())] : planes;

        PropertyPlane Overlaid(Seq<PropertyPlane> layers) {
            Vector4 below = values.Texel.Values(channel.Property);
            return PropertyPlane.Of(channel, layers[0].Extent, layers[0].Window, (row, line) => {
                line.Fill(below);
                foreach (PropertyPlane layer in layers)
                    layer.Read(row, 0, line, (int)(layer.Channel.Property - channel.Property));
            }, layers.Fold(new LaneRange(below, below), (held, layer) => held.Under(layer.Range, (int)(layer.Channel.Property - channel.Property), layer.Channel.Lanes)));
        }
    }

    // --- [JOINING]

    public static IO<MaterialMaps> Joined(PixelExtent extent, Seq<Rectangle> windows, Func<Rectangle, IO<MaterialMaps>> form) {
        return from area in IO.lift(Covered(extent, windows))
               from joined in windows.AsEnumerable().FoldM((Done: Seq<Rectangle>(), Maps: Option<MaterialMaps>.None), (held, window) => Added(area, held, window))
               from maps in IO.lift(joined.Maps.ToFin(Fault.Of(ImagingReason.NoSamples, windows)))
               select maps;

        IO<(Seq<Rectangle> Done, Option<MaterialMaps> Maps)> Added(Rectangle area, (Seq<Rectangle> Done, Option<MaterialMaps> Maps) held, Rectangle window)
            => (from next in form(window)
                from placed in IO.lift(Fault.Unless((next.Extent, next.Window) == (extent, window), ImagingReason.Mismatch, (next.Extent, next.Window, window)))
                from maps in IO.lift(() => held.Maps.IfNone(next).Joined(area, held.Done, next))
                select (Done: held.Done.Add(window), Maps: Some(maps))).Bracket();
    }

    private static Fin<Rectangle> Covered(PixelExtent extent, Seq<Rectangle> windows) {
        Rectangle area = windows.Fold(windows.Head.IfNone(Rectangle.Empty), static (held, window) => Rectangle.Union(held, window));
        return from within in Fault.Unless(!windows.IsEmpty && windows.ForAll(window => window is { Width: > 0, Height: > 0 } && new Rectangle(0, 0, extent.Width, extent.Height).Contains(window)),
                   ImagingReason.Range, (extent, windows))
               from apart in Fault.Unless(windows.Map(static (window, index) => (Window: window, Index: index)).ForAll(row => !windows.Skip(row.Index + 1).Exists(row.Window.IntersectsWith)),
                   ImagingReason.Repeated, windows)
               from whole in Fault.Unless(windows.Sum(static window => (long)window.Width * window.Height) == (long)area.Width * area.Height, ImagingReason.Missing, (area, windows))
               select area;
    }

    private Fin<MaterialMaps> Joined(Rectangle area, Seq<Rectangle> done, MaterialMaps next) {
        Seq<material_property> varying = (toSeq(Planes) + toSeq(next.Planes)).Map(static plane => plane.Channel.Property).Distinct().Strict();
        Seq<material_property> missing = varying.Filter(property => !Holds(property) || !next.Holds(property)).Strict();
        return from placed in Fault.Unless(Placement == next.Placement, ImagingReason.Mismatch, (Placement, next.Placement))
               from known in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, (next.Window, missing))
               let shared = (varying + Values.Properties + next.Values.Properties).Distinct().Filter(property => Holds(property) && next.Holds(property)).Strict()
               select Assembled(Extent, area, Values.Shared(next.Values), shared.Map(Merged).Strict(), Placement) with { DisplayOrigin = DisplayOrigin, Fields = Fields };

        PropertyPlane Merged(material_property property) {
            Memory2D<float> held = toSeq(Planes).Find(plane => !done.IsEmpty && plane.Channel.Property == property).Map(static plane => plane.Storage).IfNone(default(Memory2D<float>));
            PropertyPlane merged = PropertyPlane.Of(property.Channel, Extent, area, Range(property).Joined(next.Range(property)), held);
            _ = held.IsEmpty ? done.Iter(window => Covering(property).CopyTo(merged, window)) : unit;
            next.Covering(property).CopyTo(merged, next.Window);
            return merged;
        }
    }

    [Description("Finished maps side by side on a larger raster, each in its window, which maps without a plane fill evenly. Where none lies a property takes the mean of the parts, as a far view averages it in, and an identity names nothing")]
    public static Fin<MaterialMaps> Laid(PixelExtent extent, MapPlacement placement, Seq<(Rectangle Window, MaterialMaps Part)> parts) {
        Seq<(Rectangle Window, MaterialMaps Part)> laid = parts.Strict();
        Rectangle whole = new(0, 0, extent.Width, extent.Height);
        Seq<material_property> varying = laid.Bind(static row => toSeq(row.Part.Planes).Map(static plane => plane.Channel.Property)).Distinct().Strict();
        Seq<material_property> missing = varying.Filter(property => laid.Exists(row => !row.Part.Holds(property))).Strict();
        return from first in laid.Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(parts)))
               from within in Fault.Unless(laid.ForAll(row => row.Window is { Width: > 0, Height: > 0 } && whole.Contains(row.Window)), ImagingReason.Range, (extent, laid.Map(static row => row.Window)))
               from sized in Fault.Unless(laid.ForAll(static row => row.Part.Planes.IsEmpty || row.Part.Window.Size == row.Window.Size), ImagingReason.Mismatch, laid.Map(static row => (row.Window, row.Part.Window)))
               from apart in Fault.Unless(laid.Map(static (row, index) => (row.Window, Index: index)).ForAll(row => !laid.Skip(row.Index + 1).Exists(other => row.Window.IntersectsWith(other.Window))),
                   ImagingReason.Repeated, laid.Map(static row => row.Window))
               from known in Fault.Unless(missing.IsEmpty, ImagingReason.Missing, missing)
               let shared = (varying + laid.Bind(static row => row.Part.Values.Properties)).Distinct().Filter(property => laid.ForAll(row => row.Part.Holds(property))).Strict()
               select Assembled(extent, whole, laid.Tail.Fold(first.Part.Values, static (held, row) => held.Shared(row.Part.Values)), shared.Map(Merged).Strict(), placement);

        PropertyPlane Merged(material_property property) {
            Seq<PropertyPlane> faces = laid.Map(row => row.Part.Plane(property).Map(plane => plane.At(extent, row.Window.Location))
                .IfNone(() => PropertyPlane.Of(property.Channel, extent, row.Window, row.Part.Range(property)))).Strict();
            LaneRange range = faces.Tail.Fold(faces[0].Range, static (held, face) => held.Joined(face.Range));
            Vector4 between = property.Channel.Transform is material_transform.identity ? Vector4.Zero
                : faces.Fold(Vector4.Zero, static (sum, face) => sum + ((float)face.Window.Width * face.Window.Height * face.Mean)) / faces.Sum(static face => (float)face.Window.Width * face.Window.Height);
            PropertyPlane merged = PropertyPlane.Of(property.Channel, extent, whole, range.IsConstant ? range : range.Joined(new LaneRange(between, between)));
            merged.Fill(between);
            _ = faces.Iter(face => face.CopyTo(merged, face.Window));
            return merged;
        }
    }

    private PropertyPlane Covering(material_property property) => Plane(property).IfNone(() => PropertyPlane.Of(property.Channel, Extent, Window, Range(property)));

    // --- [STATEMENTS]

    public bool States(material_property property) => Holds(property) || (property.Channel.Derived && property.Sources.ForAll(Holds));

    public Option<float> Constant(material_property property, int lane)
        => States(property) || _stated.Contains((int)property + lane) ? Range(property).Constant(lane) : None;

    public Option<PropertyPlane> Plane(material_property property)
        => toSeq(property.Channel.Derived ? Planes : _stored).Find(plane => plane.Channel.Property == property)
            || toSeq(_stored).Find(plane => plane.Channel.Covers(property.Channel)).Map(plane => plane.Seen(property.Channel, (int)(property - plane.Channel.Property)));

    public LaneRange Range(material_property property)
        => property.Channel.Derived ? Plane(property).Map(static plane => plane.Range).IfNone(() => _derived(property)) : LaneRange.Of(property, _least, _most);

    private bool Holds(material_property property) => property.Channel.Derived ? Plane(property).IsSome : property.Lanes.All(_stated.Contains);

    // --- [SAMPLES]

    public Option<material_texel> Sample(Point texel)
        => Window.Contains(texel) ? Some(toSeq(_stored).Fold(Values.Texel, (held, plane) => held.With(plane.Channel.Property, plane[Index(texel)]))) : None;

    public Option<Vector4> Sample(Point texel, material_property property)
        => Window.Contains(texel) ? Plane(property).Map(plane => plane[Index(texel)]) || Sample(texel).Map(sample => sample.Values(property)) : None;

    private int Index(Point texel) => ((texel.Y - Window.Y) * Window.Width) + texel.X - Window.X;

    // --- [EVALUATION]

    public PixelStream Stream(material_property property) => Stream(new PixelContent.Values(), property, [], static (_, value) => value);

    public PixelStream Stream(PixelContent content, material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        Action<int, int, Span<Vector4>> row = Rows(input, others, value);
        return new(Extent, Window, content, region => IO.lift(() => Framed(region, content, row)));
    }

    public Fin<PixelFrame> Evaluate(PixelContent content, material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value, bool compact = false)
        => compact && Sources(input, others).IsEmpty ? PixelFrame.Row([value(Values.Texel, Values.Texel.Values(input))], content) : Framed(Window, content, Rows(input, others, value));

    public LaneRange Range(material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        if (Sources(input, others).IsEmpty) {
            Vector4 constant = value(Values.Texel, Values.Texel.Values(input));
            return new(constant, constant);
        }

        Action<int, int, Span<Vector4>> evaluated = Rows(input, others, value);
        return LaneRange.Measured(Window.Height, row => {
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(Window.Width);
            evaluated(row, 0, line.Span);
            return LaneRange.Of(MemoryMarshal.Cast<Vector4, float>(line.Span), 4);
        });
    }

    private Seq<PropertyPlane> Sources(material_property input, Seq<material_property> others) {
        Option<PropertyPlane> given = Given(input);
        HashSet<int> lanes = toHashSet((given.IsSome ? others : input.Cons(others)).Bind(static property => property.Sources).Bind(static source => toSeq(source.Lanes)));
        return given.ToSeq() + toSeq(_stored).Filter(plane => plane.Channel.Property.Lanes.Any(lanes.Contains)).Strict();
    }

    private Option<PropertyPlane> Given(material_property property) => property.Channel.Derived ? Plane(property) : None;

    private Action<int, int, Span<Vector4>> Rows(material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        ImmutableArray<PropertyPlane> planes = [.. Sources(input, others).Filter(static plane => !plane.Channel.Derived)];
        Action<int, int, ReadOnlySpan<material_texel>, Span<Vector4>> signal = Given(input).Match<Action<int, int, ReadOnlySpan<material_texel>, Span<Vector4>>>(
            Some: static plane => (row, left, _, values) => plane.Read(row, left, values),
            None: () => (_, _, texels, values) => {
                for (int at = 0; at < texels.Length; at++)
                    values[at] = texels[at].Values(input);
            });
        return (row, left, values) => {
            using SpanOwner<material_texel> texels = SpanOwner<material_texel>.Allocate(BlockTexels);
            using SpanOwner<Vector4> signals = SpanOwner<Vector4>.Allocate(BlockTexels, AllocationMode.Clear);
            for (int start = 0; start < values.Length; start += BlockTexels) {
                Span<material_texel> block = texels.Span[..int.Min(BlockTexels, values.Length - start)];
                block.Fill(Values.Texel);
                foreach (PropertyPlane plane in planes)
                    plane.Scatter(row, left + start, block);
                signal(row, left + start, block, signals.Span[..block.Length]);
                for (int at = 0; at < block.Length; at++)
                    values[start + at] = value(block[at], signals.Span[at]);
            }
        };
    }

    private Fin<PixelFrame> Framed(Rectangle region, PixelContent content, Action<int, int, Span<Vector4>> row)
        => PixelExtent.Validated(region.Width, region.Height).Bind(size => Try.lift(() => new PixelFrame(region.Location, size, Extent, content, block => {
            unsafe {
                fixed (float* pixels = block)
                    ParallelHelper.For(0, region.Height, new Evaluating(row, (Vector4*)pixels, region, Window.Location));
            }
        })).Run());

    // --- [DERIVATIONS]

    public Fin<MaterialMaps> Stored {
        get {
            Seq<PropertyPlane> given = toSeq(Planes).Filter(static plane => plane.Channel.Derived).Strict();
            Seq<PropertyPlane> lowered = toSeq(given.Bind(static plane => MaterialTexels.Derivations[plane.Channel.Property].Inverse.Map(row => (Derived: plane.Channel.Property, row.Property, row.Value)))
                .Filter(row => Plane(row.Property).IsNone && (row.Property is not material_property.conductor || States(material_property.base_metalness)))
                .DistinctBy(static row => row.Property)).Map(row => {
                    Action<int, int, Span<Vector4>> evaluated = Rows(row.Derived, row.Derived.Sources, row.Value);
                    return PropertyPlane.Of(row.Property.Channel, Extent, Window, (index, line) => evaluated(index, 0, line));
                }).Strict();
            return given.IsEmpty ? this
                : Of(Values, toSeq(Planes).Filter(static plane => !plane.Channel.Derived) + lowered).Map(stored => stored with { Placement = Placement, DisplayOrigin = DisplayOrigin, Fields = Fields });
        }
    }

    public Fin<MaterialMaps> At(UnitsNet.Length width)
        => Placement switch {
            MapPlacement.Tile tile => tile.Width.Fold(this, (_, held) => Scaled((float)(width.Meters / held.Meters))) with { Placement = tile with { Width = Some(width) } },
            MapPlacement.Unwrapped { Pitch: { IsSome: true } pitch } map => pitch.Fold(this, (_, held) => Scaled((float)(width.Meters / (held.Meters * Extent.Width))))
                with { Placement = map with { Pitch = Some(width / Extent.Width) } },
            MapPlacement.Unwrapped or MapPlacement.Constant => Fault.Of(ImagingReason.Unsupported, Placement),
        };

    private MaterialMaps Scaled(float factor) {
        return new(Extent, Window, material_texel.Stored.Fold(Values, (held, channel) => held.Mapped(channel.Property, value => Sized(channel, value))),
            toSeq(Planes).Map(plane => Power(plane.Channel) is 0 ? plane : plane.Mapped(value => Sized(plane.Channel, value))).Strict(), Placement) { DisplayOrigin = DisplayOrigin, Fields = Fields };

        static int Power(MaterialChannel channel) => channel.Unit switch {
            parameter_unit.meter => 1,
            parameter_unit.per_meter => -1,
            parameter_unit.per_square_meter => -2,
            _ => 0,
        };

        Vector4 Sized(MaterialChannel channel, Vector4 value)
            => Vector4.ConditionalSelect(Vector4.Equals(Vector4.Abs(value), new Vector4(float.MaxValue)), value, value * float.Pow(factor, Power(channel)));
    }

    public XxHash128 Digest(XxHash128 hash)
        => hash.Integer(Extent.Width).Integer(Extent.Height).Integer(Window.X).Integer(Window.Y).Integer(Window.Width).Integer(Window.Height)
            .Bytes(MemoryMarshal.AsBytes([Values.Texel])).Rows(toSeq(Values.Lanes.Order()), static (held, lane) => held.Integer(lane))
            .Rows(toSeq(Planes), static (held, plane) => plane.Digest(held.Integer((int)plane.Channel.Property)));

    // --- [PICTURES]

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

    internal static Func<int, Vector4> Resized(PixelFrame picture, PixelExtent size, (WrapMode Across, WrapMode Down) edges, bool blended = true) {
        Vector2 ratio = new((float)picture.Size.Width / size.Width, (float)picture.Size.Height / size.Height);
        (Func<int, int> across, Func<int, int> down) = (Folded(edges.Across, picture.Size.Width), Folded(edges.Down, picture.Size.Height));
        return (picture.Size == size, blended) switch {
            (true, _) => index => picture[index],
            (false, false) => index => {
                Vector2 at = Center(index);
                return At((int)at.X, (int)at.Y);
            },
            (false, true) => index => {
                Vector2 at = Center(index) - new Vector2(0.5f);
                (int x, int y) = ((int)float.Floor(at.X), (int)float.Floor(at.Y));
                (float right, float below) = (at.X - x, at.Y - y);
                return Vector4.Lerp(Vector4.Lerp(At(x, y), At(x + 1, y), right), Vector4.Lerp(At(x, y + 1), At(x + 1, y + 1), right), below);
            },
        };

        Vector2 Center(int index) {
            (int row, int column) = int.DivRem(index, size.Width);
            return (new Vector2(column, row) + new Vector2(0.5f)) * ratio;
        }

        Vector4 At(int x, int y) => picture[(down(y) * picture.Size.Width) + across(x)];

        static Func<int, int> Folded(WrapMode mode, int size) => mode.Switch<int, Func<int, int>>(size,
            black: static size => at => int.Clamp(at, 0, size - 1),
            clamp: static size => at => int.Clamp(at, 0, size - 1),
            periodic: static size => at => ((at % size) + size) % size,
            mirror: static size => at => (((at % (2 * size)) + (2 * size)) % (2 * size)) switch { var turn when turn >= size => (2 * size) - 1 - turn, var turn => turn });
    }
}
