using System.ComponentModel;
using System.Globalization;
using System.Runtime.Versioning;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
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
