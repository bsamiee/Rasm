using System.Buffers.Binary;
using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Shading;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pictures;
using Rasm.Traversals;

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lowered graph: the record with its even numbers in place, the chain that answers the others, and the pictures the chain reads by number")]
internal sealed record FieldChain(ReadOnlyMemory<byte> Record, ReadOnlyMemory<byte> Bytes, Seq<Picture> Pictures) {
    [Description("Farthest any of its fields reads what lies under a drawing, 0 where none does")]
    internal float Reach { get; init; }
    internal bool Moving { get; init; }

    [Description("The record with the chain and the handles of its pictures behind it. A word of the record at the offset states how far on the chain begins")]
    internal BoundRecord Behind(Seq<(int Offset, KernelResource Source)> handles, Option<int> offset = default) {
        int start = checked((Record.Length + ShadingTypes.field_alignment - 1) / ShadingTypes.field_alignment * ShadingTypes.field_alignment);
        int stride = Unsafe.SizeOf<shading_texture_table>();
        byte[] bytes = [.. Record.Span, .. new byte[start - Record.Length], .. Bytes.Span, .. new byte[Pictures.Count * stride]];
        offset.Iter(at => MemoryMarshal.Write(bytes.AsSpan(at), (uint)start));
        return Bytes.IsEmpty ? new(Record, handles) : new(bytes, handles + Pictures.Map((picture, index) => (Offset: start + Bytes.Length + index * stride, Source: (KernelResource)picture)).Strict());
    }
}

[Description("Numbers side by side in a record that follow a field, by the bytes before them")]
internal sealed record FieldControl {
    private FieldControl(FieldPart.Following part) => Part = part;

    internal FieldPart.Following Part { get; }
    internal FieldReach Reach { get; init; }

    internal static FieldControl Of<TRecord, TNumber>(FieldMember<TRecord, TNumber> member, Field field, int start = 0) where TRecord : unmanaged where TNumber : unmanaged {
        Type number = typeof(TNumber);
        return new(new FieldPart.Following(start + Field.Offset(member), field, number.IsEnum ? Enum.GetUnderlyingType(number) : number, Unsafe.SizeOf<TNumber>() / sizeof(float), Once: false));
    }
}

[Description("Fields a caller reads itself, by their numbers from 1, and fields that numbers of its record follow")]
internal sealed record FieldGraph(params Seq<Field> Results) {
    internal Seq<FieldControl> Controls { get; init; }

    [Description("Types a native library adds after the shared ones, and their count")]
    internal (nint Types, int Count) Added { get; init; }

    [Description("Width and height of the picture an effect lies on, in the lengths of its site")]
    internal Vector2 Extent { get; init; }
    internal float Time { get; init; }
    internal float Shutter { get; init; }

    // --- [LOWERING]

    internal Fin<FieldChain> Lowered(ReadOnlyMemory<byte> record = default)
        => Results.IsEmpty && Controls.IsEmpty ? new FieldChain(record, default, [])
            : Fault.Unless(!Field.Ordered(Results + Controls.Map(static control => control.Part.Field)).Exists(static field => field.Parts.Exists(static part => part is FieldPart.Showing { Resource.IsSome: true, Picture.IsNone: true })),
                MetalReason.Unsupported, nameof(KernelVolume)).Bind(_ => Chained(record));

    private unsafe Fin<FieldChain> Chained(ReadOnlyMemory<byte> record) {
        List<object> held = [];
        List<Picture> sources = [];
        Seq<Field> results = Results.Map(static field => field.Shown).Strict();
        List<Field> fields = [.. Field.Ordered(results + Controls.Map(static control => control.Part.Field))];
        byte[] answered = Pinned(record.Span);
        field_graph graph = new() {
            fields = Rows(toSeq(fields).Map(Node)), field_count = (nuint)fields.Count,
            controls = Rows(Controls.Map(control => Control(control.Part) with { reach = control.Reach })), control_count = (nuint)Controls.Count,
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
            .Map(_ => new FieldChain(answered, chain, toSeq(slots).Map(slot => sources[(int)(nint)slot.texture - 1]).Strict()) { Reach = lowered.reach, Moving = lowered.moving is not 0u });

        uint Number(Field field) => (uint)fields.IndexOf(field.Source) + 1u;

        field_node Node(Field field) {
            byte[] stated = Pinned<byte>(field.Written(Number, shown => {
                sources.Add((Picture)shown);
                return sources.Count;
            }, rows => (nint)Address(Pinned(rows.Span))));
            return new() { type = field.Kind, record = Address(stated), controls = Rows(field.Follows.Map(Control)), control_count = (uint)field.Follows.Count };
        }

        field_control Control(FieldPart.Following part) {
            (field_control stated, field_knot[] knots) = part.Control();
            return stated with { field = Number(part.Field), response = stated.response with { knots = stated.response.knots with { first = Address(Pinned<field_knot>(knots)) } } };
        }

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
    [Description("What a plan draws: an effect with the rows that stand beside it on a canvas")]
    internal delegate TScene Scene<TEffect, TScene>(TEffect effect, nint rows, effect_canvas canvas) where TEffect : unmanaged where TScene : unmanaged;

    [Description("Linear colors as an effect reads them, their light times their coverage")]
    internal static ReadOnlyMemory<byte> Inks(ReadOnlySpan<Vector4> colors) {
        Vector4[] lit = System.Array.ConvertAll(colors.ToArray(), static color => new Vector4(color.AsVector3() * color.W, color.W));
        Half[] inks = new Half[4 * lit.Length];
        TensorPrimitives.ConvertToHalf(MemoryMarshal.Cast<Vector4, float>(lit), inks);
        return MemoryMarshal.AsBytes<Half>(inks).ToArray();
    }

    [Description("An effect whose numbers follow fields, drawn by its plan over a whole picture or a part of one. What the plan refuses is refused before anything is recorded")]
    internal static unsafe Fin<Work> Of<TEffect, TScene, TRole>(
        string planner, (TRole Picture, TRole Followed) roles, BoundRecord effect, FieldGraph graph, ReadOnlyMemory<byte> colors, PixelExtent extent, Scene<TEffect, TScene> scene,
        Option<(PixelExtent Extent, Point Origin)> window = default, ReadOnlyMemory<byte> rows = default) where TEffect : unmanaged where TScene : unmanaged where TRole : unmanaged, Enum {
        return from chain in graph.Lowered(effect.Bytes)
               let drawn = effect with { Bytes = chain.Record }
               from asked in Stated(chain, drawn.Bytes).Asked(extent)
               select Work.Operation((Planner: planner, Effect: drawn, Chain: chain, graph.Time, graph.Shutter, Colors: colors, Window: window, Rows: rows), extent, (held, _, textures) =>
                   held.Effect.Named(textures).Map(bytes => Stated(held.Chain, bytes) with { Reached = held.Effect.Resources }));

        PlannedOperation Stated(FieldChain chain, ReadOnlyMemory<byte> record)
            => PlannedOperation.Of(planner, pins => scene(MemoryMarshal.Read<TEffect>(record.Span), (nint)pins.Of(rows), new effect_canvas {
                origin = window.Corner, whole = window.Size, time = graph.Time, shutter = graph.Shutter, reach = chain.Reach, color_count = (uint)(colors.Length / sizeof(Vector64<Half>)),
                colors = (Vector64<Half>*)pins.Of(colors), fields = chain.Bytes.IsEmpty ? null : pins.Of(chain.Bytes),
            }), roles.Picture, chain.Pictures.Map((read, index) => (Unsafe.BitCast<uint, TRole>(PlannedOperation.Number(roles.Followed) + (uint)index), new PlannedSource(read))));
    }
}

internal static class FollowedNumbers {
    extension(FieldGraph graph) {
        [Description("The graph with a number of a record that varies with a picture")]
        internal FieldGraph Following<TRecord>(VaryingNumber number, FieldMember<TRecord, float> member, int start = 0, FieldReach reach = FieldReach.Texel) where TRecord : unmanaged
            => number.Followed.Fold(graph, (held, follows) => held with { Controls = held.Controls.Add(FieldControl.Of(member, follows, start) with { Reach = reach }) });
    }

    extension(BoundRecord record) {
        [Description("What the record names by the handle of a texture")]
        internal Seq<PlannedSource> Resources => record.Handles.Map(static handle => new PlannedSource(handle.Source)).Strict();

        [Description("The bytes of the record with the handle of each texture where it names its picture")]
        internal Fin<ReadOnlyMemory<byte>> Named(Func<Picture, Fin<IMTLTexture>> textures)
            => record.Handles.Traverse(Fin<(int Offset, ulong Handle)> (handle) => handle.Source is Picture picture
                ? textures(picture).Map(texture => (handle.Offset, Handle: texture.GpuResourceId.Impl)) : Fault.Of(ImagingReason.Unsupported, handle.Source.GetType()))
                .As().Map(ReadOnlyMemory<byte> (named) => {
                    byte[] bytes = record.Bytes.ToArray();
                    ignore(named.Iter(row => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(row.Offset), row.Handle)));
                    return bytes;
                });

        [Description("The record with a number following the picture it varies with. The word at the offset states where the chain begins")]
        internal Fin<BoundRecord> Following<TRecord>(VaryingNumber number, FieldMember<TRecord, float> member, FieldMember<TRecord, uint> start)
            where TRecord : unmanaged
            => number.Followed.IsNone ? record : new FieldGraph().Following(number, member).Lowered(record.Bytes)
                .Map(chain => chain.Behind(record.Handles, Some(Field.Offset(start))));
    }
}
