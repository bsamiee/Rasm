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

    internal bool Passing => this is Volume { Rewritten: true } or Solved;

    // --- [BINDING]

    internal IO<BoundField> Bound(MetalRenderer renderer)
        => this switch {
            Picture { Image: var image } => Uploaded(renderer, image, MTLTextureType.k2D).Map(static texture =>
                new BoundField(new field_picture { picture = Slot(texture, field_picture_form.single), sampling = field_sampling.linear, lanes = 3u, weight = 4u }, texture)),
            Volume { Texture: var texture, Box: var box } => Deep(texture).Map(_ => new BoundField(new field_picture {
                picture = Slot(texture, field_picture_form.volume), sampling = field_sampling.linear,
                place = new field_placement { basis = field_basis.site, origin = box.Map(static held => held.Corner).IfNone(Vector3.Zero) },
                extent = box.Map(static held => held.Size).IfNone(Vector3.Zero),
            }, texture)),
            Solved { Quantity: var quantity } => IO.pure(new BoundField(quantity.Reading, quantity.Texture)),
        };

    internal IO<IMTLTexture> Deepened(MetalRenderer renderer)
        => this switch {
            Picture { Image: var image } => Uploaded(renderer, image, MTLTextureType.k3D),
            Volume { Texture: var texture } => Deep(texture),
            Solved { Quantity.Texture: var texture } => IO.pure(texture),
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

internal readonly record struct BoundField(field_picture Record, IMTLTexture Texture);

internal sealed record BoundFields(Seq<SimulationField> Fields, Seq<BoundField> Bound, Seq<FollowedRow> Rows) {
    internal bool Passing => Fields.Exists(static field => field.Passing);

    internal static IO<BoundFields> Of(MetalRenderer renderer, Seq<SimulationField> shapes, Seq<FollowedRow> rows) {
        Seq<SimulationField> fields = (shapes + rows.Bind(static row => row.Numbers.Map(static number => number.Field))).Distinct().Strict();
        return fields.MapM(field => field.Bound(renderer)).Map(bound => new BoundFields(fields, bound.Strict(), rows.Strict()));
    }

    internal uint Number(SimulationField field) => (uint)(Fields.Map((held, index) => (held, index)).Find(entry => entry.held == field).Map(static entry => entry.index + 1).IfNone(0));

    internal unsafe simulation_fields Stated(PinnedMemory pins) {
        field_picture* records = pins.Of<field_picture>(Bound.Map(static field => field.Record).ToArray());
        field_node[] nodes = [.. Bound.Map((_, index) => new field_node { type = (uint)field_kind.picture, record = records + index })];
        field_control[] controls = [.. Rows.Bind(row => row.Numbers.Map(number => new field_control {
            field = Number(number.Field), lane = (field_lane)number.Channel, offset = (uint)number.Offset, lanes = number.Lanes, scalar = parameter_scalar.float32,
            rows = (uint)row.List, row = (uint)row.Row,
            response = new field_response {
                blend = field_blend.linear, knots = new() { first = pins.Of<field_knot>(number.Knots.ToArray()), count = (uint)number.Knots.Count },
            },
        }))];
        return new simulation_fields {
            fields = pins.Of<field_node>(nodes), field_count = (nuint)nodes.Length, controls = pins.Of<field_control>(controls), control_count = (nuint)controls.Length,
        };
    }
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
