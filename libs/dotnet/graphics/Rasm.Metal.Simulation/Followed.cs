using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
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
using Rasm.Metal.Textures;
using Rasm.Traversals;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [NUMBERS]

[Description("A number, or a field that gives it from place to place and in time")]
public readonly record struct Followed<T>([property: Description("The number, or the most it takes where a field gives it as it stands")] T Value) where T : notnull {
    [Description("A drawn mask, a moving picture, a noise, an earlier result of a solver or what these make together. One number takes the first of a field, and W is the share of a picture that is painted. "
        + "A picture lies on the box of what follows it as it is seen, its top toward the end of the second axis, and a volume in its own box. Hold the frame a volume comes from until the scene is given to its solver")]
    public Option<Field> Field { get; init; }

    [Description("Values of the number by rising value of the field, blended between them. None takes the field as it stands, in SI units")]
    public Seq<(float At, T Value)> Points { get; init; }

    public static implicit operator Followed<T>(T value) => new(value);

    internal StatedNumber Stated<TRecord>(string member, uint lanes, Func<T, Vector4> native, nint within = 0) where TRecord : unmanaged => Stated(within + StatedNumber.Place<TRecord>(member), lanes, native);

    internal StatedNumber Stated(nint offset, uint lanes, Func<T, Vector4> native) {
        Seq<Knot<Vector4>> points = Points.Map(point => new Knot<Vector4>(point.At, native(point.Value))).Strict();
        return new(points.Fold(native(Value), static (most, point) => Vector4.MaxMagnitude(most, point.Value)), Field.Map(field => new FieldPart.Following((int)offset, points.IsEmpty ? field
            : (field.Lane is FieldLane.Each ? field.X : field).Through(new Response<Vector4>(points) { Blend = ResponseBlend.Linear }), typeof(float), (int)lanes, Once: false)).ToSeq());
    }
}

internal readonly record struct StatedNumber(Vector4 Value, Seq<FieldPart.Following> Follows) {
    internal static nint Place<TRecord>(string member) where TRecord : unmanaged => Marshal.OffsetOf<TRecord>(member);

    [Description("Numbers of a record inside another one, as controls of the outer one name them")]
    internal static Seq<FieldPart.Following> Within<TRecord>(string member, Seq<FieldPart.Following> numbers) where TRecord : unmanaged
        => numbers.Map(number => number with { Offset = number.Offset + (int)Place<TRecord>(member) }).Strict();
}

[Description("Numbers of one row of a list of its scene. The list is its place in the scene counted from 1, and 0 for the scene itself")]
internal readonly record struct FollowedRow(nint List, int Row, Seq<FieldPart.Following> Numbers) {
    internal static Seq<FollowedRow> Of<TScene, T>(string list, Seq<T> rows, Func<T, Seq<FieldPart.Following>> follows) where TScene : unmanaged
        => rows.Map((row, index) => new FollowedRow(StatedNumber.Place<TScene>(list) + 1, index, follows(row)));
}

// --- [SCENES]

[Description("A record with the numbers of it that follow fields. It is written once the fields are bound, as a shape names the field that cuts it")]
internal sealed record FollowingRecord(uint Type, Seq<FieldPart.Following> Follows, Func<BoundFields, PinnedMemory, nint> Record) {
    internal static unsafe FollowingRecord Of<T>(uint type, Seq<FieldPart.Following> follows, Func<BoundFields, T> record) where T : unmanaged
        => new(type, follows, (fields, pins) => (nint)pins.Of<T>(new[] { record(fields) }));

    internal static FollowingRecord Of<T>(uint type, (T Record, Seq<FieldPart.Following> Follows) stated) where T : unmanaged => Of(type, stated.Follows, _ => stated.Record);
}

[Description("Fields a scene names, each after those it reads, with the textures of what they show")]
internal sealed record BoundFields(Seq<Field> Fields, Seq<(KernelResource Shown, IMTLTexture Texture)> Bound, Seq<FollowedRow> Rows) {
    internal Seq<KernelResource> Shown => Bound.Map(static held => held.Shown);

    internal static IO<BoundFields> Of(MetalRenderer renderer, Seq<SimulationShape> shapes, Seq<FollowedRow> rows) {
        Seq<Field> fields = Field.Ordered(shapes.Choose(static shape => shape.Cut) + rows.Bind(static row => row.Numbers.Map(static number => number.Field)));
        return fields.Bind(static field => field.Parts.Choose(static part => part is FieldPart.Showing shown ? shown.Resource : None)).Distinct().Strict()
            .MapM(shown => Textured(renderer, shown, MTLTextureType.k2D).Map(texture => (Shown: shown, Texture: texture))).Map(bound => new BoundFields(fields, bound.Strict(), rows.Strict()));
    }

    internal static IO<BoundFields> Of(MetalRenderer renderer, Seq<SimulationShape> shapes, Seq<FollowingRecord> records) => Of(renderer, shapes, records.Map(static record => new FollowedRow(0, 0, record.Follows)));

    // --- [TEXTURES]

    [Description("1 where a texture has no digest that names its content, as those of a solver, and so may be written again after the frame it served")]
    internal static uint Passing(Seq<KernelResource> shown) => shown.Exists(static held => held is KernelVolume.Held { Resource.Version.IsNone: true }) ? 1u : 0u;

    [Description("Texture of a picture, uploaded at the depth asked for, or the one a volume holds")]
    internal static IO<IMTLTexture> Textured(MetalRenderer renderer, KernelResource shown, MTLTextureType type)
        => shown switch {
            Picture image => renderer.Rendered(image).Bind(frame => IO.lift(() => Uploaded(renderer, frame, type))),
            KernelVolume.Held { Resource: TextureLease { Texture: { TextureType: MTLTextureType.k3D } texture } } => IO.pure(texture),
            _ => IO.fail<IMTLTexture>(Fault.Of(MetalReason.Unsupported, shown)),
        };

    private static unsafe Fin<IMTLTexture> Uploaded(MetalRenderer renderer, PixelFrame frame, MTLTextureType type) {
        using NSAutoreleasePool pool = new();
        bool deep = type is MTLTextureType.k3D;
        (int width, int height) = (frame.Extent.Width, frame.Extent.Height);
        int stride = checked(4 * width);
        using MTLTextureDescriptor shape = new() {
            TextureType = type, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)width, Height = (nuint)height, Depth = 1,
            MipmapLevelCount = deep ? 1u : (nuint)(int.Log2(int.Max(width, height)) + 1), StorageMode = MTLStorageMode.Shared, Usage = MTLTextureUsage.ShaderRead,
        };
        return Optional(renderer.Device.CreateTexture(shape)).ToFin(Fault.Of(MetalReason.OutOfMemory, frame.Extent)).Bind(texture => {
            Written(texture);
            return (texture.MipmapLevelCount > 1 ? Reduced(texture) : Fin.Succ(unit)).Map(_ => texture);
        });

        void Written(IMTLTexture texture) {
            using MemoryOwner<Half> texels = MemoryOwner<Half>.Allocate(checked(stride * height));
            Memory2D<Half> rows = texels.Memory.AsMemory2D(height, stride);
            ignore(toSeq(Range(0, height)).Iter(row => TensorPrimitives.ConvertToHalf(
                MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(row)), rows.Span.GetRowSpan(deep ? height - 1 - row : row))));
            nuint bytes = (nuint)stride * (nuint)sizeof(Half);
            fixed (Half* start = texels.Span)
                texture.ReplaceRegion(MTLRegion.Create3D(0, 0, 0, (nint)width, height, 1), 0, 0, (nint)start, bytes, bytes * (nuint)height);
        }

        Fin<Unit> Reduced(IMTLTexture texture)
            => Optional(renderer.Queue.CommandBuffer()).ToFin(Fault.Of(MetalReason.Refused, frame.Extent)).Bind(command => {
                IMTLBlitCommandEncoder blit = command.BlitCommandEncoder;
                blit.GenerateMipmapsForTexture(texture);
                blit.EndEncoding();
                command.Commit();
                command.WaitUntilCompleted();
                return Fault.Unless(command.Status is MTLCommandBufferStatus.Completed, MetalReason.Failed, frame.Extent);
            });
    }

    // --- [NODES]

    internal uint Number(Field field) => (uint)Fields.TakeWhile(held => !ReferenceEquals(held, field.Source)).Count + 1u;

    internal unsafe simulation_fields Stated(PinnedMemory pins) {
        field_node[] nodes = Nodes(pins);
        field_control[] controls = [.. Rows.Bind(row => row.Numbers.Map(number => Control(number, pins) with { rows = (uint)row.List, row = (uint)row.Row }))];
        return new simulation_fields {
            fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, controls = pins.Of<field_control>(controls), control_count = (nuint)controls.Length,
        };
    }

    [Description("The fields themselves, each at the number controls name it by")]
    internal unsafe field_node[] Nodes(PinnedMemory pins)
        => [.. Fields.Map(field => Node(field.Kind, (nint)pins.Of<byte>(field.Written(
            Number, shown => Bound.Find(held => ReferenceEquals(held.Shown, shown)).Map(static held => (nint)held.Texture.Handle).IfNone(0), rows => (nint)pins.Of<byte>(rows))), field.Follows, pins))];

    [Description("Records that each hold what they follow, in their order")]
    internal field_node[] Nodes(Seq<FollowingRecord> records, PinnedMemory pins) => [.. records.Map(record => Node(record.Type, record.Record(this, pins), record.Follows, pins))];

    private unsafe field_node Node(uint type, nint record, Seq<FieldPart.Following> follows, PinnedMemory pins)
        => new() { type = type, record = (void*)record, controls = pins.Of<field_control>(follows.Map(number => Control(number, pins)).ToArray()), control_count = (uint)follows.Count };

    private unsafe field_control Control(FieldPart.Following number, PinnedMemory pins) {
        (field_control stated, field_knot[] knots) = number.Control();
        return stated with { field = Number(number.Field), response = stated.response with { knots = stated.response.knots with { first = pins.Of<field_knot>(knots) } } };
    }
}
