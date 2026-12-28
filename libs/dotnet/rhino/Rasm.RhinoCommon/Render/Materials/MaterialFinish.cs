using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Content;
using Rhino;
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

    public UnitsNet.Length Width => Placed.IfNone(() => Design.Width * Scale);

    public UnitsNet.Length Formed => Placed.Map(width => width / Scale).IfNone(Design.Width);

    public bool IsMapped => MappingChannel > 0;

    public override Option<UnitsNet.Length> Repeat => Some(Width);

    public override string Title => Design.Steps.Head
        .Map(static step => string.Join(", ", step.Stage.Name.Cons(step.Base.Map(static name => name.Replace('_', ' ')).ToSeq())))
        .IfNone(DesignMaterial.Definition.Caption);

    internal (MaterialDesign Design, UnitsNet.Length Width) Formation => (Design, Formed);

    internal TextureProjection Projection => MappingChannel switch {
        > 0 => new TextureProjection.Mapped(MappingChannel, TextureWrapType.Repeating) {
            Repeat = new Vector3d(1d / MappedScale, 1d / MappedScale, 1d), Offset = new Vector3d(Across, Up, 0d), Rotation = new Vector3d(0d, 0d, Rotation),
        },
        _ => new TextureProjection.Boxed(Width, Width) {
            OffsetMeters = new Vector3d(Across, Up, 0d) * Width.Meters.ToDouble(), Rotation = new Vector3d(0d, 0d, Rotation),
        },
    };

    public override IO<RenderMaterial> Create(RhinoDoc doc, Option<string> name = default)
        => Scopes.Transfer(Contents.Create(doc, new ContentSource.Type(typeof(DesignMaterial).GUID), name || Some(Title)), content =>
            from material in IO.lift(() => Conversions.Cast<DesignMaterial>(content, this))
            from preview in IO.lift(() => {
                material.DefaultPreviewSize = Quantities.As(Width, doc.ModelUnits);
                material.Tags = string.Join(';', Design.Steps.Map(static step => step.Stage.Name).Distinct());
            })
            from stated in material.Binding.Change(_ => this)
            select (RenderMaterial)material).OnMainThread;

    public override IO<Unit> Write(RenderMaterial material)
        => IO.lift(() => Conversions.Cast<DesignMaterial>(material, material.Id)).Bind(held => held.Binding.Change(_ => this)).Map(static _ => unit);

    public override MaterialAppearance Mapped(int channel, Option<UnitsNet.Length> width)
        => this with { MappingChannel = channel, MappedScale = 1d, Placed = width || Placed };
}
