using System.Collections.Generic;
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

public delegate ref TMember FieldMember<TRecord, TMember>(ref TRecord record) where TRecord : unmanaged where TMember : unmanaged;

public closed record FieldPart(int Offset) {
    public sealed record Following(int Offset, Field Field, int Lanes, parameter_scalar Scalar = parameter_scalar.float32, FieldReach Reach = FieldReach.Texel) : FieldPart(Offset) {
        public static Following Of<TRecord, TNumber>(FieldMember<TRecord, TNumber> member, Field field, int start = 0, FieldReach reach = FieldReach.Texel)
            where TRecord : unmanaged where TNumber : unmanaged {
            parameter_scalar scalar = Type.GetTypeCode(typeof(TNumber)) switch {
                TypeCode.Byte => parameter_scalar.uint8,
                TypeCode.UInt16 => parameter_scalar.uint16,
                TypeCode.UInt32 => parameter_scalar.uint32,
                TypeCode.Int32 => parameter_scalar.int32,
                TypeCode.Object when typeof(TNumber) == typeof(Half) => parameter_scalar.float16,
                _ => parameter_scalar.float32,
            };
            return new(start + Field.Offset(member), field, Unsafe.SizeOf<TNumber>() / (int)ShadingTypes.parameter_scalar_size(scalar), scalar, reach);
        }

        public (field_control Control, field_knot[] Knots) Control() {
            field_knot[] knots = [.. Field.Response.ToSeq().Bind(static curve => curve.Knots).Map(static knot => knot.Parameters())];
            return (new field_control {
                lane = Lanes is 1 && Field.Lane is FieldLane.Each ? FieldLane.X : Field.Lane, reach = Reach, offset = (uint)Offset, lanes = (ushort)Lanes,
                scalar = Scalar,
                response = Field.Response.Map(static curve => new field_response {
                    blend = curve.Blend.Parameters(),
                    measure = curve.Measure.Map(value: field_measure.value, area: field_measure.area, piece: field_measure.piece),
                }).IfNone(default(field_response)) with { knots = new() { count = (uint)knots.Length } },
            }, knots);
        }
    }

    public sealed record Reading(int Offset, Field Field) : FieldPart(Offset);

    public sealed record Showing(int Offset, Option<KernelResource> Resource) : FieldPart(Offset) {
        public Option<Picture> Picture => Resource.Bind(static held => held is Picture picture ? Some(picture) : None);
    }

    public sealed record Listing(int Offset, ReadOnlyMemory<byte> Rows, int Count) : FieldPart(Offset);
}

public class Field {
    private const float NearestLight = 1f / 1024f;

    private static readonly FrozenDictionary<Type, field_kind> s_kinds = new Dictionary<Type, field_kind> {
        [typeof(field_value)] = field_kind.value, [typeof(field_time)] = field_kind.time, [typeof(field_ramp)] = field_kind.ramp, [typeof(field_combination)] = field_kind.combination,
        [typeof(field_picture)] = field_kind.picture, [typeof(field_touches)] = field_kind.touches, [typeof(field_pressing)] = field_kind.pressing, [typeof(field_shape)] = field_kind.shape,
        [typeof(field_stroke)] = field_kind.stroke, [typeof(field_noise)] = field_kind.noise, [typeof(field_scatter)] = field_kind.scatter, [typeof(field_ornament)] = field_kind.ornament,
    }.ToFrozenDictionary();

    public Field Source { get; }
    public Type Record { get; }
    public ReadOnlyMemory<byte> Bytes { get; }
    public Seq<FieldPart> Parts { get; }
    public FieldLane Lane { get; }
    public Option<Response<Vector4>> Response { get; private init; }

    private protected Field(Type record, ReadOnlyMemory<byte> bytes, Seq<FieldPart> parts, FieldLane lane) => (Source, Record, Bytes, Parts, Lane) = (this, record, bytes, parts, lane);
    private Field(Field held, FieldLane lane) => (Source, Record, Bytes, Parts, Lane) = (held.Source, held.Record, held.Bytes, held.Parts, lane);

    public uint Kind => (uint)s_kinds.GetValueOrDefault(Record, field_kind.added);
    public Field X => new(Worked, FieldLane.X);
    public Field Y => new(Worked, FieldLane.Y);
    public Field Z => new(Worked, FieldLane.Z);
    public Field W => new(Worked, FieldLane.W);
    public Field Each => new(Worked, FieldLane.Each);
    public Field Luminance => new(Worked, FieldLane.Luminance);
    public Field Shown => field ??= Lane is FieldLane.Each && Response.IsNone ? this : Of(new field_value()).Following(static (ref held) => ref held.value, this);
    internal Field Single => Lane is FieldLane.Each ? new(this, FieldLane.Luminance) { Response = Response } : this;
    private Field Worked => Response.IsNone ? this : Shown;

    private Option<Vector4> Plain
        => Record == typeof(field_value) && Parts.IsEmpty && Lane is FieldLane.Each && Response.IsNone ? Some(MemoryMarshal.Read<field_value>(Bytes.Span).value) : None;

    public Seq<Picture> Pictures
        => Resources(Ordered(this)).Choose(static source => source is Picture picture ? Some(picture) : None).Distinct().Strict();

    public Seq<FieldPart.Following> Follows => toSeq(Parts.OfType<FieldPart.Following>());

    // --- [SOURCES]

    public static RecordField<TRecord> Of<TRecord>(TRecord record) where TRecord : unmanaged => new(record, []);

    public static RecordField<TRecord> Of<TRecord>(Func<Func<KernelResource, KernelHandle>, TRecord> record) where TRecord : unmanaged {
        BoundRecord bound = BoundRecord.Of(record);
        return new(MemoryMarshal.Read<TRecord>(bound.Bytes.Span), bound.Handles.Map(static FieldPart (slot) => new FieldPart.Showing(slot.Offset, Some(slot.Source))).Strict());
    }

    public static Field Of(Option<Picture> picture, Option<Sampling> sampling = default, float scale = 1f, float offset = 0f, Option<UnitRect> area = default)
        => Pictured(new field_picture {
            place = new field_placement { basis = area.IsSome ? field_basis.frame : field_basis.site, origin = new Vector3(area.Map(static part => part.Low.Vector).IfNone(Vector2.Zero), 0f) },
            extent = new Vector3(area.Map(static part => part.High.Vector - part.Low.Vector).IfNone(Vector2.Zero), 0f), fit = shading_picture_fit.stretched, scale = scale, offset = offset,
        }, WrapMode.Clamp, picture, sampling);

    public static Field Tiled(Picture picture, Vector2 size, Vector2 corner = default, Option<Sampling> sampling = default)
        => Pictured(new field_picture { place = new field_placement { origin = new Vector3(corner, 0f) }, extent = new Vector3(size, 0f) }, WrapMode.Periodic, Some(picture), sampling);

    public static implicit operator Field(float value) => new Vector4(value);
    public static implicit operator Field(Vector4 value) => Of(new field_value { value = value });
    public static implicit operator Field(Unicolour color) => Light(color);
    public static implicit operator Field(Picture picture) => Of(Some(picture));

    public static implicit operator Field(VolumeGrid grid)
        => Of(grid.Reading with { picture = grid.Reading.picture with { form = field_picture_form.volume } }).Showing(static (ref held) => ref held.picture, Some<KernelResource>(grid.Cells));

    internal static Vector4 Light(Unicolour color) {
        Vector4 straight = Gamut.StandardRgb.Linear(color);
        return new Vector4(straight.AsVector3() * straight.W, straight.W);
    }

    private static RecordField<field_picture> Pictured(field_picture laid, WrapMode sides, Option<Picture> picture, Option<Sampling> sampling)
        => Of(laid with {
            sides = (WrapMode[])[sides, sides, sides],
            sampling = sampling.Map(static held => held switch {
                Sampling.Nearest => field_sampling.nearest,
                Sampling.Linear => field_sampling.linear,
                Sampling.Cubic or Sampling.Lanczos => field_sampling.smooth,
            }).IfNone(field_sampling.linear),
        }).Showing(static (ref held) => ref held.picture, picture.Map(static held => (KernelResource)held));

    // --- [RESPONSES]

    public Field Through(params Seq<(float At, float Value)> points)
        => Through(new Response<float>(points.Map(static point => new Knot<float>(point.At, point.Value))) { Blend = ResponseBlend.Linear });

    public Field Through(Func<float, float> level, float length = 1f, int samples = 65)
        => Through(Fraction.Partition(samples).Map(share => (length * share, level(share))));

    public Field Through(Response<float> numbers) => Answered(Worked, numbers.Map(static number => new Vector4(number)));
    public Field Through(Response<Vector4> vectors) => Answered(Worked.Single, vectors);

    public Field Through(Response<Unicolour> colors) {
        Response<Vector4> stated = colors.Map(Light);
        return Through((stated.Blend == ResponseBlend.Perceptual && stated.Knots.Exists(knot => knot.Value.W != stated.Knots[0].Value.W))
            || (stated.Blend == ResponseBlend.Pigment && stated.Knots.Exists(static knot => knot.Value.W < 1f))
            ? stated with { Blend = ResponseBlend.Linear, Knots = Interpolated(stated.Knots, (_, _, at) => colors.At(at).Map(Light)) }
            : stated);
    }

    internal static Seq<Knot<Vector4>> Interpolated(Seq<Knot<Vector4>> knots, Func<Knot<Vector4>, Knot<Vector4>, double, Option<Vector4>> sample) {
        return knots.Take(1) + knots.Zip(knots.Tail).Bind(span => Between(span.First, span.Second));

        Seq<Knot<Vector4>> Between(Knot<Vector4> low, Knot<Vector4> high) {
            return high.At <= low.At ? Seq(high)
                : Fraction.Sampled(at => (float)at switch {
                    0f => Some(low.Value),
                    1f => Some(high.Value),
                    _ => sample(low, high, Position(at)),
                }, Near).Map(points => points.Tail.Map(point => new Knot<Vector4>(Position(point.At), point.Value))).IfNone(Seq(high));

            double Position(Fraction at) => double.Lerp(low.At, high.At, at);
        }
    }

    public Fin<Field> Through(ColorRamp ramp) => Ramped(ramp).Map(colors => Through(colors));

    internal static Fin<Response<Vector4>> Ramped(ColorRamp ramp)
        => from _ in Fault.Unless(!ramp.Stops.IsEmpty, ImagingReason.NoSamples, ramp)
           from stops in ramp.Dense(Light, Near, linear: static (_, space) => space is ColourSpace.RgbLinear).ToFin(Fault.Of(ImagingReason.Unsupported, ramp))
           let colors = stops.Map(static stop => new Knot<Vector4>((float)stop.At, stop.Color)).Strict()
           let under = ramp.Under.ToSeq().Bind(color => Seq(new Knot<Vector4>(0d, Light(color)), colors[0] with { At = 0d }))
           let over = ramp.Over.ToSeq().Bind(color => Seq(colors[^1] with { At = 1d }, new Knot<Vector4>(1d, Light(color))))
           select new Response<Vector4>((under + colors + over).Strict()) { Blend = ResponseBlend.Linear };

    private static Field Answered(Field read, Response<Vector4> response) => new(read, read.Lane) { Response = Some(response) };

    private static bool Near(Vector4 low, Vector4 high, Vector4 actual, double at)
        => Vector4.LessThanOrEqualAll(Vector4.Abs(Vector4.Lerp(low, high, (float)at) - actual), new Vector4(NearestLight) + 0.005f * Vector4.Abs(actual));

    // --- [COMBINATIONS]

    public static Field operator +(Field first, Field second) => Joined(field_operation.sum, first, second, static (value, amount) => value + amount);
    public static Field operator -(Field first, Field second) => Joined(field_operation.difference, first, second, static (value, amount) => value - amount);
    public static Field operator *(Field first, Field second) => Joined(field_operation.product, first, second, static (value, amount) => value * amount);
    public static Field operator /(Field first, Field second) => Joined(field_operation.quotient, first, second);

    public static Field Min(Field first, Field second, float softness = 0f) => Joined(field_operation.least, first, second, softness: softness);
    public static Field Max(Field first, Field second, float softness = 0f) => Joined(field_operation.greatest, first, second, softness: softness);
    public static Field Above(Field first, Field second, float softness = 0f) => Joined(field_operation.above, first, second, softness: softness);
    public static Field Abs(Field value, float level = 0f) => Joined(field_operation.apart, value, level);
    public static Field Pow(Field value, Field exponent) => Joined(field_operation.power, value, exponent);
    public static Field Hypot(Field x, Field y) => Joined(field_operation.length, x, y);
    public static Field Heading(Field x, Field y) => Joined(field_operation.heading, x, y);
    public static Field Either(Field first, Field second) => Joined(field_operation.united, first, second);

    public static Field Lerp(Field first, Field second, Field share)
        => share.Plain.Match(Some: amount => Joined(field_operation.over, first, second, share: amount.X), None: () => Joined(field_operation.over, first, second, within: Some(share)));

    public Field Over(Field under) => Worked + under * (1f - W);

    public Field Repeated(float length, bool mirrored = false)
        => Of(new field_ramp { past = mirrored ? field_repeat.mirrored : field_repeat.repeated, end = new Vector3(length, 0f, 0f) }).Reading(static (ref held) => ref held.along, this);

    private static Field Joined(
        field_operation operation, Field first, Field second, Func<Vector4, Vector4, Vector4>? moved = null, float share = 1f, float softness = 0f, Option<Field> within = default) {
        Option<Vector4> plain = second.Plain;
        return (from change in Optional(moved)
                from amount in plain
                from curve in first.Response.Filter(static held => !held.Knots.IsEmpty && held.Blend != ResponseBlend.Pigment && held.Blend != ResponseBlend.Perceptual)
                select Answered(first, curve.Map(value => change(value, amount)))).IfNone(Stepped);

        Field Stepped() {
            (Field left, Field right, Option<Field> mask) = (first.Worked, second.Worked, within.Map(static held => held.Worked.Single));
            RecordField<field_combination> started = Of(new field_combination {
                operation = operation, first_lane = left.Lane, second_lane = right.Lane, mask_lane = mask.Map(static read => read.Lane).IfNone(FieldLane.X),
                other = plain.IfNone(Vector4.Zero), share = share, softness = softness,
            }).Reading(static (ref joined) => ref joined.first, left.Source);
            RecordField<field_combination> both = plain.IsSome ? started : started.Reading(static (ref joined) => ref joined.second, right.Source);
            return mask.Fold(both, static (joined, read) => joined.Reading(static (ref combination) => ref combination.mask, read.Source));
        }
    }

    // --- [PICTURES]

    public Picture.Pattern Measured(PixelExtent extent) => new(extent, this) { Stated = new PixelContent.Values() };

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

    // --- [ORDER]

    public byte[] Written(Func<Field, uint> number, Func<KernelResource, nint> shown, Func<ReadOnlyMemory<byte>, nint> rows) {
        byte[] bytes = Bytes.ToArray();
        _ = Parts.Iter(part => {
            switch (part) {
                case FieldPart.Following:
                    break;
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
            }
        });
        return bytes;
    }

    public static int Offset<TRecord, TMember>(FieldMember<TRecord, TMember> member) where TRecord : unmanaged where TMember : unmanaged {
        TRecord record = default;
        return (int)Unsafe.ByteOffset(ref Unsafe.As<TRecord, byte>(ref record), ref Unsafe.As<TMember, byte>(ref member(ref record)));
    }

    public static Seq<KernelResource> Resources(Seq<Field> fields)
        => fields.Bind(static field => field.Parts.Choose(static part => part is FieldPart.Showing shown ? shown.Resource : None));

    public static Seq<Field> Ordered(params Seq<Field> fields) {
        return fields.Fold((Seen: ImmutableHashSet.Create<Field>(ReferenceEqualityComparer.Instance), Steps: Seq<Field>()), Visited).Steps;

        static (ImmutableHashSet<Field> Seen, Seq<Field> Steps) Visited((ImmutableHashSet<Field> Seen, Seq<Field> Steps) held, Field field)
            => held.Seen.Contains(field.Source) ? held : field.Parts.Fold(held, static (prior, part) => part switch {
                FieldPart.Following follow => Visited(prior, follow.Field),
                FieldPart.Reading read => Visited(prior, read.Field),
                FieldPart.Showing or FieldPart.Listing => prior,
            }).Map((seen, steps) => (seen.Add(field.Source), steps.Add(field.Source)));
    }
}

public sealed class RecordField<TRecord> : Field where TRecord : unmanaged {
    private readonly TRecord _record;

    internal RecordField(TRecord record, Seq<FieldPart> parts)
        : base(typeof(TRecord), MemoryMarshal.AsBytes(new ReadOnlySpan<TRecord>(in record)).ToArray(), parts, record is field_value or field_picture or field_combination ? FieldLane.Each : FieldLane.X) => _record = record;

    public RecordField<TRecord> Following<TNumber>(FieldMember<TRecord, TNumber> member, Field field, FieldReach reach = FieldReach.Texel) where TNumber : unmanaged {
        FieldPart.Following part = FieldPart.Following.Of(member, field, reach: reach);
        return With(part is { Lanes: 1, Field.Lane: FieldLane.Each } ? part with { Field = field.Single } : part);
    }

    public RecordField<TRecord> Following(FieldMember<TRecord, float> member, VaryingNumber number)
        => number.Followed.Fold(this, (held, value) => held.Following(member, value));

    public RecordField<TRecord> Reading(FieldMember<TRecord, uint> member, Field field)
        => With(new FieldPart.Reading(Offset(member), field is { Lane: FieldLane.X, Response.IsNone: true } ? field : field.Shown));

    public RecordField<TRecord> Showing<TSlot>(FieldMember<TRecord, TSlot> member, Option<KernelResource> resource) where TSlot : unmanaged
        => With(new FieldPart.Showing(Offset(member), resource));

    public RecordField<TRecord> Listing<TRows, TRow>(FieldMember<TRecord, TRows> member, params ReadOnlySpan<TRow> rows) where TRows : unmanaged where TRow : unmanaged
        => With(new FieldPart.Listing(Offset(member), MemoryMarshal.AsBytes(rows).ToArray(), rows.Length));

    public RecordField<TRecord> With(Func<TRecord, TRecord> change) => new(change(_record), Parts);
    private RecordField<TRecord> With(FieldPart part) => new(_record, Parts.Add(part));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FieldResponses {
    extension(ResponseBlend blend) {
        public field_blend Parameters()
            => blend.Map(smooth: field_blend.smooth, linear: field_blend.linear, step: field_blend.step, pigment: field_blend.pigment, perceptual: field_blend.perceptual);
    }

    extension(Knot<Vector4> knot) {
        public field_knot Parameters() => new() { at = (float)knot.At, value = knot.Value };
    }
}
