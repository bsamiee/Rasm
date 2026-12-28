using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Number of a record that follows a field, with the points of its answer. No points pass the field through")]
internal sealed record FieldFollower(field_control Control, params Seq<field_knot> Knots) {
    [Description("A number of a record by the name of its member, along straight lines between the points")]
    internal static FieldFollower Of<T>(uint field, string member, field_lane lane = field_lane.x, params Seq<field_knot> knots) where T : unmanaged
        => new(new field_control {
            field = field, lane = lane, lanes = 1u, scalar = parameter_scalar.float32, offset = (uint)Marshal.OffsetOf<T>(member), response = new() { blend = field_blend.linear },
        }, knots);
}

[Description("Field of a graph: its record with the pictures it reads, its lists, and the numbers of it that follow earlier fields")]
internal sealed record FieldNode<TSource>(uint Kind, BoundRecord<TSource> Record) where TSource : notnull {
    internal Seq<(int Offset, KernelRows.Stated Rows)> Lists { get; init; }
    internal Seq<FieldFollower> Followers { get; init; }

    internal static FieldNode<TSource> Of<T>(field_kind kind, T record) where T : unmanaged => new((uint)kind, BoundRecord.Of<T, TSource>(record));

    [Description("Picture that moves a number between the share it keeps where the picture is 0 and the whole of it where the picture is 1")]
    internal static FieldNode<TSource> Of(TSource picture, float value, float least, field_basis basis = field_basis.site)
        => Over(Some(picture), basis: basis, scale: value * (1f - least), offset: value * least);

    [Description("Picture laid whole over the one it is read for, each lane as it is stored. Without one, the picture under the effect. Over a frame it lies on the view, whatever the points stand for. A scale and an offset turn what is stored into the quantity")]
    internal static FieldNode<TSource> Over(
        Option<TSource> picture, field_sampling sampling = field_sampling.linear, field_basis basis = field_basis.site, float scale = 0f, float offset = 0f) {
        metal_wrap_mode_code edge = WrapMode.Clamp.Code;
        FieldNode<TSource> whole = Of(field_kind.picture, new field_picture {
            place = new field_placement { basis = basis }, extent = basis is field_basis.frame ? new Vector3(1f, 1f, 0f) : Vector3.Zero, fit = picture_fit.stretched, sides = new[] { edge, edge, edge }, sampling = sampling,
            scale = scale, offset = offset,
        });
        return whole with { Record = whole.Record with { Handles = picture.ToSeq().Map(static read => ((int)Marshal.OffsetOf<field_picture>(nameof(field_picture.picture)), read)).Strict() } };
    }
}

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

    internal unsafe Fin<FieldChain<TSource>> Lowered(ReadOnlyMemory<byte> record = default) {
        List<object> held = [];
        Seq<TSource> sources = Fields.Bind(static node => node.Record.Handles.Map(static handle => handle.Source)).Strict();
        Seq<int> firsts = Fields.Scan(1, static (count, node) => count + node.Record.Handles.Count).Strict();
        byte[] answered = Pinned(record.Span);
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
            .Map(_ => new FieldChain<TSource>(answered, chain, toSeq(slots).Map(slot => sources[(int)(nint)slot.texture - 1]).Strict()));

        field_node Node(FieldNode<TSource> node, int first) {
            byte[] bytes = Pinned(node.Record.Bytes.Span);
            node.Record.Handles.Map((handle, index) => (handle.Offset, Number: (nint)(first + index))).Iter(row => MemoryMarshal.Write(bytes.AsSpan(row.Offset), row.Number));
            node.Lists.Iter(list => {
                MemoryMarshal.Write(bytes.AsSpan(list.Offset), (nint)Address(Pinned(list.Rows.Record.Bytes.Span)));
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

internal static class DrawnEffect {
    [Description("Linear colors as an effect reads them, their light times their coverage")]
    internal static ReadOnlyMemory<byte> Inks(ReadOnlySpan<Vector4> colors) {
        Vector4[] lit = System.Array.ConvertAll(colors.ToArray(), static color => new Vector4(color.AsVector3() * color.W, color.W));
        Half[] inks = new Half[4 * lit.Length];
        TensorPrimitives.ConvertToHalf(MemoryMarshal.Cast<Vector4, float>(lit), inks);
        return MemoryMarshal.AsBytes<Half>(inks).ToArray();
    }

    [Description("Kernel of an effect whose numbers follow fields, on a canvas where every pixel is a point. Followers count their offsets from the record of the effect. "
        + "A window draws its part of a larger canvas, and what the effect reads behind its record stands in the steps")]
    internal static unsafe Fin<KernelRecord> Of<T>(
        ShaderFunction even, ShaderFunction varied, Func<Func<KernelSource, metal_table_texture>, T> record, FieldGraph<Picture> graph, ReadOnlyMemory<byte> colors,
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
        return (graph.Fields.IsEmpty ? new FieldChain<Picture>(whole, default, []) : (graph with {
            Followers = graph.Followers.Map(static follower => follower with { Control = follower.Control with { offset = follower.Control.offset + (uint)sizeof(effect_placement) } }),
        }).Lowered(whole)).Map(chain => new KernelRecord(chain.Bytes.IsEmpty ? even : varied) with {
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
    extension<TSource>(BoundRecord<TSource> record) where TSource : notnull {
        [Description("The record with the number at one offset following the picture it varies with. The word at the other states where the chain begins")]
        internal Fin<BoundRecord<TSource>> Following(VaryingNumber number, Func<Picture, TSource> source, int at, int offset)
            => number.Coverage.Filter(_ => number.IsVarying).Match<Fin<BoundRecord<TSource>>>(
                Some: coverage => new FieldGraph<TSource>(FieldNode<TSource>.Over(Some(source(coverage)))) {
                    Followers = [new FieldFollower(
                        new field_control {
                            field = 1u, lane = field_lane.x, offset = (uint)at, lanes = 1u, scalar = parameter_scalar.float32, response = new() { blend = field_blend.linear },
                        },
                        new field_knot { at = 0f, value = new Vector4(number.Value * number.Least) }, new field_knot { at = 1f, value = new Vector4(number.Value) })],
                }.Lowered(record.Bytes).Map(chain => chain.Behind(record.Handles, identity, Some(offset))),
                None: () => record);
    }
}
