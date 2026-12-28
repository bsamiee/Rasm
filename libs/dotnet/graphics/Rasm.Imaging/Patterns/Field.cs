using System.Collections.Frozen;
using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [ANSWERS]

[Description("Points of an answer by rising value of the field it follows. Two at one value make a step, and past the ends it stays as it is there")]
public sealed record FieldAnswer(params Seq<field_knot> Knots) {
    private const float NearestLight = 1f / 1024f;

    public field_blend Blend { get; init; } = field_blend.linear;
    public field_measure Measure { get; init; }

    [Description("Linear Rec.709 light of a color, times its alpha")]
    public static Vector4 Light(Unicolour color) {
        Vector4 straight = Gamut.StandardRgb.Linear(color);
        return new Vector4(straight.AsVector3() * straight.W, straight.W);
    }

    // --- [SOURCES]

    [Description("Straight lines between numbers")]
    public static FieldAnswer Straight(params Seq<(float At, float Value)> points) => new(points.Map(static point => Knot(point.At, new Vector4(point.Value))).Strict());

    [Description("A curve over the field from 0 to a length, by the share of that length")]
    public static FieldAnswer Curved(Func<float, float> level, float length = 1f, int points = 65)
        => Straight([.. Range(0, points).Map(index => (float)index / (points - 1)).Map(share => (length * share, level(share)))]);

    [Description("Colors of a ramp, its first at 0 and its last at 1. What the ramp states under and over them lies past both ends")]
    public static Fin<FieldAnswer> Of(ColorRamp ramp)
        => from _ in Fault.Unless(!ramp.Stops.IsEmpty, ImagingReason.NoSamples, ramp)
           from stops in ramp.Dense<Vector4>(Light, Near, linear: static (_, space) => space == ColourSpace.RgbLinear).ToFin(Fault.Of(ImagingReason.Unsupported, ramp))
           let colors = stops.Map(static stop => Knot((float)stop.At, stop.Color)).Strict()
           let under = ramp.Under.ToSeq().Bind(color => Seq(Knot(0f, Light(color)), colors[0] with { at = 0f }))
           let over = ramp.Over.ToSeq().Bind(color => Seq(colors[^1] with { at = 1f }, Knot(1f, Light(color))))
           select new FieldAnswer((under + colors + over).Strict());

    public static implicit operator FieldAnswer(Response<float> numbers) => Of(numbers, static number => new Vector4(number));

    public static implicit operator FieldAnswer(Response<Vector2> pairs) => Of(pairs, static pair => new Vector4(pair, 0f, 0f));

    public static implicit operator FieldAnswer(Response<Vector3> vectors) => Of(vectors, static vector => new Vector4(vector, 0f));

    public static implicit operator FieldAnswer(Response<Vector4> lanes) => Of(lanes, static lane => lane);

    public static implicit operator FieldAnswer(Response<Unicolour> colors) {
        const int Steps = 32;
        FieldAnswer stated = Of(colors, Light);
        bool uneven = stated.Knots.Exists(knot => knot.value.W != stated.Knots[0].value.W);
        bool clear = stated.Knots.Exists(static knot => knot.value.W < 1f);
        return (stated.Blend is field_blend.perceptual && uneven) || (stated.Blend is field_blend.pigment && clear)
            ? stated with { Blend = field_blend.linear, Knots = (colors.Knots.Zip(colors.Knots.Tail).Bind(span => Mixed(span.First, span.Second)) + stated.Knots.Last.ToSeq()).Strict() }
            : stated;

        Seq<field_knot> Mixed(Knot<Unicolour> low, Knot<Unicolour> high)
            => Knot((float)low.At, Light(low.Value)).Cons(
                from step in toSeq(Range(1, high.At > low.At ? Steps - 1 : 0))
                let at = double.Lerp(low.At, high.At, (double)step / Steps)
                from color in colors.At(at).ToSeq()
                select Knot((float)at, Light(color)));
    }

    private static FieldAnswer Of<T>(Response<T> response, Func<T, Vector4> lanes) where T : notnull
        => new(response.Knots.Map(knot => Knot((float)knot.At, lanes(knot.Value))).Strict()) {
            Blend = response.Blend.Map(smooth: field_blend.smooth, linear: field_blend.linear, step: field_blend.step, pigment: field_blend.pigment, perceptual: field_blend.perceptual),
            Measure = response.Measure.Map(value: field_measure.value, area: field_measure.area, piece: field_measure.piece),
        };

    // --- [WAVES]

    [Description("This answer along one period of a wave whose level runs over it. A square wave gives its last value for the share of the period stated as its duty")]
    public FieldAnswer Along(WaveProfile profile, float duty = 0.5f) {
        const int Samples = 128;
        return profile switch {
            WaveProfile.Saw => this,
            WaveProfile.Square => this with { Knots = [Knots[0] with { at = 0f }, Knots[0] with { at = 1f - duty }, Knots[^1] with { at = 1f - duty }, Knots[^1] with { at = 1f }] },
            WaveProfile.Triangle => There(Knots.Map(static knot => knot with { at = knot.at / 2f })),
            WaveProfile.Sine => There(Knots.Zip(Knots.Tail).Bind(static span => Rising(span.First, span.Second)) + Knots.Last.ToSeq().Map(static knot => knot with { at = Turn(knot.at) })),
        };

        FieldAnswer There(Seq<field_knot> rising) => this with { Knots = (rising + rising.Rev().Map(static knot => knot with { at = 1f - knot.at })).Strict() };

        static float Turn(float level) => float.AcosPi(1f - 2f * float.Clamp(level, 0f, 1f)) / 2f;

        static Seq<field_knot> Rising(field_knot start, field_knot end) {
            (float low, float high) = (Turn(start.at), Turn(end.at));
            int steps = (int)float.Ceiling((high - low) * Samples);
            return toSeq(Range(0, int.Max(steps, 1))).Map(step => {
                float at = float.Lerp(low, high, (float)step / int.Max(steps, 1));
                float level = (1f - float.CosPi(2f * at)) / 2f;
                return step is 0 ? start with { at = low } : Knot(at, Vector4.Lerp(start.value, end.value, (level - start.at) / (end.at - start.at)));
            });
        }
    }

    private static bool Near(Vector4 low, Vector4 high, Vector4 actual, double at)
        => Vector4.LessThanOrEqualAll(Vector4.Abs(Vector4.Lerp(low, high, (float)at) - actual), new Vector4(NearestLight) + 0.005f * Vector4.Abs(actual));

    private static field_knot Knot(float at, Vector4 value) => new() { at = at, value = value };
}

// --- [NUMBERS]

[Description("Member of a record, as (ref field_noise noise) => ref noise.distortion")]
public delegate ref TMember FieldMember<TRecord, TMember>(ref TRecord record) where TRecord : unmanaged where TMember : unmanaged;

[Description("A number of a record that follows a field. It takes the field as it stands, or the answer to it")]
public sealed record FieldControl(Field Field, [property: Description("Bytes from the start of the record, or of the row that holds it")] int Offset, int Lanes, parameter_scalar Scalar) {
    public Option<FieldAnswer> Answer { get; init; }
    public field_lane Lane { get; init; }
    public field_reach Reach { get; init; }

    [Description("List of the record it lies in, by the bytes before that list, and the row")]
    public Option<(int List, int Row)> Within { get; init; }

    public static FieldControl Of<TRecord, TNumber>(
        FieldMember<TRecord, TNumber> member, Field field, Option<FieldAnswer> answer = default, field_lane lane = field_lane.x, field_reach reach = field_reach.texel)
        where TRecord : unmanaged where TNumber : unmanaged
        => new(field, Place(member), Unsafe.SizeOf<TNumber>() / sizeof(uint),
            typeof(TNumber) == typeof(uint) ? parameter_scalar.uint32 : typeof(TNumber) == typeof(int) ? parameter_scalar.int32 : parameter_scalar.float32) {
            Answer = answer, Lane = lane, Reach = reach,
        };

    [Description("A number in a row of a list")]
    public static FieldControl Of<TRecord, TRows, TRow, TNumber>(
        FieldMember<TRecord, TRows> rows, int row, FieldMember<TRow, TNumber> member, Field field, Option<FieldAnswer> answer = default, field_lane lane = field_lane.x)
        where TRecord : unmanaged where TRows : unmanaged where TRow : unmanaged where TNumber : unmanaged
        => Of(member, field, answer, lane) with { Within = (Place(rows), row) };

    [Description("Bytes before a member in its record")]
    public static int Place<TRecord, TMember>(FieldMember<TRecord, TMember> member) where TRecord : unmanaged where TMember : unmanaged {
        TRecord record = default;
        return (int)Unsafe.ByteOffset(ref Unsafe.As<TRecord, byte>(ref record), ref Unsafe.As<TMember, byte>(ref member(ref record)));
    }
}

[Description("What a member of a field's record takes from elsewhere")]
public closed record FieldPart {
    public sealed record Following(FieldControl Control) : FieldPart;

    [Description("Field whose whole answer the record reads")]
    public sealed record Reading(int Offset, Field Field) : FieldPart;

    [Description("Picture or volume it reads. None is the picture under what the field is drawn for")]
    public sealed record Showing(int Offset, Option<Picture> Picture) : FieldPart;

    public sealed record Listing(int Offset, ReadOnlyMemory<byte> Rows, int Count) : FieldPart;
}

// --- [FIELDS]

[Description("A value at each place of a plane: a number, a noise, a ramp, a shape, a picture, or what others make together. One field serves every size it is drawn at. "
    + "Its colors are linear Rec.709 light times their alpha")]
public abstract class Field {
    private static readonly FrozenDictionary<Type, field_kind> s_kinds = new Dictionary<Type, field_kind> {
        [typeof(field_value)] = field_kind.value, [typeof(field_time)] = field_kind.time, [typeof(field_ramp)] = field_kind.ramp, [typeof(field_combination)] = field_kind.combination,
        [typeof(field_picture)] = field_kind.picture, [typeof(field_touches)] = field_kind.touches, [typeof(field_pressing)] = field_kind.pressing, [typeof(field_shape)] = field_kind.shape,
        [typeof(field_stroke)] = field_kind.stroke, [typeof(field_noise)] = field_kind.noise, [typeof(field_scatter)] = field_kind.scatter, [typeof(field_ornament)] = field_kind.ornament,
    }.ToFrozenDictionary();

    [Description("Kind of its record. A record a library adds to these answers with the number after the last")]
    public field_kind Kind { get; }
    public ReadOnlyMemory<byte> Record { get; }
    public Seq<FieldPart> Parts { get; }

    private protected Field(Type record, ReadOnlyMemory<byte> bytes, Seq<FieldPart> parts)
        => (Kind, Record, Parts) = (s_kinds.TryGetValue(record, out field_kind kind) ? kind : field_kind.added, bytes, parts);

    private Option<Vector4> Plain => Kind is field_kind.value && Parts.IsEmpty ? Some(MemoryMarshal.Read<field_value>(Record.Span).value) : None;

    // --- [SOURCES]

    public static RecordField<TRecord> Of<TRecord>(TRecord record) where TRecord : unmanaged => new(record, []);

    public static Field Of(Vector4 value) => Of(new field_value { value = value });

    [Description("A picture over the whole of what the field is drawn on, its numbers as they are stored. A scale and an offset turn what is stored into the quantity")]
    public static Field Of(
        Option<Picture> picture, field_sampling sampling = field_sampling.linear, field_basis basis = field_basis.site, float scale = 0f, float offset = 0f)
        => Of(new field_picture {
            place = new field_placement { basis = basis }, extent = basis is field_basis.frame ? new Vector3(1f, 1f, 0f) : Vector3.Zero, fit = picture_fit.stretched,
            sides = new[] { metal_wrap_mode_code.clamp, metal_wrap_mode_code.clamp, metal_wrap_mode_code.clamp }, sampling = sampling, scale = scale, offset = offset,
        }).Showing(static (ref field_picture held) => ref held.picture, picture);

    [Description("Copies of a picture side by side, each so large, one with its first corner at a place. Lengths count from the corner of what the field is drawn on, in its short sides")]
    public static Field Tiled(Picture picture, Vector2 size, Vector2 corner = default, field_sampling sampling = field_sampling.linear)
        => Of(new field_picture {
            place = new field_placement { origin = new Vector3(corner, 0f) }, extent = new Vector3(size, 0f),
            sides = new[] { metal_wrap_mode_code.periodic, metal_wrap_mode_code.periodic, metal_wrap_mode_code.periodic }, sampling = sampling,
        }).Showing(static (ref field_picture held) => ref held.picture, Some(picture));

    public static implicit operator Field(float value) => Of(new Vector4(value));

    public static implicit operator Field(Vector4 value) => Of(value);

    public static implicit operator Field(Unicolour color) => Of(FieldAnswer.Light(color));

    public static implicit operator Field(Picture picture) => Of(Some(picture));

    // --- [COMBINATIONS]

    [Description("This field joined to another, each by one of its numbers or by all four. A third says where the answer holds, and elsewhere this field stays")]
    public Field Combined(
        field_operation operation, Field other, field_lane lane = field_lane.each, field_lane otherLane = field_lane.each, float share = 1f, float softness = 0f,
        Option<Field> within = default, field_lane withinLane = field_lane.x) {
        Option<Vector4> plain = otherLane is field_lane.each ? other.Plain : None;
        RecordField<field_combination> started = Of(new field_combination {
            operation = operation, first_lane = lane, second_lane = otherLane, mask_lane = withinLane, other = plain.IfNone(Vector4.Zero), share = share, softness = softness,
        }).Reading(static (ref field_combination held) => ref held.first, this);
        RecordField<field_combination> joined = plain.IsSome ? started : started.Reading(static (ref field_combination held) => ref held.second, other);
        return within.Fold(joined, static (held, mask) => held.Reading(static (ref field_combination combination) => ref combination.mask, mask));
    }

    public static Field operator +(Field first, Field second) => first.Combined(field_operation.sum, second);

    public static Field operator -(Field first, Field second) => first.Combined(field_operation.difference, second);

    public static Field operator *(Field first, Field second) => first.Combined(field_operation.product, second);

    public static Field operator /(Field first, Field second) => first.Combined(field_operation.quotient, second);

    [Description("One of its four numbers in all of them")]
    public Field this[field_lane lane] => Combined(field_operation.sum, 0f, lane);

    [Description("This color over another")]
    public Field Over(Field under) => this + under * (1f - this[field_lane.w]);

    // --- [CHANGES]

    [Description("What it becomes by the points of an answer: a color, a curve or a step")]
    public Field Through(FieldAnswer answer, field_lane lane = field_lane.x) => Of(new field_value()).Following(static (ref field_value held) => ref held.value, this, Some(answer), lane);

    [Description("Its first number started over after every length, or run back and forth. The first number is then the length since the last start, and the second its share")]
    public Field Repeated(float length, field_repeat past = field_repeat.repeated)
        => Of(new field_ramp { past = past, end = new Vector3(length, 0f, 0f) }).Reading(static (ref field_ramp held) => ref held.along, this);

    [Description("The field over a picture of its own, as colors")]
    public Picture.Pattern Drawn(PixelExtent extent) => new(extent, this);

    [Description("The field over a picture of its own, as numbers")]
    public Picture.Pattern Measured(PixelExtent extent) => new(extent, this) { Stated = new PixelContent.Values() };

    // --- [ORDER]

    private Seq<Field> Inputs
        => Parts.Choose(static part => part switch {
            FieldPart.Following { Control.Field: var followed } => Some(followed),
            FieldPart.Reading { Field: var read } => Some(read),
            FieldPart.Showing or FieldPart.Listing => None,
        });

    [Description("Pictures it shows, itself or through a field it reads")]
    public Seq<Picture> Pictures => Ordered([this]).Bind(static step => step.Parts.Choose(static part => part is FieldPart.Showing shown ? shown.Picture : None)).Distinct().Strict();

    [Description("Fields with all they read, each once and after what it reads itself")]
    public static Seq<Field> Ordered(Seq<Field> fields) {
        return fields.Fold(Seq<Field>(), Visited);

        static Seq<Field> Visited(Seq<Field> held, Field field) => held.Contains(field) ? held : field.Inputs.Fold(held, Visited).Add(field);
    }
}

[Description("A field by its record, whose members can follow other fields, read them, show a picture or hold rows")]
public sealed class RecordField<TRecord> : Field where TRecord : unmanaged {
    private readonly TRecord _record;

    internal RecordField(TRecord record, Seq<FieldPart> parts)
        : base(typeof(TRecord), MemoryMarshal.AsBytes(new ReadOnlySpan<TRecord>(in record)).ToArray(), parts) => _record = record;

    public RecordField<TRecord> Following<TNumber>(
        FieldMember<TRecord, TNumber> member, Field field, Option<FieldAnswer> answer = default, field_lane lane = field_lane.x, field_reach reach = field_reach.texel)
        where TNumber : unmanaged
        => With(new FieldPart.Following(FieldControl.Of(member, field, answer, lane, reach)));

    public RecordField<TRecord> Reading(FieldMember<TRecord, uint> member, Field field) => With(new FieldPart.Reading(FieldControl.Place(member), field));

    public RecordField<TRecord> Showing(FieldMember<TRecord, field_picture_slot> member, Option<Picture> picture) => With(new FieldPart.Showing(FieldControl.Place(member), picture));

    public RecordField<TRecord> Listing<TRows, TRow>(FieldMember<TRecord, TRows> member, params ReadOnlySpan<TRow> rows) where TRows : unmanaged where TRow : unmanaged
        => With(new FieldPart.Listing(FieldControl.Place(member), MemoryMarshal.AsBytes(rows).ToArray(), rows.Length));

    [Description("The field with its own record changed")]
    public RecordField<TRecord> With(Func<TRecord, TRecord> change) => new(change(_record), Parts);

    private RecordField<TRecord> With(FieldPart part) => new(_record, Parts.Add(part));
}
