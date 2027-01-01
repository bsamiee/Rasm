using System.Numerics;
using System.Numerics.Tensors;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct Followed<T>(T Value) where T : notnull {
    public Option<Field> Field { get; init; }
    public Seq<(float At, T Value)> Points { get; init; }

    public static implicit operator Followed<T>(T value) => new(value);

    internal StatedNumber Stated(int offset, uint lanes, Func<T, Vector4> native) {
        Seq<Knot<Vector4>> points = Points.Map(point => new Knot<Vector4>(point.At, native(point.Value))).Strict();
        return new(points.Fold(native(Value), static (most, point) => Vector4.MaxMagnitude(most, point.Value)), Field.Map(field => new FieldPart.Following(offset, points.IsEmpty ? field
            : (field.Lane is FieldLane.Each ? field.X : field).Through(new Response<Vector4>(points) { Blend = ResponseBlend.Linear }), (int)lanes)).ToSeq());
    }
}

internal readonly record struct StatedNumber(Vector4 Value, Seq<FieldPart.Following> Follows) {
    internal static StatedNumber Rate<TRecord>(Followed<UnitsNet.Frequency> rate, FieldMember<TRecord, float> member, int start = 0) where TRecord : unmanaged
        => rate.Stated(start + Field.Offset(member), 1u, static held => new((float)held.PerSecond));

    internal static Seq<FieldPart.Following> Within(int offset, Seq<FieldPart.Following> numbers)
        => numbers.Map(number => number with { Offset = number.Offset + offset }).Strict();
}

internal readonly record struct FollowedRow(int List, int Row, Seq<FieldPart.Following> Numbers) {
    internal static Seq<FollowedRow> Of<T>(int list, Seq<(T Record, Seq<FieldPart.Following> Follows)> rows)
        => rows.Map((row, index) => new FollowedRow(list + 1, index, row.Follows));
}

internal sealed unsafe record FollowingRecord(uint Type, Seq<FieldPart.Following> Follows, Func<BoundFields, PinnedMemory, nint> Record) {
    internal static FollowingRecord Of<T>(simulation_particle_origin type, Seq<FieldPart.Following> follows, Func<BoundFields, T> record) where T : unmanaged
        => new((uint)type, follows, (fields, pins) => (nint)pins.Of<T>(record(fields)));

    internal static FollowingRecord Of<T>(simulation_particle_force type, (T Record, Seq<FieldPart.Following> Follows) stated) where T : unmanaged
        => new((uint)type, stated.Follows, (_, pins) => (nint)pins.Of<T>(stated.Record));
}

internal sealed record BoundFields(Seq<Field> Fields, HashMap<(KernelResource Source, MTLTextureType Type), IMTLTexture> Bound, Seq<FollowedRow> Rows) {
    internal Func<Field, uint> Number { get; } = Fields.Numbered();
    internal uint Passing { get; } = toSeq(Bound.Keys).Exists(static key => key.Source is KernelVolume.Held { Resource.Version.IsNone: true }).Flag;

    internal static IO<BoundFields> Of(MetalRenderer renderer, Seq<SimulationShape> shapes, Seq<FollowedRow> rows, params Seq<Option<KernelResource>> volumes) {
        Seq<Field> fields = Field.Ordered(shapes.Choose(static shape => shape.Cut) + rows.Bind(static row => row.Numbers.Map(static number => number.Field)));
        return (Pictures(fields).Map(static held => (Source: held, Type: MTLTextureType.k2D)) + volumes.Somes().Map(static held => (Source: held, Type: MTLTextureType.k3D))).Distinct().Strict()
            .MapM(key => Textured(renderer, key.Source, key.Type).Map(texture => (key, texture))).Map(bound => new BoundFields(fields, toHashMap(bound), rows.Strict()));
    }

    internal static Seq<KernelResource> Pictures(Seq<Field> fields)
        => fields.Bind(static field => field.Parts.Choose(static part => part is FieldPart.Showing shown ? shown.Resource : None));

    // --- [TEXTURES]

    internal static unsafe IO<BoundScene<T>> Sheet<T>(MetalRenderer renderer, Seq<SimulationBody> bodies, FieldMember<T, simulation_body_rows> list,
        Func<BoundFields, simulation_body_rows, PinnedMemory, T> scene, Seq<Option<KernelResource>> volumes, Seq<SimulationShape> shapes = default, Seq<FollowedRow> rows = default) where T : unmanaged {
        Seq<(simulation_body Record, Seq<FieldPart.Following> Follows)> walls = bodies.Map(static body => body.Stated()).Strict();
        return from fields in Of(renderer, shapes + bodies.Map(static body => body.Shape), rows + FollowedRow.Of(Field.Offset(list), walls), volumes)
               let standing = bodies.Zip(walls, (body, wall) => wall.Record with { shape = body.Shape.Record(fields) }).ToArray()
               select new BoundScene<T>((_, pins) => scene(fields, new simulation_body_rows { first = pins.Of<simulation_body>(standing), count = (uint)standing.Length }, pins));
    }

    internal static unsafe IO<BoundScene<T>> Flow<T>(MetalRenderer renderer, AmbientFluid medium, Seq<FluidSource> sources, Seq<SimulationBody> bodies,
        FieldMember<T, simulation_fluid_source_rows> feeds, FieldMember<T, simulation_body_rows> walls, Func<BoundFields, simulation_fluid_source_rows, simulation_body_rows, PinnedMemory, T> scene,
        Seq<FieldPart.Following> follows = default, Seq<Option<KernelResource>> volumes = default) where T : unmanaged {
        Seq<(simulation_fluid_source Record, Seq<FieldPart.Following> Follows)> stated = sources.Map(source => source.Stated(medium)).Strict();
        return Sheet(renderer, bodies, walls, (fields, standing, pins) => {
            simulation_fluid_source[] given = [.. sources.Zip(stated, (source, row) => row.Record with { shape = source.Shape.Record(fields) })];
            return scene(fields, new simulation_fluid_source_rows { first = pins.Of<simulation_fluid_source>(given), count = (uint)given.Length }, standing, pins);
        }, volumes, sources.Map(static source => source.Shape), new FollowedRow(0, 0, follows).Cons(FollowedRow.Of(Field.Offset(feeds), stated)));
    }

    internal void* Volume(Option<KernelResource> source) => (void*)source.Map(held => (nint)Bound[(held, MTLTextureType.k3D)].Handle).IfNone(0);

    private static IO<IMTLTexture> Textured(MetalRenderer renderer, KernelResource shown, MTLTextureType type)
        => shown switch {
            Picture image => renderer.Rendered(image).Bind(frame => Uploaded(renderer, frame, type)),
            KernelVolume.Held { Resource: TextureLease lease }
                => from held in use(IO.lift(() => lease.Retain().ToFin(Fault.Of(MetalReason.Missing, lease.Shape))))
                   from deep in IO.lift(Fault.Unless(held.Texture.TextureType is MTLTextureType.k3D, MetalReason.Unsupported, shown))
                   select held.Detached(),
            _ => IO.fail<IMTLTexture>(Fault.Of(MetalReason.Unsupported, shown)),
        };

    private static IO<IMTLTexture> Uploaded(MetalRenderer renderer, PixelFrame frame, MTLTextureType type) {
        bool deep = type is MTLTextureType.k3D;
        (int width, int height) = (frame.Extent.Width, frame.Extent.Height);
        return from lease in use(IO.lift(Created))
               from written in IO.lift(() => Written(lease.Texture))
               from reduced in when(lease.Texture.MipmapLevelCount > 1, renderer.Finished(WorkPace.Frame, stream => stream.Blit(blit => blit.GenerateMipmapsForTexture(lease.UsedBy(new GpuCommands(stream)))))).As()
               select lease.Detached();

        Fin<TextureLease> Created() {
            using NSAutoreleasePool pool = new();
            using MTLTextureDescriptor shape = MTLTextureDescriptor.CreateTexture2DDescriptor(MTLPixelFormat.RGBA16Float, (nuint)width, (nuint)height, mipmapped: !deep);
            (shape.TextureType, shape.StorageMode, shape.Usage) = (type, MTLStorageMode.Shared, MTLTextureUsage.ShaderRead);
            return renderer.Textures.Leased(shape);
        }

        void Written(IMTLTexture texture) {
            int rows = deep ? height : 1;
            int stride = frame.Block.Length / rows;
            using MemoryOwner<Half> texels = MemoryOwner<Half>.Allocate(frame.Block.Length);
            Memory2D<Half> target = texels.Memory.AsMemory2D(rows, stride);
            ignore(Range(0, rows).Iter(row => TensorPrimitives.ConvertToHalf(frame.Block.Slice(row * stride, stride), target.Span.GetRowSpan(rows - 1 - row))));
            nuint bytes = (nuint)(frame.Block.Length / height) * (nuint)sizeof(Half);
            fixed (Half* start = texels.Span)
                texture.ReplaceRegion(MTLRegion.Create3D(0, 0, 0, width, height, 1), 0, 0, (nint)start, bytes, bytes * (nuint)height);
        }
    }

    // --- [NODES]

    internal unsafe simulation_fields Stated(PinnedMemory pins) {
        field_node[] nodes = Nodes(pins);
        field_control[] controls = [.. Rows.Bind(row => row.Numbers.Map(part => pins.Control(part, Number) with { rows = (uint)row.List, row = (uint)row.Row }))];
        return new simulation_fields {
            fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, controls = pins.Of<field_control>(controls), control_count = (nuint)controls.Length,
        };
    }

    internal field_node[] Nodes(PinnedMemory pins)
        => pins.Nodes(Fields, Number, shown => Bound.Find((shown, MTLTextureType.k2D)).Map(static texture => (nint)texture.Handle).IfNone(0));

    internal field_node[] Nodes(Seq<FollowingRecord> records, PinnedMemory pins)
        => [.. records.Map(record => pins.Node(record.Type, record.Record(this, pins), record.Follows, Number))];
}
