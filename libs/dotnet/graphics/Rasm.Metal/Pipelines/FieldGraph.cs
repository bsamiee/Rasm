using System.Collections.Generic;
using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Number of a record that follows a field, with the points of its answer. No points pass the field through")]
internal sealed record FieldFollower(field_control Control, params Seq<field_knot> Knots);

[Description("Field of a graph: its record with the pictures it reads, its lists, and the numbers of it that follow earlier fields")]
internal sealed record FieldNode<TSource>(uint Kind, BoundRecord<TSource> Record) where TSource : notnull {
    internal Seq<(int Offset, KernelRows.Stated Rows)> Lists { get; init; }
    internal Seq<FieldFollower> Followers { get; init; }

    [Description("Picture laid whole over the one it is read for, each lane as it is stored")]
    internal static FieldNode<TSource> Over(TSource picture)
        => new((uint)field_kind.picture, BoundRecord.Of<field_picture, TSource>(new field_picture {
            fit = picture_fit.stretched, across = WrapMode.Clamp.Code, down = WrapMode.Clamp.Code, sampling = field_sampling.linear,
        }) with { Handles = [((int)Marshal.OffsetOf<field_picture>(nameof(field_picture.picture)), picture)] });
}

[Description("Fields that numbers of a record follow, each reading those before it alone")]
internal sealed record FieldGraph<TSource>(params Seq<FieldNode<TSource>> Fields) where TSource : notnull {
    internal Seq<FieldFollower> Followers { get; init; }

    [Description("Numbers of the fields a caller reads itself, counted from 1")]
    internal Seq<uint> Results { get; init; }

    [Description("Types a native library adds after the shared ones, and their count")]
    internal (nint Types, int Count) Added { get; init; }
    internal Seq<(uint Field, field_measure Measure, field_distribution Distribution)> Measurements { get; init; }

    [Description("Width and height of the picture an effect lies on, in the lengths of its site")]
    internal Vector2 Extent { get; init; }
    internal float Time { get; init; }
    internal float Shutter { get; init; }

    // --- [LOWERING]

    [Description("The record with numbers that are even everywhere in place. The chain the others follow stands behind it with its pictures, as far on as the word at the offset states")]
    internal unsafe Fin<(BoundRecord<TSource> Record, field_lowered Chain)> Lowered(BoundRecord<TSource> record, int offset) {
        List<object> held = [];
        Seq<TSource> sources = Fields.Bind(static node => node.Record.Handles.Map(static handle => handle.Source)).Strict();
        Seq<int> firsts = Fields.Scan(1, static (count, node) => count + node.Record.Handles.Count).Strict();
        byte[] answered = Pinned(record.Bytes.Span);
        field_graph graph = new() {
            fields = Rows(Fields.Map((node, index) => Node(node, firsts[index]))), field_count = (nuint)Fields.Count,
            controls = Rows(Followers.Map(Control)), control_count = (nuint)Followers.Count,
            results = Rows(Results), result_count = (nuint)Results.Count,
            added = (field_type*)Added.Types, added_count = (nuint)Added.Count,
            measurements = Rows(Measurements.Map(row => new field_measurement { field = row.Field, measure = row.Measure, distribution = Rows(Seq(row.Distribution)) })),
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
            .Map(_ => (lowered.bytes is 0u ? record with { Bytes = answered } : Joined(), lowered));

        BoundRecord<TSource> Joined() {
            int start = checked((answered.Length + (int)ShadingTypes.field_alignment - 1) / (int)ShadingTypes.field_alignment * (int)ShadingTypes.field_alignment);
            int stride = Unsafe.SizeOf<metal_table_texture>();
            byte[] bytes = [.. answered, .. new byte[start - answered.Length], .. chain, .. new byte[slots.Length * stride]];
            MemoryMarshal.Write(bytes.AsSpan(offset), (uint)start);
            return new(bytes, record.Handles + toSeq(slots).Map((slot, index) => (start + chain.Length + index * stride, sources[(int)(nint)slot.texture - 1])).Strict());
        }

        field_node Node(FieldNode<TSource> node, int first) {
            byte[] bytes = Pinned(node.Record.Bytes.Span);
            node.Record.Handles.Map((handle, index) => (handle.Offset, Number: (nint)(first + index))).Iter(row => MemoryMarshal.Write(bytes.AsSpan(row.Offset), row.Number));
            node.Lists.Iter(list => {
                MemoryMarshal.Write(bytes.AsSpan(list.Offset), (nint)Address(Pinned(list.Rows.Bytes.Span)));
                MemoryMarshal.Write(bytes.AsSpan(list.Offset + sizeof(nint)), (uint)list.Rows.Count);
            });
            return new() { type = node.Kind, record = Address(bytes), controls = Rows(node.Followers.Map(Control)), control_count = (uint)node.Followers.Count };
        }

        field_control Control(FieldFollower follower)
            => follower.Control with { response = follower.Control.response with { knots = new() { first = Rows(follower.Knots), count = (uint)follower.Knots.Count } } };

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

internal static class FollowedNumbers {
    extension<TSource>(BoundRecord<TSource> record) where TSource : notnull {
        [Description("The record with the number at one offset following the picture it varies with. The word at the other states where the chain begins")]
        internal Fin<BoundRecord<TSource>> Following(VaryingNumber number, Func<Picture, TSource> source, int at, int offset)
            => number.Coverage.Filter(_ => number.IsVarying).Match<Fin<BoundRecord<TSource>>>(
                Some: coverage => new FieldGraph<TSource>(FieldNode<TSource>.Over(source(coverage))) {
                    Followers = [new FieldFollower(
                        new field_control {
                            field = 1u, lane = field_lane.x, offset = (uint)at, lanes = 1u, scalar = parameter_scalar.float32, response = new() { blend = field_blend.linear },
                        },
                        new field_knot { at = 0f, value = new Vector4(number.Value * number.Least) }, new field_knot { at = 1f, value = new Vector4(number.Value) })],
                }.Lowered(record, offset).Map(static held => held.Record),
                None: () => record);
    }
}
