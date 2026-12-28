using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    private Transform Moved => Local.IfNone(Transform.Identity);

    [Description("The mesh that lays the material, where the mapping has one. It stands in the space of the mapping, and its texture coordinates are not yet divided into repeats")]
    public IO<Option<Mesh>> Sheet => Scopes.Acquired(Calls.Maybe(() => Mapping.TryGetMappingMesh(out Mesh? held) ? held : null));

    // --- [OBJECTS]

    public static int AvailableChannel(params Seq<RhinoObject> owners)
        => Enumerable.Range(2, int.MaxValue - 1).Except(owners.Bind(static owner => Conversions.Rows(owner.GetTextureChannels()) + InUse(owner)).Add(ObjectAttributes.OCSMappingChannelId)).First();

    private static Seq<int> InUse(RhinoObject owner)
        => Contents.Materials(owner).Bind(Contents.Tree).Choose(static content => content switch {
            RenderTexture texture when texture.GetProjectionMode() is TextureProjectionMode.MappingChannel => Some(texture.GetMappingChannel()),
            IAppearanceContent material => material.MappingChannel,
            _ => None,
        });

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => Conversions.Rows(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel => Read(rhinoObject, channel))).OnMainThread;

    private static IO<TexturePlacement> Read(RhinoObject owner, int channel)
        => Scopes.Acquired(Calls.Of(() => (owner.GetTextureMapping(channel, out Transform local), local)), static read => IO.lift(read.Value.Dispose))
            .Map(read => new TexturePlacement(channel, read.Value) { Local = Some(read.Out) });

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId),
            RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
            .Bind(_ => Calls.Accepted(() => rhinoObject.SetTextureMapping(Channel, Mapping, Moved) is not 0)).OnMainThread;

    [Description("""
        How a material lies on an object, for points of the object itself: by the mapping of a channel, or for channel zero by the box of the model, turned with the frame the object was given.
        None where the channel holds nothing, as Rhino then reads the parameters of the surface. The repeat is in units of the model
        """)]
    public static IO<Option<TexturePlacement>> Of(PlacedObject placed, int channel, double repeat = 1d)
        => IO.lift(() => Conversions.Rows(placed.Object.GetTextureChannels()).Find(held => held == (channel > 0 ? channel : ObjectAttributes.OCSMappingChannelId)))
            .Bind(found => found.Traverse(held => Read(placed.Object, held)).As())
            .Bind(held => channel > 0 ? IO.pure(held) : Boxed(Frame(held.ToSeq()).IfNone(placed.Placement), repeat).Map(Some)).OnMainThread;

    [Description("The box of the model for points that a frame takes there, as those of a mesh that stands in a block. The repeat is in units of the model")]
    public static IO<TexturePlacement> Boxed(Transform frame, double repeat = 1d) {
        Interval side = new(-1d, 1d);
        return from local in IO.lift(Fin<Transform> () => frame.TryGetInverse(out Transform back) ? back : Fault.Of(RhinoReason.Invalid, frame))
               from box in Scopes.Acquired(Calls.Of(() => TextureMapping.CreateBoxMapping(Plane.WorldXY, side, side, side, capped: true)))
               from laid in IO.lift(() => {
                   box.Projection = Projection.ClosestPoint;
                   box.UvwTransform = Transform.Diagonal(1d / repeat, 1d / repeat, 1d) * Transform.Translation(-1d, -1d, 0d) * Transform.Diagonal(2d, 2d, 1d);
                   return new TexturePlacement(1, box) { Local = Some(local) };
               })
               select laid;
    }

    [Description("Takes points of an object to the frame it was given, where it has one. Rhino keeps a frame as a box from 0 to 1 along each axis, which its mapping takes to -1 to 1")]
    public static Option<Transform> Frame(Seq<TexturePlacement> held)
        => held.Find(static row => row.Channel == ObjectAttributes.OCSMappingChannelId).Bind(static row => Conversions.Present(row.Moved.TryGetInverse(out Transform back),
            Transform.Translation(0.5d, 0.5d, 0.5d) * Transform.Diagonal(0.5d, 0.5d, 0.5d) * row.Mapping.PrimitiveTransform * back));

    [Description("Changes when a material would lie elsewhere. It holds what the model stores, to 9 digits, so every machine that opens the model has the same number")]
    public IO<UInt128> Digest
        => (from sheet in Sheet
            select ContentKeys.Of("TexturePlacement", hash => Seq(Mapping.PrimitiveTransform, Mapping.UvwTransform, Moved).Bind(static motion => toSeq(motion.ToDoubleArray(rowDominant: true)))
                .Fold(hash.Integer((int)Mapping.MappingType).Integer((int)Mapping.Projection).Flag(Mapping.Capped), static (rows, entry) => rows.Number(double.Round(entry, 9, MidpointRounding.ToEven)))
                .Optional(sheet, static (rows, mesh) => rows.Integer(mesh.DataCRC(0u))))).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoObject owner, Plane frame)
        => Scopes.Acquired(Calls.Of(() => TextureMapping.CreateOcsMapping(frame)))
            .Bind(mapping => new TexturePlacement(ObjectAttributes.OCSMappingChannelId, mapping).Assign(owner)).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoDoc doc, string label, Seq<RhinoObject> objects)
        => Commits.Commit(doc, label, objects.IterM(static found => Framed(found, found.ObjectFrame()))).Map(static _ => unit);

    public static IO<Unit> Cleared(RhinoDoc doc, string label, Seq<RhinoObject> objects, int channel, bool unusedOnly = false)
        => Commits.Commit(doc, label, objects.IterM(found =>
            unusedOnly && (!Conversions.Rows(found.GetTextureChannels()).Exists(held => held == channel) || InUse(found).Exists(held => held == channel))
                ? unitIO : Calls.Accepted(() => found.SetTextureMapping(channel, tm: null) is not 0))).Map(static _ => unit);

    // --- [COORDINATES]

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => (from points in IO.lift(Fin<Transform> () => Moved.TryGetInverse(out Transform inverse) ? inverse : Fault.Of(RhinoReason.Declined, Moved))
            from sheet in Sheet
            from found in IO.lift(() => Calls.Each(samples, (sample, index) => sheet.Match(
                Some: mesh => Optional(mesh.ClosestMeshPoint(Mapping.PrimitiveTransform * (points * sample.Point), maximumDistance: 0d))
                    .Map(at => (Texture: Mapping.UvwTransform * CoordinatesAt(at), Side: 1)).ToFin(Fault.Of(RhinoReason.Declined, sample.Point, index)),
                None: () => Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, points, Moved.Transpose()) switch {
                    0 => Fin.Fail<(Point3d Texture, int Side)>(Fault.Of(RhinoReason.Declined, sample.Point, index)),
                    var side => Fin.Succ((texture, side)),
                })))
            select found).Bracket();

    [Description("Texture coordinates at a point of a mesh, as Mesh.NormalAt and Mesh.ColorAt answer for normals and colors")]
    public static Point3d CoordinatesAt(MeshPoint at) {
        MeshFace face = at.Mesh.Faces[at.FaceIndex];
        return toSeq(at.T).Map((share, corner) => (Share: share, At: at.Mesh.TextureCoordinates[face[corner]]))
            .Fold(Point3d.Origin, static (sum, held) => sum + new Vector3d(held.Share * held.At.X, held.Share * held.At.Y, 0d));
    }

    public IO<Seq<Mesh>> Projected(MeshingParameters meshing, GeometryBase shape)
        => MeshRequest.Tessellate(shape, MeshType.Render, Some(meshing)).Map(meshes => {
            _ = meshes.Iter(mesh => mesh.SetTextureCoordinates(Mapping, Moved, lazy: false, seamCheck: true));
            return meshes;
        }).OnMainThread;
}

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
