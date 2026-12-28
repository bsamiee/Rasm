using System.ComponentModel;
using System.Globalization;
using Rasm.Imaging.Color;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Forming;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A design with its scale, how it lies and how finely it forms, as an object wears it")]
public sealed record MaterialFinish(MaterialDesign Design) : MaterialAppearance {
    private const long HeldTexels = 1L << 24;
    private const int FinestSide = 1 << 13;

    internal (Option<MaterialDesign> Previous, Option<string> Shaders, Option<string> Origin) Reading { get; init; }

    public double Scale { get; init; } = 1d;
    public Option<UnitsNet.Length> Placed { get; init; }
    public double Across { get; init; }
    public double Up { get; init; }
    public double Rotation { get; init; }
    public int MappingChannel { get; init; }
    public double MappedScale { get; init; } = 1d;
    public bool Displacement { get; init; }
    public int Texels { get; init; } = 2_048;

    public UnitsNet.Length Width => Placed.IfNone(() => Design.Width * Scale);

    public UnitsNet.Length Formed => Placed.Map(width => width / Scale).IfNone(Design.Width);

    public bool IsMapped => MappingChannel > 0;

    public override Option<UnitsNet.Length> Repeat => Some(Width);

    public override string Title => Design.Steps.Head
        .Map(static step => string.Join(", ", step.Title.Cons(step.Preset.ToSeq())))
        .IfNone(DesignMaterial.Definition.Caption);

    internal (MaterialDesign Design, UnitsNet.Length Width, int Texels) Formation => (Design, Formed, Texels);

    public TextureProjection Projected(UnitsNet.Length formed) => MappingChannel switch {
        > 0 => new TextureProjection.Mapped(MappingChannel, TextureWrapType.Repeating) {
            Repeat = new Vector3d(1d / MappedScale, 1d / MappedScale, 1d), Offset = new Vector3d(Across, Up, 0d), Rotation = new Vector3d(0d, 0d, Rotation),
        },
        _ => new TextureProjection.Boxed(formed * Scale, formed * Scale) {
            OffsetMeters = new Vector3d(Across, Up, 0d) * Width.Meters.ToDouble(), Rotation = new Vector3d(0d, 0d, Rotation),
        },
    };

    [Description("The same material with so many of its repeats in one, where they lay, each formed as finely as far as 8,192 texels on a side go. What is drawn over it has that much more room before it comes round")]
    public MaterialFinish Widened(int repeats)
        => this with {
            Placed = Some(Width * repeats),
            Across = Across / repeats,
            Up = Up / repeats,
            MappedScale = MappedScale * repeats,
            Texels = int.Max(Texels, int.Min(FinestSide, int.CreateSaturating((long)Texels * repeats))),
        };

    // --- [READING]

    public static IO<MaterialFinish> Open(FilePath file)
        => IO.liftAsync(env => File.ReadAllTextAsync(file.To(), env.Token))
            .Bind(text => IO.lift(() => MaterialDesign.From(text).Map(design => new MaterialFinish(design.At(file.Folder.To()))))).OffMainThread;

    [Description("""
        A finished print as a material: the sheet once in each repeat at its true size, margins included, and nothing around it, with a texel for each of its pixels.
        Its lower left corner lies where a placement starts, so a panel of its size takes it whole from that corner.
        A renderer draws the supplied picture graph once. Use the picture and press overload for a sheet that can also be printed on the processor
        """)]
    public static IO<MaterialFinish> Of(string name, PrintedSheet print)
        => (from opened in IO.lift(static () => DesignMaterial.Forming.Bind(static forming => forming.Renderer.ToFin(Fault.Of(RhinoReason.Unsupported, nameof(IRenderer)))))
            from renderer in opened
            from view in IO.lift(print.Window.Match(Some: Fin.Succ, None: () => print.Whole))
            from edit in MaterialEdit.Add(name, print with { Window = view }, renderer)
            from finish in Printed(edit, view)
            select finish).Bracket().OffMainThread;

    [Description("Prints a picture at its physical size, with the press and the paper size stated in meters, on the available renderer or the processor")]
    public static IO<MaterialFinish> Of(string name, PixelFrame picture, Preset<PrintProof> press, System.Numerics.Vector2 size, System.Numerics.Vector2 paper) {
        WholeSheet stock = press.Value.Sheet.Sized(UnitsNet.Length.FromMeters(Quantities.Exact(paper.X)), UnitsNet.Length.FromMeters(Quantities.Exact(paper.Y)));
        PrintedSheet print = new(Picture.Of(picture, ColorEncoding.LinearSrgb), picture.Extent, size, press.Value with { Sheet = stock });
        return (from forming in IO.lift(static () => DesignMaterial.Forming)
                from view in IO.lift(print.Whole)
                from edit in forming.Renderer.Match(
                    Some: opened => opened.Bind(renderer => MaterialEdit.Add(name, print with { Window = view }, renderer)),
                    None: () => MaterialEdit.Add(name, picture, press, size, paper, view))
                from finish in Printed(edit, view)
                select finish).Bracket().OffMainThread;
    }

    private static IO<MaterialFinish> Printed(MaterialEdit edit, SheetView view)
        => from design in IO.lift(MaterialDesign.Of(edit))
           let side = double.Max(view.Size.X, view.Size.Y)
           select new MaterialFinish(design) {
               Placed = Some(UnitsNet.Length.FromMeters(Quantities.Exact(side))), Up = 1d - (view.Size.Y / side), Texels = int.Max(view.Extent.Width, view.Extent.Height),
           };

    public static Fin<Option<MaterialFinish>> Of(RenderMaterial material)
        => material switch {
            DesignMaterial held => held.Finish.Map(static finish => Some(finish)),
            FormedMaterial held => held.Finish.Map(static finish => Some(finish)),
            _ => DesignMaterial.Source(material),
        };

    // --- [LAYING]

    [Description("Coordinates of the finish at the corners of flat triangles of an object, counted in repeats. Each is read inside its borders, as two that share an edge can lie in different places of the material")]
    public IO<Seq<Point3d>> Repeats(RhinoDoc doc, PlacedObject placed, Seq<Point3d> triangles) {
        const double Inset = 0.1d;
        Seq<(Point3d, Vector3d)> samples = toSeq(triangles.Chunk(3)).Bind(static corners => {
            Vector3d sum = (Vector3d)corners[0] + (Vector3d)corners[1] + (Vector3d)corners[2];
            Vector3d normal = Vector3d.CrossProduct(corners[1] - corners[0], corners[2] - corners[0]);
            _ = normal.Unitize();
            return toSeq(corners).Map(corner => (Point3d.Origin + ((1d - (3d * Inset)) * (Vector3d)corner) + (Inset * sum), normal)).Strict();
        }).Strict();
        return (from laid in TexturePlacement.Of(placed, MappingChannel)
                from placement in IO.lift(laid.ToFin(Fault.Of(RhinoReason.Missing, MappingChannel)))
                from local in IO.lift(() => Projected(Formed).Local(doc)).OnMainThread
                from found in placement.Evaluate(samples)
                select toSeq(found.Chunk(3)).Bind(read => {
                    Seq<Vector3d> inner = toSeq(read).Map(row => (Vector3d)(local * row.Texture)).Strict();
                    Vector3d sum = inner[0] + inner[1] + inner[2];
                    return inner.Map(at => Point3d.Origin + ((at - (Inset * sum)) / (1d - (3d * Inset)))).Strict();
                }).Strict()).Bracket();
    }

    [Description("Meshes of surfaces with the coordinates of the finish on them, counted in repeats, to lay a picture of one repeat over whatever wears it")]
    public IO<Seq<Mesh>> Repeated(RhinoDoc doc, Seq<ReachedSurface> surfaces)
        => surfaces.MapM(surface =>
            from shape in surface.Placed.Object.Geometry.DuplicateFaces(surface.Faces)
            from parts in MeshRequest.Tessellate(shape, MeshType.Render)
            let corners = parts.Bind(static part => {
                Point3d[] places = part.Vertices.ToPoint3dArray();
                return toSeq(part.Faces.ToIntArray(asTriangles: true)).Map(corner => places[corner]);
            }).Strict()
            from repeats in Repeats(doc, surface.Placed, corners)
            from mesh in Scopes.Acquired(IO.lift(() => {
                Mesh laid = new();
                laid.Vertices.AddVertices(corners);
                _ = laid.TextureCoordinates.AddRange([.. repeats.Map(static at => new Point2f(at.X, at.Y))]);
                _ = laid.Faces.AddFaces(toSeq(Range(0, corners.Count / 3)).Map(static index => new MeshFace(3 * index, 3 * index + 1, 3 * index + 2)));
                _ = laid.Transform(surface.Placed.Placement);
                return laid;
            }))
            select mesh).OnMainThread;

    [Description("""
        Takes each flat part of an object to the design it wears, as a layout counts its faces: meters with x along the courses, y up and z into the wall.
        Parts are in the coordinates of the object itself. None where the finish bends over a part by more than one of its texels
        """)]
    public IO<Seq<Option<Transform>>> Lying(RhinoDoc doc, PlacedObject placed, Seq<Rectangle3d> parts) {
        Seq<int> halves = [0, 1, 3, 2, 3, 1];
        double repeat = Formed.Meters.ToDouble();
        return Repeats(doc, placed, parts.Bind(part => halves.Map(part.Corner)).Strict()).Map(found => parts.Zip(toSeq(found.Chunk(halves.Count)), Laid).Strict());

        Option<Transform> Laid(Rectangle3d part, Point3d[] at) {
            (Vector3d across, Vector3d up) = (at[1] - at[0], at[2] - at[0]);
            Seq<(Point3d Read, Point3d Flat)> far = [(at[3], at[0] + across + up), (at[4], at[2]), (at[5], at[1])];
            (double along, double rise) = (repeat / part.Width, repeat / part.Height);
            double area = double.Abs(along * rise * ((across.X * up.Y) - (across.Y * up.X)));
            return Conversions.Present(area is > 0d and < double.PositiveInfinity && far.ForAll(corner => corner.Read.DistanceTo(corner.Flat) * Texels <= 1d),
                Transform.Identity with {
                    M00 = along * across.X,
                    M01 = rise * up.X,
                    M03 = repeat * at[0].X,
                    M10 = along * across.Y,
                    M11 = rise * up.Y,
                    M13 = repeat * (at[0].Y - 1d),
                    M22 = -double.Sqrt(area),
                } * Transform.PlaneToPlane(part.Plane with { Origin = part.Corner(0) }, Plane.WorldXY));
        }
    }

    // --- [FORMING]

    [Description("One repeat of the design at its true size, as every map of it is formed")]
    public MaterialDomain.Tile Tile(PixelExtent extent) => new(extent) { Width = Some(Formed) };

    [Description("Properties of one repeat, so many texels on a side, or all where none is named. A repeat past 16 million texels lies in a file that is read where it is looked at")]
    public IO<MaterialMaps> Maps(int texels, Seq<MaterialProperty> properties = default, Option<RhinoDoc> document = default)
        => from extent in IO.lift(PixelExtent.Validated(texels, texels))
           from source in Source(document)
           from maps in source.Read(extent, properties).OffMainThread
           select maps;

    internal IO<FinishMaps> Source(Option<RhinoDoc> document)
        => from design in DesignMaterial.Resolve(Design, document)
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from identity in design.Identity
           select new FinishMaps(ContentKeys.Of("Repeat", hash => hash.Integer(identity).Number(Formed.Meters.ToDouble())), (extent, properties) =>
               from library in forming.Library(design)
               from maps in (long)extent.Width * extent.Height > HeldTexels
                   ? IO.lift(static () => MaterialBake.Files).Bind(files => files.Maps(library, design, Tile(extent), properties))
                   : use(library.Compile(design)).Bind(program => program.Bake(Tile(extent), properties)).Bracket()
               select maps);

    [Description("Writes one repeat to an EXR while it forms, for repeats too large to hold")]
    public IO<Unit> Write(Stream stream, int texels, Option<RhinoDoc> document = default)
        => (from design in DesignMaterial.Resolve(Design, document)
            from forming in IO.lift(static () => DesignMaterial.Forming)
            from library in forming.Library(design)
            from extent in IO.lift(PixelExtent.Validated(texels, texels))
            from program in use(library.Compile(design))
            from raster in use(program.Raster(Tile(extent)))
            from written in raster.Archive(stream, placement: Some<MapPlacement>(new MapPlacement.Tile(Some(Width))))
            select written).Bracket().OffMainThread;

    public override Option<(TextureProjection Projection, MaterialAppearance Appearance)> OnDisplacedMesh()
        => Displacement ? Some<(TextureProjection, MaterialAppearance)>((Projected(Formed), this with { MappingChannel = 1, MappedScale = IsMapped ? MappedScale : 1d })) : None;

    public override Seq<IO<Material>> Simulated(RhinoDoc doc)
        => MaterialBake.Stages(this).Map(texels => MaterialBake.Of(this with { Texels = texels }, Some(doc)).Bind(bake => use(static () => new Material())
            .Bind(made => IO.lift(() => bake.Written(made, doc, this)).Map(_ => made)).OnMainThread)).Strict();

    [Description("A Physically Based material that shows this design in any Rhino. It keeps the design, to be edited again")]
    public IO<RenderMaterial> Physical(RhinoDoc doc, Option<string> name = default) => MaterialBake.Of(this, Some(doc)).Bind(bake => bake.Physical(doc, this, name));

    [Description("Raises the mesh of objects by the relief of this design, at its true height")]
    public IO<Unit> Displace(RhinoDoc doc, Seq<Guid> objects) => MaterialBake.Of(this, Some(doc)).Bind(bake => bake.Displace(doc, this, objects));

    // --- [RHINO_MATERIALS]

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, new ContentSource.Type(typeof(DesignMaterial).GUID), name || Some(Title)), content =>
            from material in IO.lift(() => Conversions.Cast<DesignMaterial>(content, this))
            from preview in IO.lift(() => {
                material.DefaultPreviewSize = Quantities.As(Width, doc.ModelUnits);
                material.Tags = string.Join(';', Design.Steps.Map(static step => step.Kind).Distinct());
            })
            from filed in Filed
            from stated in material.Binding.Change(_ => filed)
            select (RenderMaterial)material).OnMainThread;

    public override IO<Unit> Write(RenderMaterial material)
        => (from held in material is FormedMaterial { DocumentOwner: { } doc } formed ? formed.Restored(doc) : IO.lift(() => Conversions.Cast<DesignMaterial>(material, material.Id))
            from filed in Filed
            from stated in held.Binding.Change(_ => filed)
            select unit).OnMainThread;

    [Description("The same finish with every picture it holds in memory in a file of this machine, for a design that leaves this process as text")]
    public IO<MaterialFinish> Filed
        => Design.Images.Exists(static image => image.Picture.IsSome)
            ? (from folder in IO.lift(MaterialBake.Store)
               from identity in Design.Identity
               from saved in Design.Save(Path.Join(folder, string.Create(CultureInfo.InvariantCulture, $"{identity:x32}.json")))
               select this with { Design = saved }).OffMainThread
            : IO.pure(this);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width)
        => this with { MappingChannel = channel, MappedScale = 1d, Placed = width || Placed };
}
