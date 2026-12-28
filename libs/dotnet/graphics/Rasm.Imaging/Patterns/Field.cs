using System.Collections.Frozen;
using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [RECORDS]

[Description("Member of a record, as (ref field_noise noise) => ref noise.distortion")]
public delegate ref TMember FieldMember<TRecord, TMember>(ref TRecord record) where TRecord : unmanaged where TMember : unmanaged;

[Description("What a member of a field's record takes from elsewhere, by the bytes before it")]
public closed record FieldPart(int Offset) {
    [Description("Numbers of a type side by side that follow a field, at every place or once for the whole")]
    public sealed record Following(int Offset, Field Field, Type Number, int Lanes, bool Once) : FieldPart(Offset) {
        [Description("Control native code takes for it, with its knots. The place of the field among those handed over and the address of the knots are the caller's to state")]
        public (field_control Control, field_knot[] Knots) Control() {
            field_knot[] knots = [.. Field.Response.ToSeq().Bind(static curve => curve.Knots).Map(static knot => new field_knot { at = (float)knot.At, value = knot.Value })];
            return (new field_control {
                lane = Lanes is 1 && Field.Lane is FieldLane.Each ? FieldLane.X : Field.Lane, reach = Once ? FieldReach.Surface : FieldReach.Texel, offset = (uint)Offset, lanes = (uint)Lanes,
                scalar = Number == typeof(uint) ? parameter_scalar.uint32 : Number == typeof(int) ? parameter_scalar.int32 : parameter_scalar.float32,
                response = Field.Response.Map(static curve => new field_response {
                    blend = curve.Blend.Map(smooth: field_blend.smooth, linear: field_blend.linear, step: field_blend.step, pigment: field_blend.pigment, perceptual: field_blend.perceptual),
                    measure = curve.Measure.Map(value: field_measure.value, area: field_measure.area, piece: field_measure.piece),
                }).IfNone(default(field_response)) with { knots = new() { count = (uint)knots.Length } },
            }, knots);
        }
    }

    [Description("Field whose four numbers the record reads")]
    public sealed record Reading(int Offset, Field Field) : FieldPart(Offset);

    [Description("Picture or volume it reads. None is the picture under what the field is drawn for")]
    public sealed record Showing(int Offset, Option<KernelResource> Resource) : FieldPart(Offset) {
        public Option<Picture> Picture => Resource.Bind(static held => held is Picture picture ? Some(picture) : None);
    }

    public sealed record Listing(int Offset, ReadOnlyMemory<byte> Rows, int Count) : FieldPart(Offset);
}

// --- [FIELDS]

[Description("A value at each place of a plane: a number, a noise, a ramp, a shape, a picture, or what others make together. One field serves every size it is drawn at. "
    + "Its colors are linear Rec.709 light times their alpha. A pattern counts as the first of its four numbers, and X, Y, Z and W pick another")]
public class Field {
    private const float NearestLight = 1f / 1024f;

    private static readonly FrozenDictionary<Type, field_kind> s_kinds = new Dictionary<Type, field_kind> {
        [typeof(field_value)] = field_kind.value, [typeof(field_time)] = field_kind.time, [typeof(field_ramp)] = field_kind.ramp, [typeof(field_combination)] = field_kind.combination,
        [typeof(field_picture)] = field_kind.picture, [typeof(field_touches)] = field_kind.touches, [typeof(field_pressing)] = field_kind.pressing, [typeof(field_shape)] = field_kind.shape,
        [typeof(field_stroke)] = field_kind.stroke, [typeof(field_noise)] = field_kind.noise, [typeof(field_scatter)] = field_kind.scatter, [typeof(field_ornament)] = field_kind.ornament,
    }.ToFrozenDictionary();

    private protected Field(Type record, ReadOnlyMemory<byte> bytes, Seq<FieldPart> parts, FieldLane lane) => (Source, Record, Bytes, Parts, Lane) = (this, record, bytes, parts, lane);

    private Field(Field held, FieldLane lane) => (Source, Record, Bytes, Parts, Lane) = (held.Source, held.Record, held.Bytes, held.Parts, lane);

    [Description("Field that made the record, which stands for it wherever other numbers of it are read")]
    public Field Source { get; }

    [Description("Type of the record a kernel reads")]
    public Type Record { get; }

    [Description("Number native code knows that type by. A record a library adds takes the first after the shared ones")]
    public uint Kind => (uint)(s_kinds.TryGetValue(Record, out field_kind kind) ? kind : field_kind.added);
    public ReadOnlyMemory<byte> Bytes { get; }
    public Seq<FieldPart> Parts { get; }
    public FieldLane Lane { get; }

    [Description("Curve the numbers go through")]
    public Option<Response<Vector4>> Response { get; private init; }

    // --- [SOURCES]

    public static RecordField<TRecord> Of<TRecord>(TRecord record) where TRecord : unmanaged => new(record, []);

    [Description("A field with pictures and volumes in the texture slots of its record")]
    public static RecordField<TRecord> Of<TRecord>(Func<Func<KernelResource, KernelHandle>, TRecord> record) where TRecord : unmanaged {
        BoundRecord bound = BoundRecord.Of<TRecord>(record);
        return new(MemoryMarshal.Read<TRecord>(bound.Bytes.Span), bound.Handles.Map(static FieldPart (slot) => new FieldPart.Showing(slot.Offset, Some(slot.Source))).Strict());
    }

    [Description("A picture over the whole of what the field is drawn on, or over a part of it, its numbers as they are stored. A scale and an offset turn what is stored into the quantity")]
    public static Field Of(Option<Picture> picture, Option<Sampling> sampling = default, float scale = 1f, float offset = 0f, Option<UnitRect> area = default)
        => Pictured(new field_picture {
            place = new field_placement { basis = area.IsSome ? field_basis.frame : field_basis.site, origin = new Vector3(area.Map(static part => part.Low.Vector).IfNone(Vector2.Zero), 0f) },
            extent = new Vector3(area.Map(static part => part.High.Vector - part.Low.Vector).IfNone(Vector2.Zero), 0f), fit = shading_picture_fit.stretched, scale = scale, offset = offset,
        }, WrapMode.Clamp, picture, sampling);

    [Description("Copies of a picture side by side, each so large, one with its first corner at a place. Lengths count from the corner of what the field is drawn on, in its short sides")]
    public static Field Tiled(Picture picture, Vector2 size, Vector2 corner = default, Option<Sampling> sampling = default)
        => Pictured(new field_picture { place = new field_placement { origin = new Vector3(corner, 0f) }, extent = new Vector3(size, 0f) }, WrapMode.Periodic, Some(picture), sampling);

    public static implicit operator Field(float value) => new Vector4(value);

    public static implicit operator Field(Vector4 value) => Of(new field_value { value = value });

    public static implicit operator Field(Unicolour color) => Light(color);

    public static implicit operator Field(Picture picture) => Of(Some(picture));

    public static implicit operator Field(VolumeGrid grid)
        => Of(grid.Reading with { picture = grid.Reading.picture with { form = field_picture_form.volume } }).Showing(static (ref field_picture held) => ref held.picture, Some<KernelResource>(grid.Cells));

    [Description("Linear Rec.709 light of a color, times its alpha")]
    internal static Vector4 Light(Unicolour color) {
        Vector4 straight = Gamut.StandardRgb.Linear(color);
        return new Vector4(straight.AsVector3() * straight.W, straight.W);
    }

    private static RecordField<field_picture> Pictured(field_picture laid, WrapMode sides, Option<Picture> picture, Option<Sampling> sampling)
        => Of(laid with {
            sides = new[] { sides, sides, sides },
            sampling = sampling.Map(static held => held switch {
                Sampling.Nearest => field_sampling.nearest,
                Sampling.Linear => field_sampling.linear,
                Sampling.Cubic or Sampling.Lanczos => field_sampling.smooth,
            }).IfNone(field_sampling.linear),
        }).Showing(static (ref field_picture held) => ref held.picture, picture.Map(static held => (KernelResource)held));

    // --- [NUMBERS]

    public Field X => new(Worked, FieldLane.X);

    [Description("Rank of a noise, the share of the area below its level. Share of a way, what the figures of a shape carry, and the kind of a piece")]
    public Field Y => new(Worked, FieldLane.Y);

    [Description("Phase of a noise and width of a shape")]
    public Field Z => new(Worked, FieldLane.Z);

    [Description("Alpha of a color, the draw of a noise and the share of a pixel a shape covers")]
    public Field W => new(Worked, FieldLane.W);

    [Description("All four numbers side by side")]
    public Field Each => new(Worked, FieldLane.Each);

    public Field Luminance => new(Worked, FieldLane.Luminance);

    [Description("This field as a record of its own that holds what it shows, for a reader of all four numbers")]
    public Field Shown => field ??= Lane is FieldLane.Each && Response.IsNone ? this : Of(new field_value()).Following(static (ref field_value held) => ref held.value, this);

    [Description("One number of it, which of a color is its light")]
    internal Field Single => Lane is FieldLane.Each ? new(this, FieldLane.Luminance) { Response = Response } : this;

    private Field Worked => Response.IsNone ? this : Shown;

    private Option<Vector4> Plain
        => Record == typeof(field_value) && Parts.IsEmpty && Lane is FieldLane.Each && Response.IsNone ? Some(MemoryMarshal.Read<field_value>(Bytes.Span).value) : None;

    // --- [RESPONSES]

    [Description("Each number along straight lines between points, by its level. Two points at one level make a step, and past both ends it stays")]
    public Field Through(params Seq<(float At, float Value)> points)
        => Through(new Response<float>(points.Map(static point => new Knot<float>(point.At, point.Value))) { Blend = ResponseBlend.Linear });

    [Description("Each number along a curve from 0 to a length, by the share of that length")]
    public Field Through(Func<float, float> level, float length = 1f) {
        const int Steps = 64;
        return Through(toSeq(Range(0, Steps + 1)).Map(step => (float)step / Steps).Map(share => (length * share, level(share))).Strict());
    }

    public Field Through(Response<float> numbers) => Answered(Worked, Vectors(numbers, static number => new Vector4(number)));

    public Field Through(Response<Vector4> vectors) => Answered(Worked.Single, vectors);

    public Field Through(Response<Unicolour> colors) {
        const int Steps = 32;
        Response<Vector4> stated = Vectors(colors, Light);
        bool uneven = stated.Knots.Exists(knot => knot.Value.W != stated.Knots[0].Value.W);
        bool clear = stated.Knots.Exists(static knot => knot.Value.W < 1f);
        return Through((stated.Blend == ResponseBlend.Perceptual && uneven) || (stated.Blend == ResponseBlend.Pigment && clear)
            ? stated with { Blend = ResponseBlend.Linear, Knots = (colors.Knots.Zip(colors.Knots.Tail).Bind(span => Mixed(span.First, span.Second)) + stated.Knots.Last.ToSeq()).Strict() }
            : stated);

        Seq<Knot<Vector4>> Mixed(Knot<Unicolour> low, Knot<Unicolour> high)
            => new Knot<Vector4>(low.At, Light(low.Value)).Cons(
                from step in toSeq(Range(1, high.At > low.At ? Steps - 1 : 0))
                let place = double.Lerp(low.At, high.At, (double)step / Steps)
                from color in colors.At(place).ToSeq()
                select new Knot<Vector4>(place, Light(color)));
    }

    [Description("Colors of a ramp, its first at 0 and its last at 1. What the ramp states under and over them lies past both ends")]
    public Fin<Field> Through(ColorRamp ramp) => Ramped(ramp).Map(colors => Through(colors));

    internal static Fin<Response<Vector4>> Ramped(ColorRamp ramp)
        => from _ in Fault.Unless(!ramp.Stops.IsEmpty, ImagingReason.NoSamples, ramp)
           from stops in ramp.Dense<Vector4>(Light, Near, linear: static (_, space) => space == ColourSpace.RgbLinear).ToFin(Fault.Of(ImagingReason.Unsupported, ramp))
           let colors = stops.Map(static stop => new Knot<Vector4>((float)stop.At, stop.Color)).Strict()
           let under = ramp.Under.ToSeq().Bind(color => Seq(new Knot<Vector4>(0d, Light(color)), colors[0] with { At = 0d }))
           let over = ramp.Over.ToSeq().Bind(color => Seq(colors[^1] with { At = 1d }, new Knot<Vector4>(1d, Light(color))))
           select new Response<Vector4>((under + colors + over).Strict()) { Blend = ResponseBlend.Linear };

    private static Field Answered(Field read, Response<Vector4> response) => new(read, read.Lane) { Response = Some(response) };

    private static Response<Vector4> Vectors<T>(Response<T> response, Func<T, Vector4> lanes) where T : notnull
        => new(response.Knots.Map(knot => new Knot<Vector4>(knot.At, lanes(knot.Value))).Strict()) { Blend = response.Blend, Measure = response.Measure };

    private static bool Near(Vector4 low, Vector4 high, Vector4 actual, double at)
        => Vector4.LessThanOrEqualAll(Vector4.Abs(Vector4.Lerp(low, high, (float)at) - actual), new Vector4(NearestLight) + 0.005f * Vector4.Abs(actual));

    // --- [COMBINATIONS]

    public static Field operator +(Field first, Field second) => Joined(field_operation.sum, first, second, static (value, amount) => value + amount);

    public static Field operator -(Field first, Field second) => Joined(field_operation.difference, first, second, static (value, amount) => value - amount);

    public static Field operator *(Field first, Field second) => Joined(field_operation.product, first, second, static (value, amount) => value * amount);

    [Description("0 where the second is 0")]
    public static Field operator /(Field first, Field second) => Joined(field_operation.quotient, first, second);

    [Description("The lesser of two, its corner rounded over a width")]
    public static Field Min(Field first, Field second, float softness = 0f) => Joined(field_operation.least, first, second, softness: softness);

    [Description("The greater of two, its corner rounded over a width")]
    public static Field Max(Field first, Field second, float softness = 0f) => Joined(field_operation.greatest, first, second, softness: softness);

    [Description("1 where the first lies above the second and 0 below, turning over a width")]
    public static Field Above(Field first, Field second, float softness = 0f) => Joined(field_operation.above, first, second, softness: softness);

    [Description("How far a field lies from a level")]
    public static Field Abs(Field value, float level = 0f) => Joined(field_operation.apart, value, level);

    public static Field Pow(Field value, Field exponent) => Joined(field_operation.power, value, exponent);

    [Description("Length of the way two fields are the sides of")]
    public static Field Hypot(Field x, Field y) => Joined(field_operation.length, x, y);

    [Description("Turn of that way, from 0 along the first round to 1")]
    public static Field Heading(Field x, Field y) => Joined(field_operation.heading, x, y);

    [Description("Share that either covers, of two shares that fall independently")]
    public static Field Either(Field first, Field second) => Joined(field_operation.united, first, second);

    [Description("From the first at a share of 0 to the second at 1")]
    public static Field Lerp(Field first, Field second, Field share)
        => share.Plain.Match(Some: amount => Joined(field_operation.over, first, second, share: amount.X), None: () => Joined(field_operation.over, first, second, within: Some(share)));

    [Description("This color over another")]
    public Field Over(Field under) => Worked + under * (1f - W);

    [Description("Its number started over after every length, or run back and forth. X is then the length since the last start and Y its share")]
    public Field Repeated(float length, bool mirrored = false)
        => Of(new field_ramp { past = mirrored ? field_repeat.mirrored : field_repeat.repeated, end = new Vector3(length, 0f, 0f) }).Reading(static (ref field_ramp held) => ref held.along, this);

    [Description("Two fields in one step. A curve joined to a number that is the same everywhere stays a curve and takes none")]
    private static Field Joined(
        field_operation operation, Field first, Field second, Func<Vector4, Vector4, Vector4>? moved = null, float share = 1f, float softness = 0f, Option<Field> within = default) {
        Option<Vector4> plain = second.Plain;
        return (from change in Optional(moved)
                from amount in plain
                from curve in first.Response.Filter(static held => !held.Knots.IsEmpty && held.Blend != ResponseBlend.Pigment && held.Blend != ResponseBlend.Perceptual)
                select Answered(first, curve with { Knots = curve.Knots.Map(knot => knot with { Value = change(knot.Value, amount) }).Strict() })).IfNone(Stepped);

        Field Stepped() {
            (Field left, Field right, Option<Field> mask) = (first.Worked, second.Worked, within.Map(static held => held.Worked.Single));
            RecordField<field_combination> started = Of(new field_combination {
                operation = operation, first_lane = left.Lane, second_lane = right.Lane, mask_lane = mask.Map(static read => read.Lane).IfNone(FieldLane.X),
                other = plain.IfNone(Vector4.Zero), share = share, softness = softness,
            }).Reading(static (ref field_combination joined) => ref joined.first, left.Source);
            RecordField<field_combination> both = plain.IsSome ? started : started.Reading(static (ref field_combination joined) => ref joined.second, right.Source);
            return mask.Fold(both, static (joined, read) => joined.Reading(static (ref field_combination combination) => ref combination.mask, read.Source));
        }
    }

    // --- [PICTURES]

    [Description("The numbers of the field over a picture of its own. A Picture.Pattern takes it as colors")]
    public Picture.Pattern Measured(PixelExtent extent) => new(extent, this) { Stated = new PixelContent.Values() };

    [Description("Resolve a curve stated by area before drawing it or using it in another field. Each knot moves to the level below which that share of the picture lies")]
    public Reading<Field> ByLevel(PixelExtent extent, double seconds = 0d)
        => Response.Filter(static curve => curve.Measure == ResponseMeasure.Area && !curve.Knots.IsEmpty).Match(
            Some: curve => {
                Field driver = new(this, Lane);
                Picture samples = new Picture.Pattern(extent, driver.Single) { Seconds = seconds, Stated = new PixelContent.Values() };
                return samples.Opaque.Read(new Measurement.Percentiles(curve.Knots.Map(static knot => Fraction.Clamped((float)knot.At))) { Measure = PixelMeasure.Red })
                    .Map(levels => Answered(driver.Single, curve with {
                        Measure = ResponseMeasure.Value,
                        Knots = curve.Knots.Zip(levels).Map(static pair => pair.First with { At = pair.Second }).Strict(),
                    }));
            },
            None: () => Reading.Pure(this).As());

    [Description("Pictures it shows, itself or through a field it reads")]
    public Seq<Picture> Pictures
        => Ordered(this).Bind(static step => step.Parts.Choose(static part => part is FieldPart.Showing shown ? shown.Picture : None)).Distinct().Strict();

    // --- [ORDER]

    [Description("Numbers of its record that follow other fields")]
    public Seq<FieldPart.Following> Follows => Parts.Choose(static part => part is FieldPart.Following follows ? Some(follows) : None);

    [Description("The record as native code reads it, with the number of each field it reads, the address of what it shows and that of its rows, which the caller keeps in place")]
    public byte[] Written(Func<Field, uint> number, Func<KernelResource, nint> shown, Func<ReadOnlyMemory<byte>, nint> rows) {
        byte[] bytes = Bytes.ToArray();
        _ = Parts.Iter(part => {
            switch (part) {
                case FieldPart.Reading { Field: var read }:
                    MemoryMarshal.Write(bytes.AsSpan(part.Offset), number(read));
                    break;
                case FieldPart.Showing { Resource: var resource }:
                    _ = resource.Iter(held => MemoryMarshal.Write(bytes.AsSpan(part.Offset), shown(held)));
                    break;
                case FieldPart.Listing list:
                    MemoryMarshal.Write(bytes.AsSpan(part.Offset), rows(list.Rows));
                    MemoryMarshal.Write(bytes.AsSpan(part.Offset + Unsafe.SizeOf<nint>()), (uint)list.Count);
                    break;
                case FieldPart.Following:
                    break;
            }
        });
        return bytes;
    }

    [Description("Bytes before a member in its record")]
    public static int Offset<TRecord, TMember>(FieldMember<TRecord, TMember> member) where TRecord : unmanaged where TMember : unmanaged {
        TRecord record = default;
        return (int)Unsafe.ByteOffset(ref Unsafe.As<TRecord, byte>(ref record), ref Unsafe.As<TMember, byte>(ref member(ref record)));
    }

    [Description("Sources of fields and of all they read, each once and after what it reads itself")]
    public static Seq<Field> Ordered(params Seq<Field> fields) {
        return fields.Fold(Seq<Field>(), Visited);

        static Seq<Field> Visited(Seq<Field> held, Field field)
            => held.Exists(one => ReferenceEquals(one, field.Source)) ? held
                : field.Parts.Choose(static part => part switch {
                    FieldPart.Following { Field: var followed } => Some(followed),
                    FieldPart.Reading { Field: var read } => Some(read),
                    FieldPart.Showing or FieldPart.Listing => None,
                }).Fold(held, Visited).Add(field.Source);
    }
}

[Description("A field by its record, whose members can follow other fields, read them, show a picture or hold rows")]
public sealed class RecordField<TRecord> : Field where TRecord : unmanaged {
    private readonly TRecord _record;

    internal RecordField(TRecord record, Seq<FieldPart> parts)
        : base(typeof(TRecord), MemoryMarshal.AsBytes(new ReadOnlySpan<TRecord>(in record)).ToArray(), parts, record is field_value or field_picture or field_combination ? FieldLane.Each : FieldLane.X) => _record = record;

    [Description("The field with numbers of its record following another, at every place or once for the whole. One number alone follows the light of a color")]
    public RecordField<TRecord> Following<TNumber>(FieldMember<TRecord, TNumber> member, Field field, bool once = false) where TNumber : unmanaged {
        int lanes = Unsafe.SizeOf<TNumber>() / sizeof(float);
        return With(new FieldPart.Following(Offset(member), lanes is 1 ? field.Single : field,
            typeof(TNumber) == typeof(uint) || typeof(TNumber) == typeof(int) ? typeof(TNumber) : typeof(float), lanes, once));
    }

    public RecordField<TRecord> Following(FieldMember<TRecord, float> member, VaryingNumber number)
        => number.Followed.Fold(this, (held, value) => held.Following(member, value));

    public RecordField<TRecord> Reading(FieldMember<TRecord, uint> member, Field field)
        => With(new FieldPart.Reading(Offset(member), field is { Lane: FieldLane.X, Response.IsNone: true } ? field : field.Shown));

    public RecordField<TRecord> Showing<TSlot>(FieldMember<TRecord, TSlot> member, Option<KernelResource> resource) where TSlot : unmanaged
        => With(new FieldPart.Showing(Offset(member), resource));

    public RecordField<TRecord> Listing<TRows, TRow>(FieldMember<TRecord, TRows> member, params ReadOnlySpan<TRow> rows) where TRows : unmanaged where TRow : unmanaged
        => With(new FieldPart.Listing(Offset(member), MemoryMarshal.AsBytes(rows).ToArray(), rows.Length));

    [Description("The field with its own record changed")]
    public RecordField<TRecord> With(Func<TRecord, TRecord> change) => new(change(_record), Parts);

    private RecordField<TRecord> With(FieldPart part) => new(_record, Parts.Add(part));
}
