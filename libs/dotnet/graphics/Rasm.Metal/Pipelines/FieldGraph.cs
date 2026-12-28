using System.Collections.Frozen;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lowered graph: the record with its even numbers in place, the chain that answers the others, and the pictures the chain reads by number")]
internal sealed record FieldChain<TSource>(ReadOnlyMemory<byte> Record, ReadOnlyMemory<byte> Bytes, Seq<TSource> Pictures) where TSource : notnull {
    [Description("The record with the chain and the handles of its pictures behind it. A word of the record at the offset states how far on the chain begins")]
    internal BoundRecord<TBound> Behind<TBound>(Seq<(int Offset, TBound Source)> handles, Func<TSource, TBound> bind, Option<int> offset = default) {
        int start = checked((Record.Length + ShadingTypes.field_alignment - 1) / ShadingTypes.field_alignment * ShadingTypes.field_alignment);
        int stride = Unsafe.SizeOf<metal_table_texture>();
        byte[] bytes = [.. Record.Span, .. new byte[start - Record.Length], .. Bytes.Span, .. new byte[Pictures.Count * stride]];
        offset.Iter(at => MemoryMarshal.Write(bytes.AsSpan(at), (uint)start));
        return Bytes.IsEmpty ? new(Record, handles) : new(bytes, handles + Pictures.Map((picture, index) => (start + Bytes.Length + index * stride, bind(picture))).Strict());
    }

    internal IO<FieldChain<TBound>> Bound<TBound>(Func<TSource, IO<TBound>> bind) where TBound : notnull => Pictures.MapM(bind).Map(bound => new FieldChain<TBound>(Record, Bytes, bound));
}

[Description("Numbers side by side in a record that follow a field, by the bytes before them")]
internal sealed record FieldControl(Field Field, int Offset, int Lanes) {
    internal field_reach Reach { get; init; }
    internal parameter_scalar Scalar { get; init; }

    internal static FieldControl Of<TRecord, TNumber>(FieldMember<TRecord, TNumber> member, Field field) where TRecord : unmanaged where TNumber : unmanaged
        => new(field, FieldRecord.Offset(member), Unsafe.SizeOf<TNumber>() / sizeof(float));
}

[Description("Fields a caller reads itself, by their numbers from 1, and fields that numbers of its record follow")]
internal sealed record FieldGraph(params Seq<Field> Results) {
    private static readonly FrozenDictionary<Type, field_kind> s_kinds = new Dictionary<Type, field_kind> {
        [typeof(field_value)] = field_kind.value, [typeof(field_time)] = field_kind.time, [typeof(field_ramp)] = field_kind.ramp, [typeof(field_combination)] = field_kind.combination,
        [typeof(field_picture)] = field_kind.picture, [typeof(field_touches)] = field_kind.touches, [typeof(field_pressing)] = field_kind.pressing, [typeof(field_shape)] = field_kind.shape,
        [typeof(field_stroke)] = field_kind.stroke, [typeof(field_noise)] = field_kind.noise, [typeof(field_scatter)] = field_kind.scatter, [typeof(field_ornament)] = field_kind.ornament,
    }.ToFrozenDictionary();

    internal Seq<FieldControl> Controls { get; init; }

    [Description("Types a native library adds after the shared ones, and their count")]
    internal (nint Types, int Count) Added { get; init; }

    [Description("Width and height of the picture an effect lies on, in the lengths of its site")]
    internal Vector2 Extent { get; init; }
    internal float Time { get; init; }
    internal float Shutter { get; init; }

    // --- [LOWERING]

    internal Fin<FieldChain<Picture>> Lowered(ReadOnlyMemory<byte> record = default) => Results.IsEmpty && Controls.IsEmpty ? new FieldChain<Picture>(record, default, []) : Chained(record);

    private unsafe Fin<FieldChain<Picture>> Chained(ReadOnlyMemory<byte> record) {
        List<object> held = [];
        List<Picture> sources = [];
        Seq<FieldRecord> results = Results.Map(static field => field.Shown.Record).Strict();
        List<FieldRecord> fields = [.. FieldRecord.Ordered(results + Controls.Map(static control => control.Field.Record))];
        byte[] answered = Pinned(record.Span);
        field_graph graph = new() {
            fields = Rows(toSeq(fields).Map(Node)), field_count = (nuint)fields.Count,
            controls = Rows(Controls.Map(Control)), control_count = (nuint)Controls.Count,
            results = Rows(results.Map(Number)), result_count = (nuint)results.Count,
            added = (field_type*)Added.Types, added_count = (nuint)Added.Count,
            extent = Extent, time = Time, shutter = Shutter,
        };
        field_storage unknown = default;
        field_lowered sized = NativeMethods.field_graph_lower(&graph, &unknown);
        byte[] chain = Pinned<byte>(new byte[sized.bytes]);
        field_picture_slot[] slots = Pinned<field_picture_slot>(new field_picture_slot[sized.pictures]);
        field_storage room = new() {
            record = Address(answered), bytes = Address(chain), capacity = sized.bytes, pictures = Address(slots), picture_capacity = sized.pictures,
        };
        field_lowered lowered = sized.refusal is field_refusal.none ? NativeMethods.field_graph_lower(&graph, &room) : sized;
        GC.KeepAlive(held);
        return Fault.Unless(lowered.refusal is field_refusal.none, MetalReason.Invalid, (lowered.refusal, lowered.field, lowered.reason, lowered.entry, lowered.part))
            .Map(_ => new FieldChain<Picture>(answered, chain, toSeq(slots).Map(slot => sources[(int)(nint)slot.texture - 1]).Strict()));

        uint Number(FieldRecord field) => (uint)fields.IndexOf(field) + 1u;

        field_node Node(FieldRecord field) {
            byte[] bytes = Pinned(field.Bytes.Span);
            Linked<FieldPart.Reading>().Iter(read => MemoryMarshal.Write(bytes.AsSpan(read.Offset), Number(read.Record)));
            Linked<FieldPart.Showing>().Iter(shown => shown.Picture.Iter(picture => {
                sources.Add(picture);
                MemoryMarshal.Write(bytes.AsSpan(shown.Offset), (nint)sources.Count);
            }));
            Linked<FieldPart.Listing>().Iter(list => {
                MemoryMarshal.Write(bytes.AsSpan(list.Offset), (nint)Address(Pinned(list.Rows.Span)));
                MemoryMarshal.Write(bytes.AsSpan(list.Offset + sizeof(nint)), (uint)list.Count);
            });
            Seq<field_control> controls = Linked<FieldPart.Following>().Map(static part => new FieldControl(part.Field, part.Offset, part.Lanes) {
                Reach = part.Once ? field_reach.surface : field_reach.texel,
                Scalar = part.Number == typeof(uint) ? parameter_scalar.uint32 : part.Number == typeof(int) ? parameter_scalar.int32 : parameter_scalar.float32,
            }).Map(Control).Strict();
            return new() {
                type = (uint)(s_kinds.TryGetValue(field.Type, out field_kind kind) ? kind : field_kind.added), record = Address(bytes), controls = Rows(controls), control_count = (uint)controls.Count,
            };

            Seq<TPart> Linked<TPart>() where TPart : FieldPart => field.Parts.Choose(static part => part is TPart linked ? Some(linked) : None);
        }

        field_control Control(FieldControl control)
            => new() {
                field = Number(control.Field.Record), lane = control is { Lanes: 1, Field.Lane: FieldLane.Each } ? field_lane.x : (field_lane)control.Field.Lane,
                reach = control.Reach, offset = (uint)control.Offset, lanes = (uint)control.Lanes, scalar = control.Scalar,
                response = control.Field.Response.Map(curve => new field_response {
                    blend = curve.Blend.Map(smooth: field_blend.smooth, linear: field_blend.linear, step: field_blend.step, pigment: field_blend.pigment, perceptual: field_blend.perceptual),
                    measure = curve.Measure.Map(value: field_measure.value, area: field_measure.area, piece: field_measure.piece),
                    knots = new() { first = Rows(curve.Knots.Map(static knot => new field_knot { at = (float)knot.At, value = knot.Value })), count = (uint)curve.Knots.Count },
                }).IfNone(default(field_response)),
            };

        T* Rows<T>(Seq<T> rows) where T : unmanaged => Address(Pinned<T>([.. rows]));

        T[] Pinned<T>(ReadOnlySpan<T> rows) where T : unmanaged {
            T[] copy = GC.AllocateUninitializedArray<T>(rows.Length, pinned: true);
            rows.CopyTo(copy);
            held.Add(copy);
            return copy;
        }

        static T* Address<T>(T[] pinned) where T : unmanaged => pinned.Length is 0 ? null : (T*)Marshal.UnsafeAddrOfPinnedArrayElement(pinned, 0);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DrawnEffect {
    [Description("Linear colors as an effect reads them, their light times their coverage")]
    internal static ReadOnlyMemory<byte> Inks(ReadOnlySpan<Vector4> colors) {
        Vector4[] lit = System.Array.ConvertAll(colors.ToArray(), static color => new Vector4(color.AsVector3() * color.W, color.W));
        Half[] inks = new Half[4 * lit.Length];
        TensorPrimitives.ConvertToHalf(MemoryMarshal.Cast<Vector4, float>(lit), inks);
        return MemoryMarshal.AsBytes<Half>(inks).ToArray();
    }

    [Description("Whether a pixel of a picture this large can visit every place an effect asks for, as the library that draws it counts them. Past that, elements would go missing. "
        + "A refusal names the control to change and the nearest value that passes")]
    internal static unsafe Fin<Unit> Fits<T>(string check, Func<Func<Picture, metal_table_texture>, T> record, PixelExtent extent) where T : unmanaged {
        T stated = record(static _ => new metal_table_texture { handle = ulong.MaxValue });
        scheduling_refusal refusal = default;
        return ((delegate* unmanaged[Cdecl]<void*, uint, uint, scheduling_refusal*, byte>)BundledNativeLibrary.Export(check))(&stated, (uint)extent.Width, (uint)extent.Height, &refusal) is not 0
            ? unit
            : PlannedOperation.Refused(refusal);
    }

    [Description("Kernel of an effect whose numbers follow fields, on a canvas where every pixel is a point. Followers count their offsets from the record of the effect. "
        + "A window draws its part of a larger canvas, and what the effect reads behind its record stands in the steps")]
    internal static unsafe Fin<KernelRecord> Of<T>(
        ShaderFunction even, ShaderFunction varied, Func<Func<KernelSource, metal_table_texture>, T> record, FieldGraph graph, ReadOnlyMemory<byte> colors,
        Option<(PixelExtent Drawn, PixelExtent Canvas, Point Origin)> window = default, Seq<BoundRecord<KernelSource>> steps = default) where T : unmanaged {
        BoundRecord<KernelSource> stated = BoundRecord.Of<T, KernelSource>(bind => record(source => bind(source)));
        byte[] whole = [
            .. MemoryMarshal.AsBytes<effect_placement>([
                new() {
                    mix = 1f, reads = 1u, blending = new Blending_parameters { mode = Blending_mode_code.normal }, time = graph.Time, shutter = graph.Shutter, pixel = 1f,
                    margin = window.Map(static held => -new Vector4(
                        held.Origin.X, held.Origin.Y, held.Canvas.Width - held.Origin.X - held.Drawn.Width, held.Canvas.Height - held.Origin.Y - held.Drawn.Height)).IfNone(Vector4.Zero),
                    across = metal_wrap_mode_code.clamp, down = metal_wrap_mode_code.clamp,
                },
            ]), .. stated.Bytes.Span,
        ];
        return (graph with { Controls = graph.Controls.Map(static control => control with { Offset = control.Offset + sizeof(effect_placement) }) }).Lowered(whole).Map(chain => new KernelRecord(chain.Bytes.IsEmpty ? even : varied) with {
            Record = new(Placed(chain), []),
            Buffers = [
                (stated with { Bytes = chain.Record[sizeof(effect_placement)..] }).Followed(steps), new BoundRecord<KernelSource>(colors, []),
                new BoundRecord<KernelSource>(new byte[int.Max(chain.Pictures.Count, 1) * sizeof(metal_table_texture)],
                    chain.Pictures.Map(static (picture, index) => (index * sizeof(metal_table_texture), (KernelSource)picture)).Strict()),
            ],
        });

        byte[] Placed(FieldChain<Picture> chain) {
            Vector4 area = window.Map(static held => new Vector4(-held.Origin.X, -held.Origin.Y, held.Canvas.Width, held.Canvas.Height)
                / new Vector4(held.Drawn.Width, held.Drawn.Height, held.Drawn.Width, held.Drawn.Height)).IfNone(new Vector4(0f, 0f, 1f, 1f));
            ReadOnlySpan<byte> parts = MemoryMarshal.AsBytes<effect_picture_part>([.. chain.Pictures.Map(_ => new effect_picture_part { area = area })]);
            int start = (sizeof(effect_placement) + parts.Length + ShadingTypes.field_alignment - 1) / ShadingTypes.field_alignment * ShadingTypes.field_alignment;
            effect_placement placement = MemoryMarshal.Read<effect_placement>(chain.Record.Span) with { chain = chain.Bytes.IsEmpty ? 0u : (uint)start };
            return [.. MemoryMarshal.AsBytes<effect_placement>([placement]), .. parts, .. new byte[start - sizeof(effect_placement) - parts.Length], .. chain.Bytes.Span];
        }
    }
}

internal static class FollowedNumbers {
    extension(FieldGraph graph) {
        [Description("The graph with a number of a record that varies with a picture")]
        internal FieldGraph Following<TRecord>(VaryingNumber number, FieldMember<TRecord, float> member, int start = 0, field_reach reach = field_reach.texel) where TRecord : unmanaged
            => number.Followed.Fold(graph, (held, follows) => held with { Controls = held.Controls.Add(FieldControl.Of(member, follows) with { Offset = start + FieldRecord.Offset(member), Reach = reach }) });
    }

    extension<TSource>(BoundRecord<TSource> record) where TSource : notnull {
        [Description("The record with a number following the picture it varies with. The word at the offset states where the chain begins")]
        internal Fin<BoundRecord<TSource>> Following<TRecord>(VaryingNumber number, Func<Picture, TSource> source, FieldMember<TRecord, float> member, FieldMember<TRecord, uint> start)
            where TRecord : unmanaged
            => number.Followed.IsNone ? record : new FieldGraph().Following(number, member).Lowered(record.Bytes)
                .Map(chain => chain.Behind(record.Handles, source, Some(FieldRecord.Offset(start))));
    }
}
