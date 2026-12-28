using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Maps;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialMaps {
    private readonly unsafe struct Evaluating(Action<int, int, Span<Vector4>> line, Vector4* pixels, Rectangle region) : IAction {
        public void Invoke(int i) => line(region.Y + i, region.X, new Span<Vector4>(pixels + (long)i * region.Width, region.Width));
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
    internal Option<MappedLanes> File { get; init; }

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
               from maps in held.Head.Match(
                   Some: first => Even(values, first.Extent, first.Window, new MapPlacement.Tile()).Holding(values, held),
                   None: () => Even(values, s_texel, new Rectangle(0, 0, 1, 1), new MapPlacement.Constant())).Valid
               select maps;
    }

    [Description("A window of a raster for parts to be laid on. It holds these values all over, and those of an unformed surface for what the parts will vary")]
    public static Fin<MaterialMaps> Of(PixelExtent extent, Rectangle window, MapPlacement placement, MaterialValues values, Seq<material_property> varying = default)
        => from within in Fault.Unless(window is { Width: > 0, Height: > 0 } && new Rectangle(0, 0, extent.Width, extent.Height).Contains(window), ImagingReason.Range, (extent, window))
           from maps in Even(values, extent, window, placement).Holding(values, varying.Distinct().Map(property => PropertyPlane.Even(property, extent, window, material_texel.Unformed.Values(property))).Strict()).Valid
           select maps;

    public static Fin<MaterialMaps> Of(PixelExtent extent, Rectangle window, Seq<material_property> properties, Func<int, material_texel> texel) {
        ImmutableArray<material_property> written = [.. properties.Distinct()];
        return Fault.Unless(!written.IsEmpty && window is { Width: > 0, Height: > 0 }, ImagingReason.NoSamples, (window, properties))
            .Bind(_ => Of(MaterialValues.Empty, PropertyPlane.Of(toSeq(written).Map(static property => property.Channel).Strict(), extent, window, Formed)));

        void Formed(int y, int x, Span2D<Vector4> block) {
            for (int at = 0; at < block.Width; at++) {
                material_texel formed = texel(((y - window.Y) * window.Width) + x - window.X + at);
                for (int index = 0; index < written.Length; index++)
                    block[index, at] = formed.Values(written[index]);
            }
        }
    }

    private static MaterialMaps Even(MaterialValues values, PixelExtent extent, Rectangle window, MapPlacement placement) => new(extent, window, values, [], placement);

    private Fin<MaterialMaps> Valid => Values.Texel.Validated().Map(_ => this);

    private MaterialMaps Holding(MaterialValues values, Seq<PropertyPlane> planes) {
        (Seq<PropertyPlane> even, Seq<PropertyPlane> varying) = toSeq(planes.GroupBy(static plane => Widest(plane.Channel).Property))
            .Bind(group => Whole(group.Key.Channel, values, toSeq(group).Strict())).Strict().Partition(static plane => !plane.Channel.Derived && plane.Range.IsConstant);
        return new(Extent, Window, even.Fold(values, static (held, plane) => held.With(plane.Channel.Property, plane.Range)), varying.Strict(), Placement) {
            DisplayOrigin = DisplayOrigin, Fields = Fields, File = File,
        };
    }

    private static MaterialChannel Widest(MaterialChannel channel) => material_texel.Stored.Find(wider => wider.Covers(channel)).IfNone(channel);

    private static Seq<PropertyPlane> Whole(MaterialChannel channel, MaterialValues values, Seq<PropertyPlane> planes) {
        (int first, Seq<PropertyPlane> narrow) = ((int)channel.Property, toSeq(planes.OrderBy(static plane => plane.Channel.Lanes)).Strict());
        return planes.ForAll(plane => plane.Channel.Property == channel.Property) || !channel.Property.Lanes.All(lane => values.Lanes.Contains(lane) || narrow.Exists(plane => plane.Channel.Property.Lanes.Contains(lane)))
            ? planes : [new PropertyPlane(channel, planes[0].Extent, planes[0].Window, [.. Enumerable.Range(0, channel.Lanes).SelectMany(Owned)])];

        Seq<LaneSamples> Owned(int lane)
            => narrow.Find(plane => plane.Channel.Property.Lanes.Contains(first + lane)).Match(
                Some: plane => toSeq(plane.Samples).Filter(held => (int)plane.Channel.Property + held.Lane == first + lane).Map(held => held with { Lane = lane }),
                None: () => [LaneSamples.Even(lane, planes[0].Window, values.Texel.Values(channel.Property)[lane])]);
    }

    // --- [PARTS]

    [Description("These maps with a part of the same raster over them: a window of a larger bake, or a brick that was swapped. What lay under the part goes, nothing is copied, and every range is exact again")]
    public Fin<MaterialMaps> With(MaterialMaps part) {
        Seq<material_property> stated = (Properties + part.Properties).Distinct().Strict();
        Seq<material_property> alone = stated.Filter(property => Holds(property) != part.Holds(property)).Strict();
        MaterialValues shared = Values.Shared(part.Values);
        return from within in Fault.Unless(Extent == part.Extent && Window.Contains(part.Window), ImagingReason.Range, (Extent, Window, part.Extent, part.Window))
               from known in Fault.Unless(alone.IsEmpty, ImagingReason.Missing, (part.Window, alone))
               select Holding(shared, [.. stated.Filter(property => property.Channel.Derived || !shared.Includes(property)).AsParallel().Select(property => Covering(property).With(part.Covering(property)))]);
    }

    [Description("Finished maps side by side on a larger raster, each in its window, which maps without a plane fill evenly. A later one lies over an earlier one. Where none lies a property takes the mean of the parts, as a far view averages it in, the largest number where a part holds it, and an identity names nothing")]
    public static Fin<MaterialMaps> Laid(PixelExtent extent, MapPlacement placement, Seq<(Rectangle Window, MaterialMaps Part)> parts) {
        Seq<MaterialMaps> laid = parts.Map(row => new MaterialMaps(extent, row.Window, row.Part.Values, toSeq(row.Part.Planes).Map(plane => plane.At(extent, row.Window.Location)).Strict(), placement)).Strict();
        return from first in laid.Head.ToFin(Fault.Of(ImagingReason.NoSamples, nameof(parts)))
               from sized in Fault.Unless(parts.ForAll(static row => row.Part.Planes.IsEmpty || row.Part.Window.Size == row.Window.Size), ImagingReason.Mismatch, parts.Map(static row => (row.Window, row.Part.Window)))
               let shared = laid.Tail.Fold(first.Values, static (held, part) => held.Shared(part.Values))
               let whole = new Rectangle(0, 0, extent.Width, extent.Height)
               let ground = Even(shared, extent, whole, placement).Holding(shared, first.Properties.Map(property => PropertyPlane.Even(property, extent, whole, Between(property))).Strict())
               from maps in laid.FoldM(ground, static (held, part) => held.With(part)).As()
               select maps;

        Vector4 Between(material_property property) => property.Channel.Transform is material_transform.identity ? Vector4.Zero : Open(laid.Map(part => part.Covering(property)).Strict());

        static Vector4 Open(Seq<PropertyPlane> faces) {
            LaneRange range = faces.Tail.Fold(faces[0].Range, static (held, face) => held.Joined(face.Range));
            Vector4 mean = faces.Fold(Vector4.Zero, static (sum, face) => sum + ((float)face.Window.Width * face.Window.Height * face.Mean)) / faces.Sum(static face => (float)face.Window.Width * face.Window.Height);
            return Vector4.ConditionalSelect(Vector4.Equals(range.Most, new Vector4(float.MaxValue)), range.Most,
                Vector4.ConditionalSelect(Vector4.Equals(range.Least, new Vector4(-float.MaxValue)), range.Least, mean));
        }
    }

    private PropertyPlane Covering(material_property property) => Plane(property).IfNone(() => PropertyPlane.Even(property, Extent, Window, Values.Texel.Values(property)));

    // --- [STATEMENTS]

    [Description("Properties these maps state, varying or the same everywhere. A part of a wider one is listed where the rest of that one is not stated")]
    public Seq<material_property> Properties => toSeq(Planes).Map(static plane => plane.Channel.Property) + toSeq(MaterialListing.Current.Channels)
        .Filter(channel => !channel.Derived && Values.Includes(channel.Property) && (Widest(channel).Property == channel.Property || !Values.Includes(Widest(channel).Property)))
        .Map(static channel => channel.Property);

    [Description("Whether these maps say what a property is. A derived one needs the property it shows, and no other source that was found to vary and is not held here. A source nobody states is as an unformed surface has it")]
    public bool States(material_property property)
        => Holds(property) || (property.Channel.Derived && MaterialTexels.Derivations[property].Inverse.Head.Exists(row => Holds(row.Property))
            && !property.Sources.Exists(source => source.Lanes.Any(Values.Varying.Contains)));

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

    public PixelStream Stream(material_property property)
        => Holds(property) ? Covering(property).Stream : Stream(new PixelContent.Values(), property, [], static (_, value) => value);

    public PixelStream Stream(PixelContent content, material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        Action<int, int, Span<Vector4>> line = Lines(input, others, value);
        return new(Extent, Window, content, region => IO.lift(() => Framed(region, content, line)));
    }

    public Fin<PixelFrame> Evaluate(PixelContent content, material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value, bool compact = false)
        => compact && Sources(input, others).IsEmpty ? PixelFrame.Row([value(Values.Texel, Values.Texel.Values(input))], content) : Framed(Window, content, Lines(input, others, value));

    public LaneRange Range(material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        if (Sources(input, others).IsEmpty) {
            Vector4 constant = value(Values.Texel, Values.Texel.Values(input));
            return new(constant, constant);
        }

        Action<int, int, Span<Vector4>> evaluated = Lines(input, others, value);
        return ParallelEnumerable.Range(Window.Y, Window.Height).Select(y => {
            using SpanOwner<Vector4> line = SpanOwner<Vector4>.Allocate(Window.Width);
            evaluated(y, Window.X, line.Span);
            return LaneRange.Of(line.Span);
        }).Aggregate(static (held, next) => held.Joined(next));
    }

    private Seq<PropertyPlane> Sources(material_property input, Seq<material_property> others) {
        Option<PropertyPlane> given = Given(input);
        HashSet<int> lanes = toHashSet((given.IsSome ? others : input.Cons(others)).Bind(static property => property.Sources).Bind(static source => toSeq(source.Lanes)));
        return given.ToSeq() + toSeq(_stored).Filter(plane => plane.Channel.Property.Lanes.Any(lanes.Contains)).Strict();
    }

    private Option<PropertyPlane> Given(material_property property) => property.Channel.Derived ? Plane(property) : None;

    private Action<int, int, Span<Vector4>> Lines(material_property input, Seq<material_property> others, Func<material_texel, Vector4, Vector4> value) {
        ImmutableArray<LaneSamples> given = Given(input).Map(static plane => plane.Samples).IfNone([]);
        ImmutableArray<LaneSamples> held = [.. Sources(input, others).Filter(static plane => !plane.Channel.Derived)
            .Bind(static plane => toSeq(plane.Samples).Map(samples => samples with { Lane = (int)plane.Channel.Property + samples.Lane }))];
        return (y, x, values) => {
            ImmutableArray<LaneSamples> crossed = [.. held.Where(samples => samples.Crosses(y))];
            using SpanOwner<material_texel> texels = SpanOwner<material_texel>.Allocate(BlockTexels);
            using SpanOwner<Vector4> signals = SpanOwner<Vector4>.Allocate(BlockTexels, AllocationMode.Clear);
            for (int start = 0; start < values.Length; start += BlockTexels) {
                Span<material_texel> block = texels.Span[..int.Min(BlockTexels, values.Length - start)];
                block.Fill(Values.Texel);
                foreach (LaneSamples samples in crossed)
                    samples.Read(y, x + start, MemoryMarshal.Cast<material_texel, float>(block).AsSpan2D(block.Length, Unsafe.SizeOf<material_texel>() / sizeof(float)), samples.Lane);
                foreach (LaneSamples samples in given)
                    samples.Read(y, x + start, MemoryMarshal.Cast<Vector4, float>(signals.Span[..block.Length]).AsSpan2D(block.Length, 4), samples.Lane);
                for (int at = 0; at < block.Length; at++)
                    values[start + at] = value(block[at], given.IsEmpty ? block[at].Values(input) : signals.Span[at]);
            }
        };
    }

    private Fin<PixelFrame> Framed(Rectangle region, PixelContent content, Action<int, int, Span<Vector4>> line)
        => PixelExtent.Validated(region.Width, region.Height).Bind(size => Try.lift(() => new PixelFrame(region.Location, size, Extent, content, block => {
            unsafe {
                fixed (float* pixels = block)
                    ParallelHelper.For(0, region.Height, new Evaluating(line, (Vector4*)pixels, region));
            }
        })).Run());

    // --- [DERIVATIONS]

    public Fin<MaterialMaps> Stored {
        get {
            Seq<PropertyPlane> given = toSeq(Planes).Filter(static plane => plane.Channel.Derived).Strict();
            Seq<PropertyPlane> lowered = toSeq(given.Bind(static plane => MaterialTexels.Derivations[plane.Channel.Property].Inverse.Map(row => (Derived: plane.Channel.Property, row.Property, row.Value)))
                .Filter(row => Plane(row.Property).IsNone && (row.Property is not material_property.conductor || States(material_property.base_metalness)))
                .DistinctBy(static row => row.Property)).Map(row => {
                    Action<int, int, Span<Vector4>> line = Lines(row.Derived, row.Derived.Sources, row.Value);
                    return PropertyPlane.Of([row.Property.Channel], Extent, Window, (y, x, block) => line(y, x, block.GetRowSpan(0)))[0];
                }).Strict();
            return given.IsEmpty ? this : Holding(Values, toSeq(Planes).Filter(static plane => !plane.Channel.Derived) + lowered).Valid;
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
        return Holding(material_texel.Stored.Fold(Values, (held, channel) => held.Mapped(channel.Property, value =>
                Vector4.ConditionalSelect(Vector4.Equals(Vector4.Abs(value), new Vector4(float.MaxValue)), value, value * Gain(channel)))),
            toSeq(Planes).Map(plane => plane.Changed(lane => lane with { Gain = lane.Gain * Gain(plane.Channel) })).Strict());

        float Gain(MaterialChannel channel) => channel.Unit switch {
            parameter_unit.meter => factor,
            parameter_unit.per_meter => 1f / factor,
            parameter_unit.per_square_meter => 1f / (factor * factor),
            _ => 1f,
        };
    }

    public XxHash128 Digest(XxHash128 hash)
        => hash.ExtentValue(Extent).Integer(Window.X).Integer(Window.Y).Integer(Window.Width).Integer(Window.Height)
            .Bytes(MemoryMarshal.AsBytes([Values.Texel])).Sequence(toSeq(Values.Lanes.Order()), static (held, lane) => held.Integer(lane))
            .Sequence(toSeq(Values.Varying.Order()), static (held, lane) => held.Integer(lane))
            .Sequence(toSeq(Planes), static (held, plane) => plane.Digest(held.Integer((int)plane.Channel.Property)));

    // --- [PICTURES]

    internal static PixelFrame Measured(PixelFrame pixels, bool color, Option<ColorEncoding> fallback = default) {
        PixelFrame straight = color ? pixels.Straight : pixels;
        ColorEncoding linear = ColorEncoding.LinearSrgb;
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
        return picture.Size == size ? index => picture[index] : index => {
            (int row, int column) = int.DivRem(index, size.Width);
            Vector2 at = ((new Vector2(column, row) + new Vector2(0.5f)) * ratio) - new Vector2(blended ? 0.5f : 0f);
            (int x, int y) = ((int)float.Floor(at.X), (int)float.Floor(at.Y));
            (float right, float below) = (at.X - x, at.Y - y);
            return blended ? Vector4.Lerp(Vector4.Lerp(At(x, y), At(x + 1, y), right), Vector4.Lerp(At(x, y + 1), At(x + 1, y + 1), right), below) : At(x, y);
        };

        Vector4 At(int x, int y) => picture[(down(y) * picture.Size.Width) + across(x)];

        static Func<int, int> Folded(WrapMode mode, int size) => mode.Switch<int, Func<int, int>>(size,
            black: static size => at => int.Clamp(at, 0, size - 1),
            clamp: static size => at => int.Clamp(at, 0, size - 1),
            periodic: static size => at => ((at % size) + size) % size,
            mirror: static size => at => (((at % (2 * size)) + (2 * size)) % (2 * size)) switch { var turn => int.Min(turn, (2 * size) - 1 - turn) });
    }
}
