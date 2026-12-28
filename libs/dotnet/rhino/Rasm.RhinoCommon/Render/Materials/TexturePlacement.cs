using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Digests;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PlacementParts(Vector3d Position, Vector3d Scale, Vector3d Rotation, Vector3d Offset, Vector3d Repeat, Vector3d Turn);

public sealed record TexturePlacement(int Channel, TextureMapping Mapping) {
    public Option<Transform> Local { get; init; }

    private Transform Moved => Local.IfNone(Transform.Identity);

    // --- [OBJECTS]

    public static int AvailableChannel(params Seq<RhinoObject> owners)
        => Enumerable.Range(2, int.MaxValue - 1).Except(owners.Bind(static owner => toSeq(owner.GetTextureChannels())
            + Contents.Materials(owner).Bind(Contents.Tree).Choose(static content => content switch {
                RenderTexture texture when texture.GetProjectionMode() is TextureProjectionMode.MappingChannel => Some(texture.GetMappingChannel()),
                IAppearanceContent material => material.MappingChannel,
                _ => None,
            })).Add(ObjectAttributes.OCSMappingChannelId)).First();

    public static IO<Seq<TexturePlacement>> Read(RhinoObject rhinoObject)
        => IO.lift(() => toSeq(rhinoObject.GetTextureChannels())).Bind(channels => channels.MapM(channel =>
            Scopes.Acquired(Calls.Of(() => (rhinoObject.GetTextureMapping(channel, out Transform local), local)), static read => IO.lift(read.Value.Dispose))
                .Map(read => new TexturePlacement(channel, read.Value) { Local = Some(read.Out) }))).OnMainThread;

    public IO<Unit> Assign(RhinoObject rhinoObject)
        => IO.lift(() => Fault.Unless((Mapping.MappingType is TextureMappingType.OcsMapping) == (Channel == ObjectAttributes.OCSMappingChannelId),
            RhinoReason.Mismatched, (Mapping.MappingType, Channel)))
            .Bind(_ => Calls.Accepted(() => rhinoObject.SetTextureMapping(Channel, Mapping, Moved) is not 0)).OnMainThread;

    [Description("""
        How a material lies on an object, for points of the object itself: by the mapping of a channel, or for channel zero by the box of the model, turned with the frame the object was given.
        None where the channel holds nothing, as Rhino then reads the parameters of the surface. The repeat is in units of the model
        """)]
    public static IO<Option<TexturePlacement>> Of(PlacedObject placed, int channel, double repeat = 1d) {
        Interval side = new(-1d, 1d);
        return Read(placed.Object).Bind(held => channel > 0
            ? IO.pure(held.Find(row => row.Channel == channel))
            : from local in IO.lift(Fin<Transform> () => Frame(held).IfNone(placed.Placement).TryGetInverse(out Transform back) ? back : Fault.Of(RhinoReason.Invalid, placed.Path))
              from box in Scopes.Acquired(Calls.Of(() => TextureMapping.CreateBoxMapping(Plane.WorldXY, side, side, side, capped: true)))
              from laid in IO.lift(() => {
                  box.Projection = Projection.ClosestPoint;
                  box.UvwTransform = Transform.Diagonal(1d / repeat, 1d / repeat, 1d) * Transform.Translation(-1d, -1d, 0d) * Transform.Diagonal(2d, 2d, 1d);
                  return new TexturePlacement(1, box) { Local = Some(local) };
              })
              select Some(laid)).OnMainThread;
    }

    [Description("Takes points of an object to the frame it was given, where it has one. Rhino keeps a frame as a box from 0 to 1 along each axis, which its mapping takes to -1 to 1")]
    public static Option<Transform> Frame(Seq<TexturePlacement> held)
        => held.Find(static row => row.Channel == ObjectAttributes.OCSMappingChannelId).Bind(static row => Conversions.Present(row.Moved.TryGetInverse(out Transform back),
            Transform.Translation(0.5d, 0.5d, 0.5d) * Transform.Diagonal(0.5d, 0.5d, 0.5d) * row.Mapping.PrimitiveTransform * back));

    [Description("Changes when a material would lie elsewhere. It holds what the model stores, to 9 digits, so every machine that opens the model has the same number")]
    public IO<UInt128> Digest
        => (from sheet in Scopes.Acquired(Calls.Maybe(() => Mapping.TryGetMappingMesh(out Mesh? held) ? held : null))
            select ContentKeys.Of(nameof(TexturePlacement), hash => Seq(Mapping.PrimitiveTransform, Mapping.UvwTransform, Moved).Bind(static motion => toSeq(motion.ToDoubleArray(rowDominant: true)))
                .Fold(hash.Integer((int)Mapping.MappingType).Integer((int)Mapping.Projection).Flag(Mapping.Capped), static (rows, entry) => rows.Number(double.Round(entry, 9)))
                .Optional(sheet, static (rows, mesh) => rows.Integer(mesh.DataCRC(0u))))).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoObject owner, Plane frame)
        => Scopes.Acquired(Calls.Of(() => TextureMapping.CreateOcsMapping(frame)))
            .Bind(mapping => new TexturePlacement(ObjectAttributes.OCSMappingChannelId, mapping).Assign(owner)).Bracket().OnMainThread;

    public static IO<Unit> Framed(RhinoDoc doc, string label, Seq<RhinoObject> objects)
        => Commits.Commit(doc, label, objects.IterM(static found => Framed(found, found.ObjectFrame()))).Map(static _ => unit);

    public static IO<Unit> Cleared(RhinoDoc doc, string label, Seq<RhinoObject> objects, int channel)
        => Commits.Commit(doc, label, objects.IterM(found => Calls.Accepted(() => found.SetTextureMapping(channel, tm: null) is not 0))).Map(static _ => unit);

    // --- [PARTS]

    public IO<PlacementParts> Parts
        => IO.lift(() => {
            Mapping.Decompose(
                Moved, out Vector3d position, out Vector3d scale, out Vector3d rotation, out Vector3d offset, out Vector3d repeat, out Vector3d turn);
            return new PlacementParts(position, scale, rotation, offset, repeat, turn);
        });

    public IO<Seq<(Point3d Texture, int Side)>> Evaluate(Seq<(Point3d Point, Vector3d Normal)> samples)
        => (from points in IO.lift(Fin<Transform> () => Moved.TryGetInverse(out Transform inverse) switch {
            true => inverse,
            false => Fault.Of(RhinoReason.Declined, Moved),
        })
            from sheet in Scopes.Acquired(Calls.Maybe(() => Mapping.TryGetMappingMesh(out Mesh? held) ? held : null))
            from found in IO.lift(() => Calls.Each(samples, (sample, index) => sheet.Match(
                Some: mesh => Drawn(mesh, Mapping.PrimitiveTransform * (points * sample.Point), index),
                None: () => Mapping.Evaluate(sample.Point, sample.Normal, out Point3d texture, points, Moved.Transpose()) switch {
                    0 => Fin.Fail<(Point3d Texture, int Side)>(Fault.Of(RhinoReason.Declined, sample.Point, index)),
                    var side => Fin.Succ((texture, side)),
                })))
            select found).Bracket();

    private Fin<(Point3d Texture, int Side)> Drawn(Mesh sheet, Point3d point, int index)
        => Optional(sheet.ClosestMeshPoint(point, maximumDistance: 0d)).ToFin(Fault.Of(RhinoReason.Declined, point, index)).Map(found => {
            MeshFace face = sheet.Faces[found.FaceIndex];
            Seq<(double Share, Point2f At)> corners = toSeq(found.T).Map((share, corner) => (share, sheet.TextureCoordinates[face[corner]])).Strict();
            return (Mapping.UvwTransform * new Point3d(corners.Sum(static corner => corner.Share * corner.At.X), corners.Sum(static corner => corner.Share * corner.At.Y), 0d), 1);
        });

    // --- [COORDINATES]

    public IO<Seq<Mesh>> Projected(MeshingParameters meshing, GeometryBase shape)
        => MeshRequest.Tessellate(shape, MeshType.Render, Some(meshing)).Map(meshes => {
            _ = meshes.Iter(mesh => mesh.SetTextureCoordinates(Mapping, Moved, lazy: false, seamCheck: true));
            return meshes;
        }).OnMainThread;

    public IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source)
        => Prepared(source, mesh => {
            Transform local = Moved;
            mesh.SetCachedTextureCoordinates(Mapping, ref local);
        }, mesh => mesh.GetCachedTextureCoordinates(Mapping.Id));

    public static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepare(Mesh source, RhinoObject owner, Material material, Texture texture)
        => Prepared(source, mesh => mesh.SetCachedTextureCoordinatesFromMaterial(owner, material), mesh => mesh.GetCachedTextureCoordinates(owner, texture))
            .OnMainThread;

    private static IO<(Mesh Mesh, int Dimension, Seq<Point3d> Coordinates)> Prepared(
        Mesh source, Action<Mesh> prepare, Func<Mesh, CachedTextureCoordinates?> read, [CallerArgumentExpression(nameof(read))] string expression = "")
        => Scopes.Transfer(Calls.Copied(source, prepare), mesh =>
            Scopes.Acquired(Calls.Of(() => read(mesh), expression))
                .Map(cache => (mesh, cache.Dim, toSeq(cache).Strict()))
                .Bracket());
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
