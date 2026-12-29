using System.Buffers.Binary;
using System.Collections.Generic;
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

namespace Rasm.Metal.Pipelines;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FieldChain(ReadOnlyMemory<byte> Record, ReadOnlyMemory<byte> Bytes, Seq<Picture> Pictures) {
    internal float Reach { get; init; }
    internal bool Moving { get; init; }

    internal BoundRecord Behind(Seq<(int Offset, KernelResource Source)> handles, Option<int> offset = default) {
        if (Bytes.IsEmpty)
            return new(Record, handles);
        int start = checked((Record.Length + ShadingTypes.field_alignment - 1) / ShadingTypes.field_alignment * ShadingTypes.field_alignment);
        int stride = Unsafe.SizeOf<shading_texture_table>();
        byte[] bytes = new byte[checked(start + Bytes.Length + Pictures.Count * stride)];
        Record.Span.CopyTo(bytes);
        Bytes.Span.CopyTo(bytes.AsSpan(start));
        offset.Iter(at => MemoryMarshal.Write(bytes.AsSpan(at), (uint)start));
        return new(bytes, handles + Pictures.Map((picture, index) => (Offset: start + Bytes.Length + index * stride, Source: (KernelResource)picture)).Strict());
    }
}

internal sealed record FieldControl {
    private FieldControl(FieldPart.Following part) => Part = part;

    internal FieldPart.Following Part { get; }
    internal FieldReach Reach { get; init; }

    internal static FieldControl Of<TRecord, TNumber>(FieldMember<TRecord, TNumber> member, Field field, int start = 0) where TRecord : unmanaged where TNumber : unmanaged {
        Type number = typeof(TNumber);
        return new(new FieldPart.Following(start + Field.Offset(member), field, number.IsEnum ? Enum.GetUnderlyingType(number) : number, Unsafe.SizeOf<TNumber>() / sizeof(float), Once: false));
    }
}

internal sealed record FieldGraph(params Seq<Field> Results) {
    internal Seq<FieldControl> Controls { get; init; }

    internal (nint Types, int Count) Added { get; init; }

    internal Vector2 Extent { get; init; }
    internal float Time { get; init; }
    internal float Shutter { get; init; }

    // --- [LOWERING]

    internal Fin<FieldChain> Lowered(ReadOnlyMemory<byte> record = default) {
        Seq<Field> results = Results.Map(static field => field.Shown).Strict();
        Seq<Field> fields = Field.Ordered(results + Controls.Map(static control => control.Part.Field));
        return fields.IsEmpty ? new FieldChain(record, default, [])
            : Fault.Unless(!fields.Exists(static field => field.Parts.Exists(static part => part is FieldPart.Showing { Resource.IsSome: true, Picture.IsNone: true })),
                MetalReason.Unsupported, nameof(KernelVolume)).Bind(_ => Chained(record, fields, results));
    }

    private unsafe Fin<FieldChain> Chained(ReadOnlyMemory<byte> record, Seq<Field> fields, Seq<Field> results) {
        using PinnedMemory pins = new();
        List<Picture> sources = [];
        Func<Field, uint> number = fields.Numbered();
        field_node[] nodes = pins.Nodes(fields, number, shown => {
            sources.Add((Picture)shown);
            return sources.Count;
        });
        field_graph graph = new() {
            fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length,
            controls = pins.Of<field_control>(Controls.Map(control => pins.Control(control.Part, number) with { reach = control.Reach }).ToArray()), control_count = (nuint)Controls.Count,
            results = pins.Of<uint>(results.Map(number).ToArray()), result_count = (nuint)results.Count,
            added = (field_type*)Added.Types, added_count = (nuint)Added.Count,
            extent = Extent, time = Time, shutter = Shutter,
        };
        field_storage unknown = default;
        field_lowered sized = NativeMethods.field_graph_lower(&graph, &unknown);
        byte[] answered = record.ToArray();
        byte[] chain = new byte[sized.bytes];
        field_picture_slot[] slots = new field_picture_slot[sized.pictures];
        field_storage room = new() {
            record = answered.Length is 0 ? null : pins.Of<byte>(answered), bytes = chain.Length is 0 ? null : pins.Of<byte>(chain), capacity = sized.bytes,
            pictures = slots.Length is 0 ? null : pins.Of<field_picture_slot>(slots), picture_capacity = sized.pictures,
        };
        field_lowered lowered = sized.refusal is field_refusal.none ? NativeMethods.field_graph_lower(&graph, &room) : sized;
        return Fault.Unless(lowered.refusal is field_refusal.none, MetalReason.Invalid, (lowered.refusal, lowered.field, lowered.reason, lowered.entry, lowered.part))
            .Map(_ => new FieldChain(answered, chain, toSeq(slots).Map(slot => sources[(int)(nint)slot.texture - 1]).Strict()) { Reach = lowered.reach, Moving = lowered.moving is not 0u });
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class DrawnEffect {
    internal delegate TScene Scene<TEffect, TScene>(TEffect effect, nint rows, effect_canvas canvas) where TEffect : unmanaged where TScene : unmanaged;

    internal static ReadOnlyMemory<byte> Inks(ReadOnlySpan<Vector4> colors) {
        Vector4[] lit = System.Array.ConvertAll(colors.ToArray(), static color => new Vector4(color.AsVector3() * color.W, color.W));
        Half[] inks = new Half[4 * lit.Length];
        TensorPrimitives.ConvertToHalf(MemoryMarshal.Cast<Vector4, float>(lit), inks);
        return MemoryMarshal.AsBytes(inks).ToArray();
    }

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
    internal static Func<Field, uint> Numbered(this Seq<Field> fields) {
        Dictionary<Field, uint> numbers = fields.Index().ToDictionary(static row => row.Item, static row => (uint)row.Index + 1u);
        return field => numbers[field.Source];
    }

    extension(PinnedMemory pins) {
        internal unsafe field_node[] Nodes(Seq<Field> fields, Func<Field, uint> number, Func<KernelResource, nint> shown)
            => [.. fields.Map(field => pins.Node(field.Kind, (nint)pins.Of<byte>(field.Written(number, shown, rows => (nint)pins.Of(rows))), field.Follows, number))];

        internal unsafe field_node Node(uint type, nint record, Seq<FieldPart.Following> follows, Func<Field, uint> number)
            => new() { type = type, record = (void*)record, controls = pins.Of<field_control>(follows.Map(part => pins.Control(part, number)).ToArray()), control_count = (uint)follows.Count };

        internal unsafe field_control Control(FieldPart.Following part, Func<Field, uint> number) {
            (field_control stated, field_knot[] knots) = part.Control();
            return stated with { field = number(part.Field), response = stated.response with { knots = stated.response.knots with { first = pins.Of<field_knot>(knots) } } };
        }
    }

    extension(FieldGraph graph) {
        internal FieldGraph Following<TRecord>(VaryingNumber number, FieldMember<TRecord, float> member, int start = 0, FieldReach reach = FieldReach.Texel) where TRecord : unmanaged
            => number.Followed.Fold(graph, (held, follows) => held with { Controls = held.Controls.Add(FieldControl.Of(member, follows, start) with { Reach = reach }) });
    }

    extension(BoundRecord record) {
        internal Seq<PlannedSource> Resources => record.Handles.Map(static handle => new PlannedSource(handle.Source)).Strict();

        internal Fin<ReadOnlyMemory<byte>> Named(Func<Picture, Fin<IMTLTexture>> textures)
            => record.Handles.Traverse(handle => Optional(handle.Source as Picture).ToFin(Fault.Of(ImagingReason.Unsupported, handle.Source.GetType()))
                .Bind(textures).Map(texture => (handle.Offset, Handle: texture.GpuResourceId.Impl)))
                .As().Map(ReadOnlyMemory<byte> (named) => {
                    byte[] bytes = record.Bytes.ToArray();
                    ignore(named.Iter(row => BinaryPrimitives.WriteUInt64LittleEndian(bytes.AsSpan(row.Offset), row.Handle)));
                    return bytes;
                });

        internal Fin<BoundRecord> Following<TRecord>(VaryingNumber number, FieldMember<TRecord, float> member, FieldMember<TRecord, uint> start)
            where TRecord : unmanaged
            => number.Followed.IsNone ? record : new FieldGraph().Following(number, member).Lowered(record.Bytes)
                .Map(chain => chain.Behind(record.Handles, Some(Field.Offset(start))));
    }
}
