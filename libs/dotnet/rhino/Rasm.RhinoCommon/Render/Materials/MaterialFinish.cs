using System.ComponentModel;
using System.Globalization;
using System.Runtime.Versioning;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialFinish(MaterialDesign Design) : MaterialAppearance {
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
        .Map(static step => string.Join(", ", step.Title.Cons(step.Base.Bind(step.Stage.Preset).Map(static preset => preset.Title).ToSeq())))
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

    // --- [READING]

    public static IO<MaterialFinish> Open(FilePath file)
        => MaterialBake.InBackground(IO.liftAsync(env => File.ReadAllTextAsync(file.To(), env.Token))
            .Bind(text => IO.lift(() => MaterialDesign.From(text).Map(design => new MaterialFinish(design.At(file.Folder.To()))))));

    public static Fin<Option<MaterialFinish>> Of(RenderMaterial material)
        => material switch {
            DesignMaterial held => held.Binding.Read().Map(static finish => Some(finish)),
            FormedMaterial held => held.Finish.Map(static finish => Some(finish)),
            _ => DesignMaterial.Source(material),
        };

    // --- [LAYING]

    [Description("Coordinates of the finish at the corners of flat triangles of an object, counted in repeats. Each is read inside its borders, as two that share an edge can lie in different places of the material")]
    internal IO<Seq<Point3d>> Repeats(RhinoDoc doc, PlacedObject placed, Seq<Point3d> triangles) {
        const double Inset = 0.1d;
        Transform standing = IsMapped ? Transform.Identity : placed.Placement;
        Seq<(Point3d, Vector3d)> samples = toSeq(triangles.Chunk(3)).Bind(corners => {
            Seq<Point3d> at = toSeq(corners).Map(corner => standing * corner).Strict();
            Vector3d sum = (Vector3d)at[0] + (Vector3d)at[1] + (Vector3d)at[2];
            Vector3d normal = Vector3d.CrossProduct(at[1] - at[0], at[2] - at[0]) * double.Sign(standing.Determinant);
            _ = normal.Unitize();
            return at.Map(corner => (Point3d.Origin + ((1d - (3d * Inset)) * (Vector3d)corner) + (Inset * sum), normal)).Strict();
        }).Strict();
        return (from placement in IsMapped
                    ? TexturePlacement.Read(placed.Object).Bind(held => IO.lift(held.Find(row => row.Channel == MappingChannel).ToFin(Fault.Of(RhinoReason.Missing, MappingChannel))))
                    : TexturePlacement.WorldBox().Map(static mapping => new TexturePlacement(1, mapping))
                from local in IO.lift(() => Projected(Formed).Local(doc)).OnMainThread
                from found in placement.Evaluate(samples)
                select toSeq(found.Chunk(3)).Bind(read => {
                    Seq<Vector3d> inner = toSeq(read).Map(row => (Vector3d)(local * row.Texture)).Strict();
                    Vector3d sum = inner[0] + inner[1] + inner[2];
                    return inner.Map(at => Point3d.Origin + ((at - (Inset * sum)) / (1d - (3d * Inset)))).Strict();
                }).Strict()).Bracket();
    }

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

    public IO<FinishMaps> Maps(Option<RhinoDoc> document = default)
        => from design in document.Match(Some: doc => DesignMaterial.Resolve(Design, doc), None: () => IO.pure(Design))
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from maps in forming.Maps(this with { Design = design })
           select maps;

    [Description("The same on one object, with what stands around it")]
    [SupportedOSPlatform("macos")]
    public IO<FinishMaps> Maps(LaidObject surface, Option<RhinoDoc> document = default)
        => from design in document.Match(Some: doc => DesignMaterial.Resolve(Design, doc), None: () => IO.pure(Design))
           from forming in IO.lift(static () => DesignMaterial.Forming)
           from maps in forming.Maps(this with { Design = design }, surface)
           select maps;

    public IO<(DesignMaterial Material, MaterialBake Bake)> Form(
        RhinoDoc doc, MaterialTarget target, Option<MaterialPlacement> placement = default, Option<string> name = default)
        => from assigned in target.Assign(doc, this, placement, name)
           from material in IO.lift(() => Conversions.Cast<DesignMaterial>(assigned, assigned.Id))
           from bake in material.Baked()
           select (material, bake);

    public override Seq<IO<Material>> Simulated(RhinoDoc doc)
        => MaterialBake.Stages(this).Map(texels => MaterialBake.Of(this with { Texels = texels }, Some(doc)).Bind(bake => use(static () => new Material())
            .Bind(made => IO.lift(() => bake.Written(made, doc, this)).Map(_ => made)).OnMainThread)).Strict();

    // --- [RHINO_MATERIALS]

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, new ContentSource.Type(typeof(DesignMaterial).GUID), name || Some(Title)), content =>
            from material in IO.lift(() => Conversions.Cast<DesignMaterial>(content, this))
            from preview in IO.lift(() => {
                material.DefaultPreviewSize = Quantities.As(Width, doc.ModelUnits);
                material.Tags = string.Join(';', Design.Steps.Map(static step => step.Stage.Name).Distinct());
            })
            from filed in Filed
            from stated in material.Binding.Change(_ => filed)
            select (RenderMaterial)material).OnMainThread;

    public override IO<Unit> Write(RenderMaterial material)
        => (from held in material is FormedMaterial { DocumentOwner: { } doc } formed ? formed.Restored(doc) : IO.lift(() => Conversions.Cast<DesignMaterial>(material, material.Id))
            from filed in Filed
            from stated in held.Binding.Change(_ => filed)
            select unit).OnMainThread;

    private IO<MaterialFinish> Filed
        => Design.Images.Exists(static image => image.Picture.IsSome)
            ? MaterialBake.InBackground(from folder in IO.lift(MaterialBake.Store)
                                        from saved in Design.Save(Path.Join(folder, string.Create(CultureInfo.InvariantCulture, $"{MaterialBake.Stated(this):x32}.json")))
                                        select this with { Design = saved })
            : IO.pure(this);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width)
        => this with { MappingChannel = channel, MappedScale = 1d, Placed = width || Placed };
}
