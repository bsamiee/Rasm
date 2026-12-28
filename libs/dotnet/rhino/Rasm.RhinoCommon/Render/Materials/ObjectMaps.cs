using System.ComponentModel;
using System.Drawing;
using System.Numerics;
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
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    Reads the maps of one object with its mesh, whose texture coordinates place them, for a file that holds both.
    A design is formed on the object where that is possible, comes from the pictures it was saved with where it is not, and any other material is baked by Rhino
    """)]
public sealed record ObjectMaps([property: Description("Texels on the longer side at most")] int Side) {
    public BakeSide Face { get; init; } = BakeSide.Front;

    [Description("Forms a design on the object. Omit for the maps the object was saved with")]
    public Option<ObjectForming> Forming { get; init; }

    public IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Read(RhinoDoc doc, SurfaceTarget target, params Seq<material_property> properties)
        => (from found in Calls.Of(() => doc.Objects.FindId(target.Object)).OnMainThread
            from material in target.Material(doc, Face)
            let own = Conversions.Present(Face is BakeSide.Front, material)
            from formed in Forming.Filter(_ => DesignMaterial.Forming.IsSucc && own.Exists(static held => held is DesignMaterial or FormedMaterial))
                .Traverse(forming => Formed(doc, new ReachedSurface(found, target.Face.IsSet ? [target.Face] : []), material, forming, properties)).As()
            from read in formed.Match(
                Some: IO.pure,
                None: () => own.Bind(static held => Optional(held as FormedMaterial)).Filter(static held => held.Shown.IsSome).Match(
                    Some: held => Saved(doc, found, held, properties),
                    None: () => from maps in Pictured(doc, found, material, properties)
                                from shape in Shape(doc, found, None)
                                select (maps, shape)))
            select read).Bracket();

    // --- [READING]

    private IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Formed(RhinoDoc doc, ReachedSurface surface, RenderMaterial material, ObjectForming forming, Seq<material_property> properties)
        => (from finish in IO.lift(() => MaterialFinish.Of(material).Bind(held => held.ToFin(Fault.Of(RhinoReason.Missing, material.Id)))).OnMainThread
            from read in forming.Maps(doc, surface, finish, Side, properties)
            from measured in use(() => read.Surface)
            select (read.Maps, Some<MaterialShape>(new MaterialShape.Mesh(Body(measured.Mesh, Quantities.From(1d, doc.ModelUnits).Meters.ToDouble()))))).Bracket();

    private static IO<(MaterialMaps Maps, Option<MaterialShape> Shape)> Saved(RhinoDoc doc, RhinoObject found, FormedMaterial material, Seq<material_property> properties)
        => from bake in IO.lift(() => material.Shown.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialBake)))).OnMainThread
           from stated in IO.lift(() => from finish in material.Finish from surface in material.Binding.Read() select (finish.Scale, surface.Texel)).OnMainThread
           from maps in bake.Maps(properties)
           from laid in IO.lift(() => (maps with { Placement = new MapPlacement.Unwrapped(Pitch: Some(stated.Texel / Quantities.Exact(stated.Scale))) }).At(stated.Texel * maps.Extent.Width))
           from placed in TexturePlacement.Read(found)
           from shape in Shape(doc, found, placed.Find(row => material.MappingChannel == Some(row.Channel)))
           select (laid, shape);

    private IO<MaterialMaps> Pictured(RhinoDoc doc, RhinoObject found, RenderMaterial material, Seq<material_property> properties)
        => from held in Slots(doc, material)
           let bake = new TextureBake(new BakeSurface(found) { Material = Some(material) }, new Size(Side, Side), Face) { AllowCancel = true }
           from maps in MaterialSampling.Restored(held.Slots, slot => slot.Textured ? Baked(bake, slot.Role).Map(static picture => Some(picture)) : IO.pure(Option<PixelFrame>.None), held.Spans, properties)
           select maps with { Placement = new MapPlacement.Unwrapped(Some("1")) };

    private static IO<PixelFrame> Baked(TextureBake bake, TextureType role)
        => bake.Run(role).Bind(result => result switch {
            BakedTexture.Written { Path: var path } => MaterialBake.InBackground(PictureFile.Read(path.To(), values: !MaterialTexture.Colored(role))
                .Bind(static picture => IO.lift(() => picture.Content.Encoding.IsSome ? picture.Converted(ColorEncoding.LinearSrgb) : picture))),
            BakedTexture.Canceled => IO.fail<PixelFrame>(Errors.Cancelled),
            BakedTexture.Submitted => IO.fail<PixelFrame>(Fault.Of(RhinoReason.Declined, role)),
        });

    private static IO<(Seq<MaterialSlot> Slots, (double Emission, double Relief, double Radius) Spans)> Slots(RhinoDoc doc, RenderMaterial material)
        => material switch {
            DesignMaterial design => from finish in IO.lift(design.Binding.Read).OnMainThread
                                     from bake in design.Baked()
                                     select (bake.Lit(bake.SlotsFor(finish)), (bake.Emission, bake.Relief * finish.Scale, bake.ScatteringRadius * finish.Scale)),
            _ => (from gamma in MaterialBake.Decoding(doc)
                  from simulation in Scopes.Acquired(Calls.Of(() => material.ToMaterial(RenderTexture.TextureGeneration.Allow)))
                  from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(simulation.GetTextures())))
                  from surface in material.TypeId == ContentUuids.PhysicallyBasedMaterialType ? PhysicalMaterial.Read(material) : IO.lift(() => {
                      simulation.ToPhysicallyBased();
                      return PhysicalMaterial.Surface(simulation.PhysicallyBased, material.ModelUnits, 1d, []);
                  })
                  let slots = Stated(surface, textures.Filter(static texture => texture.Enabled).Map(static texture => texture.TextureType).Distinct().Strict())
                  select (new MaterialBake([], 0d) { Gamma = gamma }.Lit(slots), (surface.EmissionMultiplier, 0d, surface.SubsurfaceScatteringRadius.Meters.ToDouble()))).Bracket().OnMainThread,
        };

    private static Seq<MaterialSlot> Stated(PhysicalMaterial surface, Seq<TextureType> pictured) {
        (bool coated, bool scatters) = (Shows(TextureType.PBR_Clearcoat, surface.Clearcoat > 0d), Shows(TextureType.PBR_Subsurface, surface.Subsurface > 0d));
        Seq<(TextureType Role, Color4f Level, bool Shown)> stated = [
            (TextureType.PBR_BaseColor, surface.BaseColor, true),
            (TextureType.PBR_Metallic, Even(surface.Metallic), true),
            (TextureType.PBR_Roughness, Even(surface.Roughness), true),
            (TextureType.PBR_Alpha, Even(surface.Alpha), surface.Alpha < 1d),
            (TextureType.Opacity, Even(surface.Opacity), surface.Opacity < 1d),
            (TextureType.PBR_Emission, surface.Emission, surface.Emission is { R: > 0f } or { G: > 0f } or { B: > 0f }),
            (TextureType.PBR_Clearcoat, Even(surface.Clearcoat), coated),
            (TextureType.PBR_ClearcoatRoughness, Even(surface.ClearcoatRoughness), coated),
            (TextureType.PBR_Sheen, Even(surface.Sheen), surface.Sheen > 0d),
            (TextureType.PBR_Subsurface, Even(surface.Subsurface), scatters),
            (TextureType.PBR_SubsurfaceScattering, surface.SubsurfaceScatteringColor, scatters),
            (TextureType.PBR_SubsurfaceScatteringRadius, Even(1d), scatters),
        ];
        return (stated.Filter(row => Shows(row.Role, row.Shown)) + pictured.Filter(role => !stated.Exists(row => row.Role == role)).Map(static role => (Role: role, Level: Even(1d), Shown: true)))
            .Map(row => new MaterialSlot(row.Role, [row.Level.R, row.Level.G, row.Level.B], pictured.Contains(row.Role))).Strict();

        bool Shows(TextureType role, bool shown) => shown || pictured.Contains(role);

        static Color4f Even(double value) => new((float)value, (float)value, (float)value, 1f);
    }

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

    [Description("The mesh as files hold it, in meters with y up, at its place in the model. Faces without a place in the maps go from it")]
    internal static MeshBody Body(Mesh mesh, double meters) {
        _ = SurfaceMeasurement.DropUnplaced(mesh);
        (Point3d middle, float scale) = (mesh.GetBoundingBox(accurate: false).Center, (float)meters);
        return SurfaceMeasurement.Body(mesh, Transform.Identity, meters) with {
            Origin = (middle.X * meters, middle.Z * meters, -middle.Y * meters),
            Frame = new Matrix4x4(scale, 0f, 0f, 0f, 0f, 0f, -scale, 0f, 0f, scale, 0f, 0f, 0f, 0f, 0f, 1f),
        };
    }
}
