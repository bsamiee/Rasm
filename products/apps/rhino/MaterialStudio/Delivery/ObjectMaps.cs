using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MaterialStudio.Editing;
using Rasm.Geometry.Meshes;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Interchange;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace MaterialStudio.Delivery;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ObjectMaps {
    private sealed record Slots(HashMap<TextureType, Func<int, Vector4>> Held) {
        internal Func<int, Vector4> At(TextureType role, Vector4 otherwise = default) => Held.Find(role).IfNone(() => _ => otherwise);

        internal Func<int, float> Level(TextureType role, float otherwise = 0f) {
            Func<int, Vector4> level = At(role, new Vector4(otherwise));
            return index => level(index).X;
        }
    }

    [Description("Maps of one object with its mesh, whose texture coordinates place them. A design is formed on the object where that is possible, and comes from the pictures it was saved with where it is not")]
    internal static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Read(RhinoDoc doc, RhinoObject found, ComponentIndex part, DeliverySettings asked, Seq<material_property> properties)
        => (from material in new SurfaceTarget(found.Id, part).Material(doc, asked.Side)
            from read in material switch {
                DesignMaterial or FormedMaterial when asked.Side is BakeSide.Front && DesignMaterial.Forming.IsSucc => Formed(doc, new ReachedSurface(found, part.IsSet ? Seq(part) : []), material, asked.Texels, properties),
                FormedMaterial held when asked.Side is BakeSide.Front && held.Shown.IsSome => Saved(doc, found, held),
                _ => from maps in Pictured(found, material, asked)
                     from shape in Shape(doc, found, None)
                     select (maps, shape),
            }
            select read).Bracket();

    private static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Formed(RhinoDoc doc, ReachedSurface surface, RenderMaterial material, int side, Seq<material_property> properties)
        => (from finish in IO.lift(() => MaterialFinish.Of(material).Bind(held => held.ToFin(Fault.Of(RhinoReason.Missing, material.Id)))).OnMainThread
            from read in Building.Forming.Maps(doc, surface, finish, side, properties)
            from measured in use(() => read.Surface)
            select (read.Maps, Some<MaterialShape>(new MaterialShape.Mesh(Body(measured.Mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble()))))).Bracket();

    private static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Saved(RhinoDoc doc, RhinoObject found, FormedMaterial material)
        => from bake in IO.lift(() => material.Shown.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialBake))))
           from finish in IO.lift(() => material.Finish).OnMainThread
           let slots = toSeq(bake.Slots).Filter(static slot => !slot.OverDisplacement).Strict()
           from pictures in slots.MapM(slot => bake.Picture(slot).Map(picture => picture.Map(pixels => (slot.Role, pixels))))
           from maps in MaterialBake.InBackground(IO.lift(() => Joined(slots, toHashMap(pictures.Somes()), bake.Emission, bake.Relief * finish.Scale)))
           from placed in TexturePlacement.Read(found)
           from shape in Shape(doc, found, placed.Find(row => material.MappingChannel == Some(row.Channel)))
           select (maps with { Placement = new MapPlacement.Unwrapped() }, shape);

    private static IO<MaterialMaps> Pictured(RhinoObject found, RenderMaterial material, DeliverySettings asked)
        => from held in Baked(material)
           let bake = new TextureBake(new BakeSurface(found) { Material = Some(material) }, new Size(asked.Texels, asked.Texels), asked.Side) { AllowCancel = true }
           from pictures in held.Slots.Filter(static slot => slot.Textured).MapM(slot => bake.Run(slot.Role).Bind(result => result switch {
               BakedTexture.Written { Path: var path } => MaterialBake.InBackground(ImageFile.Read(path.To(), values: !MaterialTexture.Colored(slot.Role)).Bind(picture => IO.lift(Measured(picture))))
                   .Map(picture => (slot.Role, Picture: picture)),
               BakedTexture.Canceled => IO.fail<(TextureType Role, PixelFrame Picture)>(Errors.Cancelled),
               BakedTexture.Submitted => IO.fail<(TextureType Role, PixelFrame Picture)>(Fault.Of(RhinoReason.Declined, slot.Role)),
           }))
           from maps in MaterialBake.InBackground(IO.lift(() => Joined(held.Slots, toHashMap(pictures), held.Emission, relief: 0d)))
           select maps with { Placement = new MapPlacement.Unwrapped(Some("1")) };

    private static IO<(Seq<MaterialSlot> Slots, double Emission)> Baked(RenderMaterial material)
        => material switch {
            DesignMaterial design => from finish in IO.lift(design.Binding.Read)
                                     from bake in design.Baked()
                                     select (bake.SlotsFor(finish), bake.Emission),
            _ => (from surface in Scopes.Acquired(Calls.Of(() => material.ToMaterial(RenderTexture.TextureGeneration.Allow)))
                  from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(surface.GetTextures())))
                  select (Slots: textures.Filter(static texture => texture.Enabled).Map(static texture => texture.TextureType).Distinct()
                      .Map(static role => new MaterialSlot(role, [], Textured: true)).Strict(), Emission: 1d)).Bracket().OnMainThread,
        };

    // --- [MESH]

    private static IO<Option<MaterialShape>> Shape(RhinoDoc doc, RhinoObject found, Option<TexturePlacement> placed)
        => (from mapping in placed.Match(Some: static held => IO.pure(held.Mapping), None: static () => use(Calls.Of(TextureMapping.CreateSurfaceParameterMapping)))
            from meshes in Calls.Many(() => found.GetMeshes(MeshType.Render))
            from copies in meshes.MapM(mesh => Scopes.Acquired(Calls.Copied(mesh, copy => copy.SetTextureCoordinates(mapping, placed.Bind(static held => held.Local).IfNone(Transform.Identity), lazy: false, seamCheck: placed.IsSome))))
            from whole in use(static () => new Mesh())
            from joined in IO.lift(() => {
                whole.Append(copies);
                return whole.Normals.Count == whole.Vertices.Count || whole.Normals.ComputeNormals();
            })
            select Conversions.Present(joined && whole.TextureCoordinates.Count == whole.Vertices.Count && whole.Faces.Count > 0, whole)
                .Map<MaterialShape>(mesh => new MaterialShape.Mesh(Body(mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble())))).Bracket().OnMainThread;

    internal static MeshBody Body(Mesh mesh, double meters) {
        float scale = (float)meters;
        Point3d middle = mesh.GetBoundingBox(accurate: false).Center;
        uint[] triangles = [.. mesh.Faces.ToIntArray(asTriangles: true).Chunk(3).Where(corners => corners.All(corner => corner >= mesh.TextureCoordinates.Count || mesh.TextureCoordinates[corner] is { X: >= 0f, Y: >= 0f }))
            .SelectMany(static corners => corners).Select(static corner => (uint)corner)];
        return new(mesh.Vertices.ToPoint3dArray().Select(point => new Vector3((float)(point.X - middle.X), (float)(point.Y - middle.Y), (float)(point.Z - middle.Z))).ToArray(), triangles) {
            Origin = (middle.X * meters, middle.Z * meters, -middle.Y * meters),
            Frame = new Matrix4x4(scale, 0f, 0f, 0f, 0f, 0f, -scale, 0f, 0f, scale, 0f, 0f, 0f, 0f, 0f, 1f),
            Normals = new(mesh.Normals.Select(static normal => new Vector3(normal.X, normal.Y, normal.Z)).ToArray(), triangles),
            Coordinates = new(mesh.TextureCoordinates.Select(static at => new Vector2(at.X, at.Y)).ToArray(), triangles),
        };
    }

    // --- [MAPS]

    private static Fin<PixelFrame> Measured(PixelFrame picture)
        => picture.Content.Encoding.IsSome ? picture.Converted(ColorMetadata.LinearSrgb.Encoding) : picture;

    internal static Fin<MaterialMaps> Joined(Seq<MaterialSlot> slots, HashMap<TextureType, PixelFrame> pictures, double emission, double relief) {
        Slots held = new(toHashMap(slots.Choose(slot => (pictures.Find(slot.Role).Map<Func<int, Vector4>>(static picture => index => picture[index]) || Even(slot)).Map(read => (slot.Role, read)))));
        Func<int, Vector4> color = held.At(TextureType.PBR_BaseColor, Vector4.One);
        Func<int, float> metal = held.Level(TextureType.PBR_Metallic);
        Func<int, float> covered = held.Level(TextureType.Opacity, 1f);
        Func<int, float> raised = held.Level(TextureType.PBR_Displacement, 0.5f);
        Seq<(PixelExtent Extent, Rectangle Window)> shapes = toSeq(pictures.Values).Map(static picture => (picture.Extent, picture.Window)).Distinct().Strict();
        return from alike in Fault.Unless(shapes.Count <= 1, RhinoReason.Mismatched, nameof(TextureBake))
               from texel in PixelExtent.Validated(1, 1)
               let shape = shapes.Head.IfNone((texel, new Rectangle(0, 0, 1, 1)))
               from maps in MaterialMaps.Of(MaterialValues.Empty, Planes().Filter(row => row.Roles.Exists(held.Held.ContainsKey))
                   .Map(row => PropertyPlane.Of(row.Property, shape.Extent, shape.Window, row.At)).Strict())
               select maps;

        Seq<(material_property Property, Seq<TextureType> Roles, Func<int, Vector4> At)> Planes() => [
            (material_property.@base, [TextureType.PBR_BaseColor], index => color(index) with { W = 1f }),
            (material_property.conductor, [TextureType.PBR_Metallic], index => color(index) with { W = metal(index) }),
            Single(material_property.specular_roughness, TextureType.PBR_Roughness),
            Single(material_property.geometry_opacity, TextureType.PBR_Alpha),
            Single(material_property.visibility, TextureType.PBR_AmbientOcclusion),
            Single(material_property.coat_roughness, TextureType.PBR_ClearcoatRoughness),
            (material_property.geometry_normal, [TextureType.Bump], Direction(TextureType.Bump)),
            (material_property.geometry_coat_normal, [TextureType.PBR_ClearcoatBump], Direction(TextureType.PBR_ClearcoatBump)),
            Weighted(material_property.coat, TextureType.PBR_Clearcoat, static _ => Vector4.One),
            Weighted(material_property.fuzz, TextureType.PBR_Sheen, static _ => Vector4.One),
            Weighted(material_property.subsurface, TextureType.PBR_Subsurface, held.At(TextureType.PBR_SubsurfaceScattering, Vector4.One)),
            (material_property.transmission, [TextureType.Opacity], index => new Vector4(Vector3.One, 1f - covered(index))),
            (material_property.emission, [TextureType.PBR_Emission], Lit(held.At(TextureType.PBR_Emission))),
            (material_property.coat_height, relief > 0d ? [TextureType.PBR_Displacement] : [], index => new Vector4((float)(relief * (raised(index) - 0.5f)))),
        ];

        static Option<Func<int, Vector4>> Even(MaterialSlot slot) => slot.Level switch {
            [var red, var green, var blue, ..] => Some<Func<int, Vector4>>(_ => new Vector4(red, green, blue, 1f)),
            _ => None,
        };

        Func<int, Vector4> Lit(Func<int, Vector4> light) => index => light(index) with { W = light(index).AsVector3() == Vector3.Zero ? 0f : (float)emission };

        (material_property, Seq<TextureType>, Func<int, Vector4>) Single(material_property property, TextureType role) => (property, [role], held.At(role));

        (material_property, Seq<TextureType>, Func<int, Vector4>) Weighted(material_property property, TextureType role, Func<int, Vector4> tint) {
            Func<int, float> weight = held.Level(role);
            return (property, [role], index => tint(index) with { W = weight(index) });
        }

        Func<int, Vector4> Direction(TextureType role) {
            Func<int, Vector4> picture = held.At(role, new Vector4(0.5f, 0.5f, 1f, 1f));
            return index => new Vector4(Vector3.Normalize(picture(index).AsVector3() * 2f - Vector3.One), 0f);
        }
    }
}
