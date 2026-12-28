using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DecalPlacement(Plane Frame, UnitsNet.Length Width, UnitsNet.Length Height) {
    public Option<Cylinder> Around { get; init; }
    public DecalProjection Projection { get; init; } = DecalProjection.Forward;

    [Range(0d, 1d)]
    public double Transparency { get; init; }

    public IO<Unit> Assign(RhinoDoc doc, RenderContent picture, Seq<Guid> objects)
        => from present in IO.lift(Fault.Unless(!objects.IsEmpty, RhinoReason.Missing, nameof(RhinoObject)))
           from committed in Commits.Commit(doc, picture.Name, Contents.Attach(doc, picture)
               >> ObjectEdits.Attributes(doc, new ObjectTarget.Ids(objects.Distinct().Strict()), _ => [AttributeSteps.Decals(new DecalEdit.Add(Stated(picture.Id, doc.ModelUnits)))])
                   .Map(static _ => unit))
           select unit;

    internal DecalCreateParams Stated(Guid picture, LengthUnit units) {
        (double width, double height) = (Quantities.As(Width, units), Quantities.As(Height, units));
        return Around.Match(
            Some: drum => {
                Vector3d axis = drum.Axis * Frame.YAxis < 0d ? -drum.Axis : drum.Axis;
                Point3d foot = drum.Center + (Frame.Origin - drum.Center) * axis * axis;
                return new DecalCreateParams {
                    TextureInstanceId = picture, DecalMapping = DecalMapping.Cylindrical, Transparency = Transparency,
                    MapToInside = (Frame.Origin - foot) * Frame.ZAxis < 0d,
                    Origin = foot + height / 2d * axis, VectorUp = axis, VectorAcross = Frame.Origin - foot,
                    Height = height, Radius = drum.Radius, EndLatitude = double.Min(width / drum.Radius, double.Tau),
                };
            },
            None: () => new DecalCreateParams {
                TextureInstanceId = picture, DecalMapping = DecalMapping.Planar, DecalProjection = Projection, Transparency = Transparency,
                Origin = Frame.Origin, VectorAcross = width * Frame.XAxis, VectorUp = height * Frame.YAxis,
            });
    }
}
