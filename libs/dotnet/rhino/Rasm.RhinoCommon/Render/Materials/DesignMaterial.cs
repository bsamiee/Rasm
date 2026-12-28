using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.Json;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FinishMaps(UInt128 Identity, Func<PixelExtent, Seq<material_property>, IO<MaterialMaps>> Read);

[Description("A flat sample of a design seen straight on, which fills the picture at a real width")]
public sealed record DesignPicture(UnitsNet.Length Width, PixelExtent Extent) {
    [Description("Without perspective, as for a scale drawing")]
    public bool Orthographic { get; init; }

    [Description("Share of the picture the surface goes on past each edge, so light and shadow there are those of a larger wall")]
    public float Margin { get; init; }

    [Description("Rays through each pixel. Omit for the usual count of a picture on screen. A print shows grain that a screen hides")]
    public Option<uint> Samples { get; init; }

    [Description("One picture on screen. A newer call for the same subject ends this one, which then answers none")]
    public Option<object> Subject { get; init; }
}

[Description("What a graphics processor adds to designs: their maps, pictures and a preview. Everything else about a design works without it")]
public interface IDesignForming {
    [Description("Files of the shader libraries a design was made with, beside the stages every design can use")]
    Seq<string> Shaders(MaterialDesign design);

    [Description("Reads a design whose stages come from these shader libraries too. Images it names are looked up from the origin")]
    IO<MaterialDesign> Open(string text, Seq<string> shaders, Option<string> origin);

    IO<FinishMaps> Maps(MaterialFinish finish);

    [Description("The finish on one object, with what stands around it. Read answers a picture of the whole object at the sizes its Extent gives")]
    [SupportedOSPlatform("macos")]
    IO<FinishMaps> Maps(MaterialFinish finish, LaidObject surface);

    [Description("Linear light with coverage in alpha")]
    IO<Option<PixelFrame>> Picture(MaterialDesign design, DesignPicture asked);

    [Description("Writes one repeat to an EXR while it forms, for repeats too large to hold")]
    IO<Unit> Write(MaterialFinish finish, int texels, Stream stream);

    [Description("What a preview hands surfaces to. It draws a design from the pixels each view shows")]
    IO<ISurfacePainter> Painter(RhinoDoc document);
}

[Description("Material that shows the maps a design was last formed into. They are kept with the model, so a system that cannot form shows them too")]
public abstract class BakedMaterial<TSelf, TState> : DefinedMaterial<TSelf, TState>, IAppearanceContent
    where TSelf : BakedMaterial<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private const string Maps = "maps";
    private const string Strength = "emission-multiplier";

    private volatile bool _disposed;

    private protected BakedMaterial() {
        DefaultPreviewGeometryType = PreviewGeometryType.Plane;
        _ = Fields.Add(Maps, "");
        _ = Fields.Add(Strength, 1d);
    }

    private protected bool IsDisposed => _disposed;

    [Description("The design as any object can wear it")]
    public abstract Fin<MaterialFinish> Finish { get; }

    public Option<int> MappingChannel => Binding.Read().Bind(Worn).Map(static finish => finish.MappingChannel).ToOption();

    public IO<MaterialAppearance> Appearance => IO.lift(() => Finish.Map<MaterialAppearance>(static finish => finish)).OnMainThread;

    public abstract IO<Unit> Prepare();

    public abstract Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated);

    // --- [MAPS]

    [Description("The maps it shows, or none before it was first formed")]
    public Option<MaterialBake> Shown
        => Conversions.Present(Fields.TryGetValue(Maps, out string held) && held.Length > 0, held).Bind(static text => MaterialBake.Read(text).ToOption());

    [Description("Whether the maps it shows were formed from the design as it is now. Known on every machine")]
    public bool IsFormed => Finish.ToOption().Exists(finish => Shown.Exists(bake => bake.Design == MaterialBake.Stated(finish)));

    protected sealed override uint Revision
        => Fields.TryGetValue(Maps, out string held) ? uint.CreateTruncating(XxHash3.HashToUInt64(MemoryMarshal.AsBytes(held.AsSpan()))) : 0u;

    [Description("Takes other maps, which are a cache of the design and the model and make no undo entry")]
    internal IO<Unit> Kept(MaterialBake bake, bool refresh = false)
        => unless(IO.lift(() => IsDisposed || (!refresh && Shown.Exists(held => (held.Identity, held.Gamma) == (bake.Identity, bake.Gamma)))),
            (Scopes.Acquired(IO.lift(() => BeginChange(ChangeContexts.Ignore)), _ => IO.lift(EndChange)) >> IO.lift(() => {
                Fields.Set(Maps, bake.Write());
                Fields.Set(Strength, bake.Emission);
            })).Bracket() >> Contents.Refresh(this) >> IO.lift(() => Optional(DocumentOwner).Iter(static doc => doc.Views.Redraw(deferred: true)))).As().OnMainThread;

    [Description("The maps it shows as the model needs them: unpacked from the file they were saved in, and in the gamma of the document. Maps kept meanwhile stay")]
    private protected IO<Option<MaterialBake>> Unpacked(Option<RhinoDoc> document, float gamma)
        => from held in IO.lift(() => Shown).OnMainThread
           from unpacked in (from bake in held from doc in document select bake.Unpack(doc)).IfNone(IO.pure(0))
           from coded in held.Traverse(bake => bake.Coded(gamma)).As()
           from kept in coded.Traverse(bake => when(IO.lift(() => Shown.Map(static now => now.Identity) == Some(bake.Identity)), Kept(bake, refresh: unpacked > 0)).As().OnMainThread).As()
           select coded;

    // --- [RHINO_MATERIALS]

    [Description("The design with the coordinates of what wears this material")]
    private protected abstract Fin<MaterialFinish> Worn(TState state);

    [Description("The maps it shows, formed again first where a design changed and this machine can")]
    private protected virtual IO<Option<MaterialBake>> Renewed => IO.lift(() => Shown).OnMainThread;

    public IO<RenderMaterial> Physical(RhinoDoc doc, RenderTexture.TextureGeneration textures)
        => from bake in textures is RenderTexture.TextureGeneration.Allow ? Renewed : IO.pure(Option<MaterialBake>.None)
           from finish in IO.lift(() => Binding.Read().Bind(Worn)).OnMainThread
           from material in bake.Match(
               Some: held => held.Physical(doc, finish, Conversions.Present(Name)),
               None: () => Scopes.Acquired(Calls.Of(() => ConvertToPhysicallyBased(textures)?.Material))
                   .Bind(simulation => Scopes.Transfer(Calls.Of(() => RenderMaterial.FromMaterial(simulation, doc)), created =>
                       Contents.Edit(created, DesignMaterial.Remember(finish)).Map(_ => created))).Bracket().OnMainThread)
           select material;

    private protected Unit Written(Option<MaterialBake> held, TState state, Material simulation, RenderTexture.TextureGeneration generation)
        => (held, Worn(state).ToOption()).Apply((bake, finish) => bake.Written(simulation, DocumentAssoc, finish, generation is not RenderTexture.TextureGeneration.Skip)).As()
            .IfNone(() => fun(simulation.ToPhysicallyBased)());

    [Description("Files a model carries along: the images its design names, and the maps it shows")]
    private protected static Option<Func<RenderContent, TState, IO<Seq<string>>>> Pictures
        => Some<Func<RenderContent, TState, IO<Seq<string>>>>(static (content, _) => Optional(content as TSelf).Map(static held => held.Files).IfNone(IO.pure(Seq<string>())));

    private IO<Seq<string>> Files
        => from finish in IO.lift(() => Finish.ToOption())
           from design in finish.Traverse(held => DesignMaterial.Resolve(held.Design, Optional(DocumentAssoc))).As()
           select (design.ToSeq().Bind(static held => held.Images.Filter(static image => image.Picture.IsNone).Map(static image => image.Path))
               + Shown.ToSeq().Bind(static bake => bake.Files.Map(static file => file.To()))).Distinct().Strict();

    protected override void Dispose(bool disposing) {
        _disposed = true;
        base.Dispose(disposing);
    }
}

[Guid("5f0b9c52-7a0e-4a36-9d0c-3f6d1b8a24e7")]
public sealed class DesignMaterial : BakedMaterial<DesignMaterial, MaterialFinish>, IDefined<ContentDefinition<MaterialFinish>> {
    private const string Design = "design";
    private const string Ready = "ready";

    private sealed class Request(MaterialFinish finish, DesignMaterial content, bool preview) {
        public MaterialFinish Finish { get; } = finish;
        public Option<uint> Document { get; } = Conversions.Serial(content.DocumentAssoc);
        public Option<Guid> Owner { get; } = Optional(content.DocumentOwner).Map(_ => content.Id);
        public bool Preview { get; } = preview;
    }

    private static readonly Atom<Option<(TimeProvider Clock, Option<IDesignForming> Forming)>> s_host = Atom(Option<(TimeProvider Clock, Option<IDesignForming> Forming)>.None);

    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Atom<Option<(MaterialDesign Design, UnitsNet.Length Width, int Texels)>> _settled = Atom(Option<(MaterialDesign Design, UnitsNet.Length Width, int Texels)>.None);

    [Description("What forms designs on this machine, else the refusal to show where one is needed")]
    public static Fin<IDesignForming> Forming => s_host.Value.Bind(static host => host.Forming).ToFin(Fault.Of(RhinoReason.Unavailable, nameof(Forming)));

    public override Fin<MaterialFinish> Finish => Binding.Read();

    private protected override Fin<MaterialFinish> Worn(MaterialFinish state) => state;

    public static Field<MaterialFinish, double> RepeatWidth { get; } = Row.Of<MaterialFinish, double>(
        "Repeat width", static finish => Some(finish.Width.Meters.ToDouble()),
        static (finish, meters) => finish with { Placed = Some(UnitsNet.Length.FromMeters(Quantities.Exact(meters))) },
        static _ => new Domain<double>.Measured(Scale.Length.Above(double.Epsilon))) with {
        Shown = static finish => !finish.IsMapped,
        Help = "Width one repeat covers. A wider repeat forms more of the material at the same scale.",
    };

    public static Field<MaterialFinish, double> Rotation { get; } = Row.Of<MaterialFinish, double>(
        "Rotation", static finish => Some(finish.Rotation), static (finish, value) => finish with { Rotation = value },
        static _ => new Domain<double>.Measured(Scale.Angle));

    public static Group<MaterialFinish> Mapping { get; } = new(
        Row.Of<MaterialFinish, int>("Mapping channel", static finish => Some(finish.MappingChannel),
            static (finish, value) => finish with { MappingChannel = value }, static _ => new Domain<int>.Measured(Scale.Count.Above(0d))) with {
            Help = "Channel zero follows the world or object frame. Positive values use the object's UV channels.",
            Presets = [("World or object", 0), ("UV", 1)],
        },
        Row.Of<MaterialFinish, double>("Scale", static finish => Some(finish.Scale), static (finish, value) => finish with { Scale = value },
            static _ => new Domain<double>.Measured(Scale.Free.Above(double.Epsilon) with { Usual = Some((0.25d, 4d)) })) with {
            Help = "Size of the material over its true size. Relief grows with it.",
        },
        RepeatWidth,
        Row.Of<MaterialFinish, double>("UV scale", static finish => Some(finish.MappedScale), static (finish, value) => finish with { MappedScale = value },
            static _ => new Domain<double>.Measured(Scale.Free.Above(double.Epsilon))) with { Shown = static finish => finish.IsMapped },
        Row.Of<MaterialFinish, double>("Offset U", static finish => Some(finish.Across), static (finish, value) => finish with { Across = value }),
        Row.Of<MaterialFinish, double>("Offset V", static finish => Some(finish.Up), static (finish, value) => finish with { Up = value }),
        Rotation,
        Row.Of<MaterialFinish, bool>("PBR displacement", static finish => Some(finish.Displacement),
            static (finish, value) => finish with { Displacement = value }) with {
            Help = "Use the height map for adaptive displacement in Rendered and Raytraced views. Turn off to use bump.",
        },
        Row.Of<MaterialFinish, int>("Texels", static finish => Some(finish.Texels), static (finish, value) => finish with { Texels = value },
            static _ => new Domain<int>.Measured(Scale.Count.Above(0d))) with {
            Help = "Texels across one repeat. More show finer detail up close and take longer to form.",
            Presets = [("1,024", 1_024), ("2,048", 2_048), ("4,096", 4_096), ("8,192", 8_192)],
        }) { Name = "Texture coordinates and height" };

    public static ContentDefinition<MaterialFinish> Definition { get; } = new(
        "Procedural", "A surface built and weathered at physical scale",
        new IconResource.Embedded(typeof(DesignMaterial).Assembly, "material.svg"),
        new MaterialFinish(MaterialListing.Current.Records.Find(static record => record.Role == Some(material_role.substance) && !record.Presets.IsEmpty)
            .ToFin(Fault.Of(ImagingReason.Missing, material_role.substance)).Bind(static record => MaterialDesign.Of(record, record.Presets[0])).ThrowIfFail())) {
        Context = Some<Func<MaterialFinish, MaterialFinish, MaterialFinish>>(static (held, finish) =>
            held.Reading.Previous.Exists(previous => ReferenceEquals(previous, finish.Design)) ? held
                : held with { Reading = (Some(finish.Design), Sources(finish), None) }),
        Fields = [
            ContentField.Of<MaterialFinish, string>("shaders", static finish => Conversions.Unset(Sources(finish)),
                static (finish, sources) => finish with {
                    Reading = (finish.Reading.Previous.Filter(previous => Conversions.Present(sources) == finish.Reading.Shaders
                        && previous.Library.ToOption().ForAll(static library => !library.IsClosed)), Conversions.Present(sources), None),
                }),
            ContentField.Of<MaterialFinish, string>("origin", static finish => Conversions.Unset(finish.Design.Origin),
                static (finish, directory) => finish with { Reading = finish.Reading with { Origin = Conversions.Present(directory) } }),
            ContentField.Of<MaterialFinish, string>(Design, static finish => finish.Design.To(), Reconstructed),
            ContentField.Of<MaterialFinish, double>("scale", static finish => finish.Scale, static (finish, value) => finish with { Scale = value }),
            ContentField.Of<MaterialFinish, double>("placed", static finish => finish.Placed.Map(static width => width.Meters.ToDouble()).IfNone(0d),
                static (finish, value) => finish with { Placed = Conversions.Present(value > 0d, value).Map(static meters => UnitsNet.Length.FromMeters(Quantities.Exact(meters))) }),
            ContentField.Of<MaterialFinish, double>("mapped-scale", static finish => finish.MappedScale, static (finish, value) => finish with { MappedScale = value }),
            ContentField.Of<MaterialFinish, double>("across", static finish => finish.Across, static (finish, value) => finish with { Across = value }),
            ContentField.Of<MaterialFinish, double>("up", static finish => finish.Up, static (finish, value) => finish with { Up = value }),
            ContentField.Of<MaterialFinish, double>("rotation", static finish => finish.Rotation, static (finish, value) => finish with { Rotation = value }),
            ContentField.Of<MaterialFinish, int>("mapping-channel", static finish => finish.MappingChannel, static (finish, value) => finish with { MappingChannel = value }),
            ContentField.Of<MaterialFinish, bool>("displacement", static finish => finish.Displacement, static (finish, value) => finish with { Displacement = value }),
            ContentField.Of<MaterialFinish, int>("texels", static finish => finish.Texels, static (finish, value) => finish with { Texels = value }),
        ],
        Form = [static scope => IO.lift(static () => s_host.Value.Map(static host => host.Clock).ToFin(Fault.Of(RhinoReason.Missing, typeof(TimeProvider))))
            .Bind(clock => Seq(Mapping, MaterialControls.Of(MaterialGrouping.Stage).Under<MaterialFinish>(static finish => Some(finish.Design),
                static (finish, design) => finish with { Design = design })).In(clock, ContentDefinition.Selected<MaterialFinish>)(scope))],
        Embedded = Pictures,
    };

    [Description("Every type of material a design needs, for the definition of a plug-in. Without what forms on a graphics processor, designs open, edit, assign and export, and show the maps they were saved with")]
    public static Seq<Registration> Registered(TimeProvider clock, Option<IDesignForming> forming = default) => [
        Registrations.Content<DesignMaterial>(s_host.SwapIO(_ => Some((clock, forming))).Map(unit)
            >> Contents.BeforeRender<DesignMaterial>(static material => material.Prepare())
            >> Contents.Changes.Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, change))
                .PerTurn().Within(static changes => toSeq(changes.Distinct().GroupBy(static change => change.Document)).IterM(static alike => RhinoDoc.Live(alike.Key).Map(doc =>
                    Followed(doc, toSeq(alike).Choose(change => change.Content.Bind(id => Optional(doc.RenderMaterials.Find(id) as DesignMaterial))).Strict())).IfNone(unitIO))).Scoped()
            >> RenderingEvent.Events.Of<RenderingEvent.SettingsChanged>()
                .Choose(static change => Conversions.Present(change.Setting is RenderSetting.GammaLinearWorkflow, change.Document.RuntimeSerialNumber))
                .PerTurn().Within(static rows => rows.Distinct().Choose(RhinoDoc.Live).IterM(Recoded), Delivery.Started).Scoped()),
        Registrations.Content<FormedMaterial>(Contents.BeforeRender<FormedMaterial>(static material => material.Prepare())),
    ];

    [Description("Forms again those that something in the model wears. Rhino counts the uses of a material some time after an assignment, so they are looked up")]
    private static IO<Unit> Followed(RhinoDoc doc, Seq<DesignMaterial> changed)
        => changed.IsEmpty ? unitIO : IO.lift(() => Contents.Worn(doc).Map(static worn => worn.Id).ToFrozenSet())
            .Bind(worn => changed.Filter(material => worn.Contains(material.Id)).Strict().IterM(static material => IO.lift(material.Binding.Read).Bind(material.Follow))).OnMainThread;

    private static IO<Unit> Recoded(RhinoDoc doc)
        => from designs in Contents.Rows<DesignMaterial>(doc)
           from asked in designs.IterM(static material => material._settled.SwapIO(static _ => None).Map(unit))
           from followed in Followed(doc, designs)
           from formed in Contents.Rows<FormedMaterial>(doc)
           from prepared in formed.IterM(static material => material.Prepare())
           select prepared;

    // --- [DESIGNS]

    [Description("Shader libraries of a design. A machine that cannot open them passes on the list it read")]
    private static Option<string> Sources(MaterialFinish finish)
        => Forming.Match(
            Succ: forming => Some(forming.Shaders(finish.Design)).Filter(static files => !files.IsEmpty).Map(static files => JsonSerializer.Serialize<IEnumerable<string>>(files)),
            Fail: _ => finish.Reading.Shaders);

    private static Fin<MaterialFinish> Reconstructed(MaterialFinish finish, string text) {
        (Option<MaterialDesign> previous, Option<string> sources, Option<string> origin) = finish.Reading;
        Option<(IDesignForming Forming, string Shaders)> needed = from shaders in sources.Filter(_ => previous.IsNone) from forming in Forming.ToOption() select (forming, shaders);
        return needed.Match(Some: Reopen, None: () => Read(previous.IfNone(finish.Design)))
            .Map(design => new MaterialFinish(design) { Reading = (None, sources.Filter(static _ => Forming.IsFail), None) });

        Fin<MaterialDesign> Reopen((IDesignForming Forming, string Shaders) held)
            => DictionaryCodec.Decoded(nameof(IDesignForming.Shaders), () => JsonSerializer.Deserialize<string[]>(held.Shaders)).Bind(paths => Session.Run(held.Forming.Open(text, toSeq(paths), origin)));

        Fin<MaterialDesign> Read(MaterialDesign design)
            => string.Equals(design.To(), text, StringComparison.Ordinal) && design.Origin == origin ? design
                : design.Library.Match(Succ: library => library.Design(text, origin),
                    Fail: _ => MaterialDesign.From(text).Map(read => origin.Map(read.At).IfNone(read)));
    }

    public static string FindAsset(RhinoDoc doc, string original)
        => Conversions.Present(Utilities.FindFile(doc, original, unpackFromBitmapTableIfNecessary: true)).IfNone(original);

    [Description("The design with each image it names where this machine has it: beside the model, on Rhino's search paths, or unpacked from the model")]
    public static IO<MaterialDesign> Resolve(MaterialDesign design, Option<RhinoDoc> document)
        => IO.lift(() => design.Images.Filter(static image => image.Picture.IsNone).Map(static image => image.Path).Distinct().Filter(static path => !File.Exists(path)).Strict())
            .Bind(missing => document.Filter(_ => !missing.IsEmpty).Match(
                Some: doc => IO.lift(() => {
                    FrozenDictionary<string, string> assets = missing.ToFrozenDictionary(identity, path => FindAsset(doc, path), StringComparer.Ordinal);
                    return design.Relocated(design.Origin.IfNone(() => Path.GetDirectoryName(missing[0]) ?? Directory.GetCurrentDirectory()),
                        path => assets.GetValueOrDefault(path, path));
                }).OnMainThread,
                None: () => IO.pure(design)));

    private static string FieldName(string key) => $"{nameof(MaterialFinish)}-{key}";

    internal static Fin<Option<MaterialFinish>> Source(RenderContent content)
        => content.Fields.ContainsField(FieldName(Design))
            ? Definition.Fields.FoldM(Definition.Default, (finish, row) =>
                Conversions.Required(content.Fields.GetField(FieldName(row.Key)), subject: row.Key).Bind(field => row.Read(field, finish))).As().Map(Some)
            : Option<MaterialFinish>.None;

    internal static Step<RenderContent> Remember(MaterialFinish finish)
        => Step.Write<RenderContent>(content =>
            (Scopes.Acquired(IO.lift(() => content.BeginCreateDynamicFields(automatic: true)), _ => IO.lift(content.EndCreateDynamicFields))
                >> Definition.Fields.IterM(row => Calls.Accepted(() => {
                    string name = FieldName(row.Key);
                    object value = row.Value(finish);
                    return content.Fields.ContainsField(name)
                        ? content.SetParameter(name, value)
                        : content.CreateDynamicField(name, localName: "", englishName: "", value, minValue: null, maxValue: null, sectionId: 0);
                }))).Bracket());

    private IO<Request> Asked => IO.lift(() => Binding.Read().Map(finish => new Request(finish, this, preview: false))).OnMainThread;

    public override IO<Unit> Prepare() => Forming.IsSucc ? Baked().Map(static _ => unit) : Asked.Bind(Followed);

    private protected override IO<Option<MaterialBake>> Renewed
        => Forming.IsSucc || Shown.IsSome ? Baked().Map(static held => Some(held)) : IO.pure(Option<MaterialBake>.None);

    public override Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated)
        => (stated, Forming.IsSucc) switch {
            (MaterialFinish finish, false) => [use(static () => new Material())
                .Bind(made => IO.lift(() => Shown.Iter(bake => ignore(bake.Written(made, doc, finish)))).Map(_ => made)).OnMainThread],
            _ => stated.Simulated(doc),
        };

    public IO<MaterialBake> Baked()
        => from request in Asked
           from document in Live(request)
           from bake in Forming.IsSucc
               ? MaterialBake.Of(request.Finish, document)
               : Followed(request) >> IO.lift(() => Shown.ToFin(Fault.Of(RhinoReason.Unavailable, nameof(FinishMaps))))
           from placed in Placed(request, bake)
           from settled in _settled.SwapIO(_ => Some(request.Finish.Formation))
           select bake;

    // --- [SIMULATION]

    protected override IO<Unit> Simulated(MaterialFinish state, Material simulation, RenderTexture.TextureGeneration generation) {
        bool cold = generation is RenderTexture.TextureGeneration.Allow && _settled.Value != Some(state.Formation);
        bool waits = cold && Forming.IsSucc && !RhinoApp.IsOnMainThread;
        return (waits ? MaterialBake.Of(state, Optional(DocumentAssoc)).Map(static bake => Some(bake)) : IO.lift(() => Shown))
            .Bind(held => IO.lift(() => Written(held, state, simulation, generation)))
            >> when(cold && !waits, Follow(state)).As();
    }

    protected override void OnMakeCopy(ref RenderContent newContent) {
        base.OnMakeCopy(ref newContent);
        _ = Optional(newContent as DesignMaterial).Iter(copy => {
            _ = copy.Binding.Context.Swap(_ => Binding.Context.Value);
            _ = copy._settled.Swap(_ => _settled.Value);
        });
    }

    private IO<Unit> Follow(MaterialFinish finish)
        => IO.lift(() => {
            Request request = new(finish, this, preview: true);
            Option<Request> active = _requested.Swap(previous => previous.Filter(held => held.Finish.Formation == finish.Formation)
                || Conversions.Present(_settled.Value != Some(finish.Formation), request));
            return active.Filter(held => ReferenceEquals(held, request))
                .Iter(held => ignore(Session.StartAsync(Followed(held).Ensuring(Completed(held)))));
        }).OnMainThread;

    private IO<Unit> Followed(Request request)
        => from document in Live(request)
           from gamma in MaterialBake.Decoding(document)
           from held in Unpacked(document, gamma)
           from formed in when(Forming.IsSucc, Formed(request, document, held, gamma)).As()
           from settled in when(IO.lift(() => Current(request)), _settled.SwapIO(_ => Some(request.Finish.Formation)).Map(unit)).As()
           select unit;

    private IO<Unit> Formed(Request request, Option<RhinoDoc> document, Option<MaterialBake> held, float gamma)
        => from maps in request.Finish.Maps(document)
           from stages in IO.lift(MaterialBake.Stages(request.Finish).Traverse(static side => PixelExtent.Validated(side, side)).As())
           from formed in unless(held.Exists(bake => bake.IsAvailable && stages.Last.Exists(finest => bake.Identity == MaterialBake.Key(maps, finest))),
               stages.IterM(extent => when(IO.lift(() => Current(request) && _settled.Value != Some(request.Finish.Formation)),
                   MaterialBake.Of(maps, request.Finish, extent, gamma).Bind(bake => Placed(request, bake))).As())).As()
           select formed;

    private IO<Unit> Completed(Request request)
        => _requested.SwapIO(active => active.Filter(held => !ReferenceEquals(held, request))).Map(unit);

    private bool Current(Request request) => !IsDisposed && (!request.Preview || _requested.Value.Exists(held => ReferenceEquals(held, request)));

    private IO<Option<RhinoDoc>> Live(Request request)
        => (from document in IO.lift(() => request.Document.Bind(RhinoDoc.Live))
            let live = Current(request) && document.IsSome == request.Document.IsSome
                && request.Owner.ForAll(id => document.Exists(doc => ReferenceEquals(FromId(doc, id), this)))
            from finish in live switch {
                true => IO.lift(Binding.Read),
                false => IO.fail<MaterialFinish>(Errors.Cancelled),
            }
            from current in unless(finish.Formation == request.Finish.Formation, IO.fail<Unit>(Errors.Cancelled)).As()
            select document).OnMainThread;

    private IO<Unit> Placed(Request request, MaterialBake bake) => Live(request).Bind(_ => Kept(bake)).OnMainThread;

    protected override void Dispose(bool disposing) {
        _ = _requested.Swap(static _ => None);
        base.Dispose(disposing);
    }

    // --- [PARAMETERS]

    private Option<(MaterialFinish Finish, MaterialParameter Parameter, Seq<double> Lanes)> Control(string name)
        => Fields.ContainsField(name) ? None
            : from finish in Binding.Read().ToOption()
              from library in finish.Design.Library.ToOption()
              from held in finish.Design.Located(name)
              from place in library.Listing.Place(held.Step.Stage, held.Path)
              from lanes in held.Step.Lanes(held.Path)
              select (finish, place.Parameter, lanes);

    public override object? GetParameter(string parameterName)
        => parameterName switch {
            Ready => Forming.IsSucc && _settled.Value.Exists(settled => Binding.Read().ToOption().Exists(finish => finish.Formation == settled)),
            _ => Control(parameterName).Bind(static held => Read(held.Parameter, held.Lanes)).IfNone(() => base.GetParameter(parameterName)),
        };

    public override bool SetParameter(string parameterName, object value)
        => Control(parameterName).Match(
            Some: held => Edited(parameterName, held.Parameter, value switch { Variant variant => variant.AsObject(), _ => value })
                .Bind(edit => held.Finish.Design.Edit(edit))
                .Match(Succ: next => base.SetParameter(Design, next.To())
                    && Binding.Retain(held.Finish with { Design = next }).Return(anything: true), Fail: static _ => false),
            None: () => base.SetParameter(parameterName, value));

    private static Option<object> Read(MaterialParameter parameter, Seq<double> lanes)
        => (parameter, lanes) switch {
            (MaterialParameter.Color, { Count: 3 or 4 }) => MaterialParameter.Color.From(toArray(lanes)).ToColor4f(),
            (MaterialParameter.Choice { Flags: false, Cases: var cases }, { Count: 1 }) => cases.Find(held => held.Value == (long)lanes[0]).Map<object>(static held => held.Name),
            (_, { Count: 1 }) => lanes[0],
            (_, { Count: 2 }) => new Vector2d(lanes[0], lanes[1]),
            (_, { Count: 3 }) => new Vector3d(lanes[0], lanes[1], lanes[2]),
            (_, { Count: 4 }) => new Point4d(lanes[0], lanes[1], lanes[2], lanes[3]),
            _ => None,
        };

    private static Fin<MaterialEdit> Edited(string place, MaterialParameter parameter, object? value)
        => value is string name ? MaterialEdit.Choose(place, name) : Lanes(place, parameter, value).Map(lanes => MaterialEdit.Set(place, lanes));

    private static Fin<Seq<double>> Lanes(string place, MaterialParameter parameter, object? value)
        => (parameter, value) switch {
            (MaterialParameter.Color color, Color shown) => toSeq(color.To(new Color4f(shown).ToUnicolour())),
            (MaterialParameter.Color color, Color4f shown) => toSeq(color.To(shown.ToUnicolour())),
            (_, Vector2d vector) => Seq(vector.X, vector.Y),
            (_, Vector3d vector) => Seq(vector.X, vector.Y, vector.Z),
            (_, Point4d point) => Seq(point.X, point.Y, point.Z, point.W),
            (_, int number) => Seq((double)number),
            (_, float number) => Seq((double)number),
            _ => Conversions.Cast<double>(value, place).Map(static number => Seq(number)),
        };
}
