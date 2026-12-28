using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialPlacement(TextureMappingType Shape) {
    public Plane Frame { get; init; } = Plane.WorldXY;
    public Option<UnitsNet.Length> Width { get; init; }
    public Option<int> Channel { get; init; }

    public bool IsMeasured => Shape is TextureMappingType.PlaneMapping or TextureMappingType.BoxMapping or TextureMappingType.OcsMapping;

    public Option<MaterialPlacement> Spanning(Point3d end, LengthUnit units, double tolerance) {
        Vector3d along = Frame.ClosestPoint(end) - Frame.Origin;
        return Conversions.Present(IsMeasured && along.Length > tolerance, along).Map(axis => this with {
            Frame = new Plane(Frame.Origin, axis, Vector3d.CrossProduct(Frame.Normal, axis)),
            Width = Some(Quantities.From(axis.Length, units)),
        });
    }

    internal MaterialPlacement OnMesh => Shape switch {
        TextureMappingType.OcsMapping => this with { Shape = TextureMappingType.BoxMapping },
        _ => this,
    };

    // --- [MAPPING]

    internal int ChannelOn(Seq<RhinoObject> owners) => Shape switch {
        TextureMappingType.OcsMapping => 0,
        _ => Channel.IfNone(() => TexturePlacement.AvailableChannel(owners)),
    };

    internal IO<Option<TexturePlacement>> Mapping(Option<UnitsNet.Length> width, LengthUnit units, int channel) {
        Interval span = new(0d, (Width || width).Map(length => Quantities.As(length, units)).IfNone(1d));
        return Shape switch {
            TextureMappingType.None => IO.pure(Option<TexturePlacement>.None),
            TextureMappingType.SurfaceParameters => Created(channel, TextureMapping.CreateSurfaceParameterMapping),
            TextureMappingType.PlaneMapping => Created(channel, () => TextureMapping.CreatePlaneMapping(Frame, span, span, span)),
            TextureMappingType.BoxMapping => Created(channel, () => TextureMapping.CreateBoxMapping(Frame, span, span, span, capped: true)),
            TextureMappingType.OcsMapping => Created(ObjectAttributes.OCSMappingChannelId, () => TextureMapping.CreateOcsMapping(Frame)),
            _ => IO.fail<Option<TexturePlacement>>(Fault.Of(RhinoReason.Unsupported, Shape)),
        };

        static IO<Option<TexturePlacement>> Created(int at, Func<TextureMapping> create)
            => Scopes.Acquired(Calls.Of(create)).Map(mapping => Some(new TexturePlacement(at, mapping)));
    }

    internal MaterialAppearance Applied(MaterialAppearance appearance, int channel) => Shape switch {
        TextureMappingType.None => appearance,
        _ => appearance.Mapped(channel, Width || appearance.Repeat),
    };
}
