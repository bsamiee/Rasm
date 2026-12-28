using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Metal;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Metal.Simulation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DomainSide {
    [Description("Nothing passes")] Closed = (int)simulation_side.closed,
    [Description("Matter leaves, and what lies beyond comes in")] Open = (int)simulation_side.open,
    [Description("What leaves comes back at the other end")] Periodic = (int)simulation_side.periodic,
}

public readonly record struct DomainSides(DomainSide X, DomainSide Y, DomainSide Z) {
    public static DomainSides Closed { get; } = new(DomainSide.Closed, DomainSide.Closed, DomainSide.Closed);
    public static DomainSides Open { get; } = new(DomainSide.Open, DomainSide.Open, DomainSide.Open);
    public static DomainSides Periodic { get; } = new(DomainSide.Periodic, DomainSide.Periodic, DomainSide.Periodic);

    internal (simulation_side X, simulation_side Y, simulation_side Z) Records => ((simulation_side)X, (simulation_side)Y, (simulation_side)Z);
}

public sealed record SimulationDomain([property: Description("Extent of the box in meters. An axis shorter than one cell is flat")] Vector3 Size) {
    [Description("First corner of the box in the scene, in meters")]
    public Vector3 Origin { get; init; }

    [Description("What holds matter in at the start of each axis")]
    public DomainSides Lower { get; init; }

    [Description("What holds matter in at the end of each axis")]
    public DomainSides Upper { get; init; }

    internal simulation_domain Record {
        get {
            simulation_domain record = new() { size = Size };
            (record.lower[0], record.lower[1], record.lower[2]) = Lower.Records;
            (record.upper[0], record.upper[1], record.upper[2]) = Upper.Records;
            return record;
        }
    }
}

public closed record FieldSource {
    [Description("Texture with a depth of its own, laid across the box")]
    public sealed record Volume(IMTLTexture Texture) : FieldSource {
        [Description("Whether the texture is written again after the frame it serves. Its frames are then solved once, and a time that needs them again is refused")]
        public bool Rewritten { get; init; }
    }

    [Description("Flat picture laid across the box, its top toward the end of the second axis and alike along the third")]
    public sealed record Picture(Rasm.Imaging.Picture Image) : FieldSource;

    internal bool Passing => this is Volume { Rewritten: true };

    internal IO<IMTLTexture> Bound(MetalRenderer renderer)
        => this switch {
            Volume { Texture: var texture } => IO.lift(Fault.Unless(texture.TextureType is MTLTextureType.k3D, MetalReason.Invalid, texture.TextureType).Map(_ => texture)),
            Picture { Image: var image } => renderer.Rendered(image).Bind(frame => IO.lift(() => Uploaded(renderer.Device, frame))),
        };

    private static unsafe Fin<IMTLTexture> Uploaded(IMTLDevice device, PixelFrame frame) {
        (int width, int height) = (frame.Extent.Width, frame.Extent.Height);
        int stride = checked(4 * width);
        using MTLTextureDescriptor shape = new() {
            TextureType = MTLTextureType.k3D, PixelFormat = MTLPixelFormat.RGBA16Float, Width = (nuint)width, Height = (nuint)height, Depth = 1,
            StorageMode = MTLStorageMode.Shared, Usage = MTLTextureUsage.ShaderRead,
        };
        return Optional(device.CreateTexture(shape)).ToFin(Fault.Of(MetalReason.OutOfMemory, frame.Extent)).Map(texture => {
            using MemoryOwner<Half> texels = MemoryOwner<Half>.Allocate(checked(stride * height));
            Memory2D<Half> rows = texels.Memory.AsMemory2D(height, stride);
            _ = toSeq(Range(0, height)).Iter(row => TensorPrimitives.ConvertToHalf(
                MemoryMarshal.Cast<Vector4, float>(frame.View.Span.GetRowSpan(row)), rows.Span.GetRowSpan(height - 1 - row)));
            nuint bytes = (nuint)stride * (nuint)sizeof(Half);
            fixed (Half* start = texels.Span)
                texture.ReplaceRegion(MTLRegion.Create3D(0, 0, 0, (nint)width, height, 1), 0, 0, (nint)start, bytes, bytes * (nuint)height);
            return texture;
        });
    }
}

public enum ShapeMeasure {
    [Description("Signed meters to a surface, negative inside")] Distance = (int)simulation_shape_kind.distance,
    [Description("Share of each place the shape covers, in the first channel")] Coverage = (int)simulation_shape_kind.coverage,
    [Description("Coverage in the fourth channel, and color multiplied by it in the others")] Colors = (int)simulation_shape_kind.picture,
}

public closed record SimulationShape {
    [Description("Box with rounded edges. Rounding of half the extent on every axis gives a ball")]
    public sealed record Solid(UnitsNet.Length Rounding = default) : SimulationShape;

    [Description("Drawn mask, moving picture, sculpted volume or an earlier result")]
    public sealed record Filled(FieldSource Field, ShapeMeasure Measure = ShapeMeasure.Coverage) : SimulationShape;

    [Description("Middle of the shape in the scene, in meters")]
    public Vector3 Center { get; init; }

    [Description("Half the size of its box in meters")]
    public required Vector3 Extent { get; init; }

    [Description("Rotation about its middle")]
    public Quaternion Turn { get; init; } = Quaternion.Identity;

    public static Solid Ball(Vector3 center, UnitsNet.Length radius) => new(radius) { Center = center, Extent = new Vector3((float)radius.Meters) };

    internal bool Passing => this is Filled { Field.Passing: true };

    internal IO<BoundShape> Bound(MetalRenderer renderer, Vector3 origin) {
        simulation_shape placed = new() { center = Center - origin, extent = Extent, turn = Turn };
        return this switch {
            Solid { Rounding: var rounding } => IO.pure(new BoundShape(placed with { kind = simulation_shape_kind.solid, radius = (float)rounding.Meters }, None)),
            Filled { Field: var field, Measure: var measure } => field.Bound(renderer).Map(texture => new BoundShape(placed with {
                field = new metal_table_texture_3d { handle = (ulong)(nint)texture.Handle },
                kind = (simulation_shape_kind)measure,
            }, Some(texture))),
        };
    }
}

internal readonly record struct BoundShape(simulation_shape Record, Option<IMTLTexture> Field);

[Description("Skin that warms or cools what touches it")]
public sealed record BodyHeat(Temperature Skin, [property: Description("How quickly matter beside it takes that temperature")] Frequency Rate);

[Description("Something that stands in a flow of air, water or grains and moves it")]
public sealed record SimulationBody(SimulationShape Shape) {
    [Description("Travel in meters a second")]
    public Vector3 Velocity { get; init; }

    [Description("Turning rate about its middle in radians a second, along the axis of the turn")]
    public Vector3 Spin { get; init; }

    [Description("Share of its speed a flow keeps on the way through the thinnest side, as through a screen or a tree. 0 for a wall")]
    [Range(0d, 1d)] public float Openness { get; init; }

    [Description("Omit for a body that gives and takes no heat")]
    public Option<BodyHeat> Heat { get; init; }

    internal IO<(simulation_body Record, Option<IMTLTexture> Field)> Bound(MetalRenderer renderer, Vector3 origin)
        => Shape.Bound(renderer, origin).Map(shape => (new simulation_body {
            shape = shape.Record, velocity = Velocity, spin = Spin, openness = Openness,
            temperature = Heat.Map(static heat => (float)heat.Skin.Kelvins).IfNone(0f), warming = Heat.Map(static heat => (float)heat.Rate.PerSecond).IfNone(0f),
        }, shape.Field));
}
