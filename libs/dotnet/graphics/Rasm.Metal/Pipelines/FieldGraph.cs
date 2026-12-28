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

[Description("Fields a caller reads itself, by their numbers from 1, and fields that numbers of its record follow")]
internal sealed record FieldGraph(params Seq<Field> Results) {
    internal Seq<FieldControl> Controls { get; init; }

    [Description("Types a native library adds after the shared ones, and their count")]
    internal (nint Types, int Count) Added { get; init; }
    internal Seq<(Field Field, field_measure Measure, field_distribution Distribution)> Measurements { get; init; }

    [Description("Width and height of the picture an effect lies on, in the lengths of its site")]
    internal Vector2 Extent { get; init; }
    internal float Time { get; init; }
    internal float Shutter { get; init; }

    internal bool IsEmpty => Results.IsEmpty && Controls.IsEmpty;

    // --- [LOWERING]

    internal Fin<FieldChain<Picture>> Lowered(ReadOnlyMemory<byte> record = default) => IsEmpty ? new FieldChain<Picture>(record, default, []) : Chained(record);

    private unsafe Fin<FieldChain<Picture>> Chained(ReadOnlyMemory<byte> record) {
        List<object> held = [];
        List<Picture> sources = [];
        List<Field> fields = [.. Field.Ordered(Results + Controls.Map(static control => control.Field) + Measurements.Map(static row => row.Field))];
        byte[] answered = Pinned(record.Span);
        field_graph graph = new() {
            fields = Rows(toSeq(fields).Map(Node)), field_count = (nuint)fields.Count,
            controls = Rows(Controls.Map(Control)), control_count = (nuint)Controls.Count,
            results = Rows(Results.Map(Number)), result_count = (nuint)Results.Count,
            added = (field_type*)Added.Types, added_count = (nuint)Added.Count,
            measurements = Rows(Measurements.Map(row => new field_measurement { field = Number(row.Field), measure = row.Measure, distribution = Rows(Seq(row.Distribution)) })),
            measurement_count = (nuint)Measurements.Count,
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

        uint Number(Field field) => (uint)fields.IndexOf(field) + 1u;

        field_node Node(Field field) {
            byte[] bytes = Pinned(field.Record.Span);
            toSeq(field.Parts.OfType<FieldPart.Reading>()).Iter(read => MemoryMarshal.Write(bytes.AsSpan(read.Offset), Number(read.Field)));
            toSeq(field.Parts.OfType<FieldPart.Showing>()).Iter(shown => shown.Picture.Iter(picture => {
                sources.Add(picture);
                MemoryMarshal.Write(bytes.AsSpan(shown.Offset), (nint)sources.Count);
            }));
            toSeq(field.Parts.OfType<FieldPart.Listing>()).Iter(list => {
                MemoryMarshal.Write(bytes.AsSpan(list.Offset), (nint)Address(Pinned(list.Rows.Span)));
                MemoryMarshal.Write(bytes.AsSpan(list.Offset + sizeof(nint)), (uint)list.Count);
            });
            Seq<field_control> controls = toSeq(field.Parts.OfType<FieldPart.Following>()).Map(part => Control(part.Control)).Strict();
            return new() { type = (uint)field.Kind, record = Address(bytes), controls = Rows(controls), control_count = (uint)controls.Count };
        }

        field_control Control(FieldControl control)
            => new() {
                field = Number(control.Field), lane = control.Lane, reach = control.Reach, offset = (uint)control.Offset, lanes = (uint)control.Lanes, scalar = control.Scalar,
                rows = control.Within.Map(static place => (uint)place.List + 1u).IfNone(0u), row = control.Within.Map(static place => (uint)place.Row).IfNone(0u),
                response = control.Answer.Map(answer => new field_response {
                    blend = answer.Blend, measure = answer.Measure, knots = new() { first = Rows(answer.Knots), count = (uint)answer.Knots.Count },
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
            => number.Followed.Fold(graph, (held, follows) => held with {
                Controls = held.Controls.Add(FieldControl.Of(member, follows.Field, follows.Answer, reach: reach) with { Offset = start + FieldControl.Place(member) }),
            });
    }

    extension<TSource>(BoundRecord<TSource> record) where TSource : notnull {
        [Description("The record with a number following the picture it varies with. The word at the offset states where the chain begins")]
        internal Fin<BoundRecord<TSource>> Following<TRecord>(VaryingNumber number, Func<Picture, TSource> source, FieldMember<TRecord, float> member, FieldMember<TRecord, uint> start)
            where TRecord : unmanaged
            => number.Followed.IsNone ? record : new FieldGraph().Following(number, member).Lowered(record.Bytes)
                .Map(chain => chain.Behind(record.Handles, source, Some(FieldControl.Place(start))));
    }
}
