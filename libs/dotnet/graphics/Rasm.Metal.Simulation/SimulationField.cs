using System.ComponentModel;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Traversals;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FIELDS]

[Description("What gives a solver a value from place to place")]
public closed record SimulationField {
    [Description("Drawn mask or moving picture. It lies on the box of what follows it as it is seen, its top toward the end of the second axis")]
    public sealed record Picture(Rasm.Imaging.Picture Image) : SimulationField;

    [Description("Texture with a depth of its own, laid over the box of what follows it")]
    public sealed record Volume(IMTLTexture Texture) : SimulationField {
        [Description("Box in the scene it fills instead, by its first corner and its size in meters")]
        public Option<(Vector3 Corner, Vector3 Size)> Box { get; init; }

        [Description("Whether the texture is written again after the frame it serves. Its frames are then solved once, and a time that needs them again is refused")]
        public bool Rewritten { get; init; }
    }

    [Description("Quantity another solver gave, at its own place in the scene. Its frame is held until the frames that follow it are solved, which happens once")]
    public sealed record Solved(SolvedVolume Quantity) : SimulationField;

    [Description("Quantity of the particle that follows it, as its age, its speed or a draw it keeps for life. Numbers of particles alone can follow it")]
    public sealed record Particle(ParticleQuantity Quantity) : SimulationField {
        [Description("Another draw of the same particle")]
        public uint Seed { get; init; }
    }

    internal bool Passing => this is Volume { Rewritten: true } or Solved;

    // --- [BINDING]

    internal IO<BoundField> Bound(MetalRenderer renderer)
        => this switch {
            Picture { Image: var image } => Uploaded(renderer, image, MTLTextureType.k2D).Map(static texture =>
                new BoundField(new BoundPicture(new field_picture { picture = Slot(texture, field_picture_form.single), sampling = field_sampling.linear, lanes = 3u, weight = 4u }, texture))),
            Volume { Texture: var texture, Box: var box } => Deep(texture).Map(_ => new BoundField(new BoundPicture(new field_picture {
                picture = Slot(texture, field_picture_form.volume), sampling = field_sampling.linear,
                place = new field_placement { basis = field_basis.site, origin = box.Map(static held => held.Corner).IfNone(Vector3.Zero) },
                extent = box.Map(static held => held.Size).IfNone(Vector3.Zero),
            }, texture))),
            Solved { Quantity: var quantity } => IO.pure(new BoundField(new BoundPicture(quantity.Reading, quantity.Texture))),
            Particle { Quantity: var quantity, Seed: var seed } => IO.pure(new BoundField(new simulation_particle_reading { quantity = (simulation_particle_quantity)quantity, seed = seed })),
        };

    internal IO<IMTLTexture> Deepened(MetalRenderer renderer)
        => this switch {
            Picture { Image: var image } => Uploaded(renderer, image, MTLTextureType.k3D),
            Volume { Texture: var texture } => Deep(texture),
            Solved { Quantity.Texture: var texture } => IO.pure(texture),
            Particle { Quantity: var quantity } => IO.fail<IMTLTexture>(Fault.Of(MetalReason.Unsupported, quantity)),
        };

    private static IO<IMTLTexture> Deep(IMTLTexture texture)
        => IO.lift(Fault.Unless(texture.TextureType is MTLTextureType.k3D, MetalReason.Invalid, texture.TextureType).Map(_ => texture));

    private static unsafe field_picture_slot Slot(IMTLTexture texture, field_picture_form form)
        => new() { texture = SimulationLibrary.Pointer(texture), content = field_picture_content.data, form = form };

    private static IO<IMTLTexture> Uploaded(MetalRenderer renderer, Rasm.Imaging.Picture image, MTLTextureType type)
        => renderer.Rendered(image).Bind(frame => IO.lift(() => Uploaded(renderer, frame, type)));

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
                blit.GenerateMipmaps(texture);
                blit.EndEncoding();
                command.Commit();
                command.WaitUntilCompleted();
                return Fault.Unless(command.Status is MTLCommandBufferStatus.Completed, MetalReason.Failed, frame.Extent);
            });
    }
}

public enum ParticleQuantity {
    [Description("Seconds since its birth")] Age = (int)simulation_particle_quantity.age,
    [Description("Share of its life passed")] Lived = (int)simulation_particle_quantity.lived,
    [Description("Meters a second")] Speed = (int)simulation_particle_quantity.speed,
    [Description("Meters a second along each axis")] Velocity = (int)simulation_particle_quantity.velocity,
    [Description("Meters")] Radius = (int)simulation_particle_quantity.radius,
    [Description("Kilograms in a cubic meter")] Density = (int)simulation_particle_quantity.density,
    [Description("Kelvins")] Temperature = (int)simulation_particle_quantity.temperature,
    [Description("Four even draws from 0 to 1 it keeps for life")] Draw = (int)simulation_particle_quantity.draw,
    [Description("Four even draws from 0 to 1 it shares with its parent and that one's other children")] Kin = (int)simulation_particle_quantity.kin,
    [Description("Place of its source in the design, counted from 0")] Source = (int)simulation_particle_quantity.source,
    [Description("Meters along each axis, the place of its birth. An attraction whose center follows it draws each particle back to where it came from")] Home = (int)simulation_particle_quantity.home,
    [Description("Color it was born with, linear and premultiplied")] Color = (int)simulation_particle_quantity.color,
}

public enum FieldChannel {
    First = (int)field_lane.x,
    Second = (int)field_lane.y,
    Third = (int)field_lane.z,
    [Description("Share of a picture that is painted")] Alpha = (int)field_lane.w,
    [Description("Each part of the number from the channel of its own place, as a color from a color")] Each = (int)field_lane.each,
    Luminance = (int)field_lane.luminance,
}

// --- [NUMBERS]

[Description("Field that gives a number from place to place")]
public sealed record Following<T>(SimulationField Field) where T : notnull {
    public FieldChannel Channel { get; init; }

    [Description("Values of the number by rising value of the field, blended between them. None takes the field as it stands, in SI units")]
    public Seq<(float At, T Value)> Points { get; init; }
}

[Description("A number, or a field that gives it from place to place")]
public readonly union Followed<T>(T, Following<T>) where T : notnull;

internal readonly record struct FollowedNumber(SimulationField Field, FieldChannel Channel, int Offset, uint Lanes, Seq<field_knot> Knots);

internal readonly record struct StatedNumber(Vector4 Value, Seq<FollowedNumber> Follows) {
    internal bool Gives => Value != Vector4.Zero || !Follows.IsEmpty;
}

internal readonly record struct FollowedRow(nint List, int Row, Seq<FollowedNumber> Numbers);

// --- [SCENES]

internal readonly record struct BoundPicture(field_picture Record, IMTLTexture Texture);

internal readonly union BoundField(BoundPicture, simulation_particle_reading);

[Description("A record with the numbers of it that follow fields. It is written once the fields are bound, as a shape names the field that cuts it")]
internal sealed record FollowingRecord(uint Type, Seq<FollowedNumber> Follows, Func<BoundFields, PinnedMemory, nint> Record) {
    internal static unsafe FollowingRecord Of<T>(uint type, (T Record, Seq<FollowedNumber> Follows) stated) where T : unmanaged
        => new(type, stated.Follows, (_, pins) => (nint)pins.Of<T>(new[] { stated.Record }));
}

internal sealed record BoundFields(Seq<SimulationField> Fields, Seq<BoundField> Bound, Seq<FollowedRow> Rows) {
    internal bool Passing => Fields.Exists(static field => field.Passing);

    internal Seq<IMTLTexture> Textures => Bound.Choose(static field => field is BoundPicture picture ? Some(picture.Texture) : None);

    internal static IO<BoundFields> Of(MetalRenderer renderer, Seq<SimulationField> shapes, Seq<FollowedRow> rows) {
        Seq<SimulationField> fields = (shapes + rows.Bind(static row => row.Numbers.Map(static number => number.Field))).Distinct().Strict();
        return fields.MapM(field => field.Bound(renderer)).Map(bound => new BoundFields(fields, bound.Strict(), rows.Strict()));
    }

    internal uint Number(SimulationField field) => (uint)(Fields.Map((held, index) => (held, index)).Find(entry => entry.held == field).Map(static entry => entry.index + 1).IfNone(0));

    internal unsafe simulation_fields Stated(PinnedMemory pins) {
        field_node[] nodes = Nodes(pins);
        field_control[] controls = [.. Rows.Bind(row => row.Numbers.Map(number => Control(number, pins) with { rows = (uint)row.List, row = (uint)row.Row }))];
        return new simulation_fields {
            fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, controls = pins.Of<field_control>(controls), control_count = (nuint)controls.Length,
        };
    }

    [Description("The fields themselves, each at the number controls name it by")]
    internal unsafe field_node[] Nodes(PinnedMemory pins)
        => [.. Bound.Map(field => field switch {
            BoundPicture picture => new field_node { type = (uint)field_kind.picture, record = pins.Of<field_picture>(new[] { picture.Record }) },
            simulation_particle_reading reading => new field_node { type = NativeMethods.simulation_field_kind_particle, record = pins.Of<simulation_particle_reading>(new[] { reading }) },
        })];

    [Description("Records that each hold what they follow, in their order")]
    internal unsafe field_node[] Nodes(Seq<FollowingRecord> records, PinnedMemory pins)
        => [.. records.Map(record => new field_node {
            type = record.Type, record = (void*)record.Record(this, pins), controls = pins.Of<field_control>(record.Follows.Map(number => Control(number, pins)).ToArray()), control_count = (uint)record.Follows.Count,
        })];

    private unsafe field_control Control(FollowedNumber number, PinnedMemory pins)
        => new() {
            field = Number(number.Field), lane = (field_lane)number.Channel, offset = (uint)number.Offset, lanes = number.Lanes, scalar = parameter_scalar.float32,
            response = new field_response {
                blend = field_blend.linear, knots = new() { first = pins.Of<field_knot>(number.Knots.ToArray()), count = (uint)number.Knots.Count },
            },
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class FollowedNumbers {
    extension<T>(Followed<T> number) where T : notnull {
        internal StatedNumber Stated(nint offset, uint lanes, Func<T, Vector4> native, Vector4 otherwise = default)
            => number switch {
                T value => new StatedNumber(native(value), []),
                Following<T> { Points: var points } following => new StatedNumber(
                    points.Fold(otherwise, (most, point) => Vector4.MaxMagnitude(most, native(point.Value))),
                    [new FollowedNumber(following.Field, following.Channel, (int)offset, lanes, points.Map(point => new field_knot { at = point.At, value = native(point.Value) }).Strict())]),
                null => new StatedNumber(otherwise, []),
            };
    }

    internal static nint Place<TRecord>(string member) where TRecord : unmanaged => Marshal.OffsetOf<TRecord>(member);

    [Description("Place of a list in its scene as a control names it, counted from 1")]
    internal static nint List<TScene>(string member) where TScene : unmanaged => Marshal.OffsetOf<TScene>(member) + 1;
}
