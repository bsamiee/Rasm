using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.IO.Hashing;
using System.Runtime.InteropServices;
using System.Text.Json;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Maps;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Material that shows the maps a design was last formed into. They are kept with the model, so a system that cannot form shows them too")]
public abstract class BakedMaterial<TSelf, TState> : DefinedMaterial<TSelf, TState>, IAppearanceContent
    where TSelf : BakedMaterial<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private const string Maps = "maps";
    private const string Strength = "emission-multiplier";

    private readonly Atom<Option<(TState State, MaterialBake Bake)>> _opened = Atom(Option<(TState State, MaterialBake Bake)>.None);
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

    public bool States(string field) => field is not (Maps or Strength);

    public IO<MaterialAppearance> Appearance => IO.lift(() => Finish.Map<MaterialAppearance>(static finish => finish)).OnMainThread;

    public abstract IO<Unit> Prepare();

    public abstract Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated);

    // --- [MAPS]

    [Description("The maps it shows, or none before it was first formed")]
    internal Option<MaterialBake> Shown
        => Conversions.Present(Fields.TryGetValue(Maps, out string held) && held.Length > 0, held).Bind(static text => MaterialBake.Read(text).ToOption());

    [Description("The maps asked for where it shows them, or did when the model was opened, whichever machine and version formed them. An undo then brings them back")]
    internal Option<MaterialBake> Standing(TState state, FinishMaps maps, PixelExtent extent)
        => (Shown.ToSeq() + _opened.Value.Filter(held => held.State.Equals(state)).Map(static held => held.Bake).ToSeq()).Choose(bake => bake.Answering(maps, extent)).Head
            .Map(bake => ignore(_opened.Swap(held => held.IsSome ? held : Some((State: state, Bake: bake)))).Return(bake));

    [Description("Whether another version of the library than the one in hand formed the maps it shows. They stay until a person forms them again")]
    public virtual bool IsFromAnotherVersion
        => Shown.Exists(bake => Finish.Bind(static finish => finish.Design.Library).ToOption().Exists(library => library.Digest != bake.Build));

    protected sealed override uint Revision
        => Fields.TryGetValue(Maps, out string held) ? uint.CreateTruncating(XxHash3.HashToUInt64(MemoryMarshal.AsBytes(held.AsSpan()))) : 0u;

    [Description("Takes other maps, which are a cache of the design and the model and make no undo entry")]
    internal IO<Unit> Kept(MaterialBake bake, bool refresh = false)
        => unless(IO.lift(() => IsDisposed || (!refresh && Shown.Exists(held => (held.Identity, held.Build, held.Gamma) == (bake.Identity, bake.Build, bake.Gamma)))),
            (Scopes.Acquired(IO.lift(() => BeginChange(ChangeContexts.Ignore)), _ => IO.lift(EndChange)) >> IO.lift(() => {
                Fields.Set(Maps, bake.Write());
                Fields.Set(Strength, bake.Emission);
            })).Bracket() >> Contents.Refresh(this) >> IO.lift(() => Optional(DocumentOwner).Iter(static doc => doc.Views.Redraw(deferred: true)))).As().OnMainThread;

    [Description("Lets the maps it shows belong to no design, so they form again and are seen until then")]
    internal IO<Unit> Outdated
        => from held in IO.lift(() => Shown).OnMainThread
           from kept in held.Traverse(bake => Kept(bake with { Identity = default })).As()
           from forgotten in _opened.SwapIO(static _ => None)
           select unit;

    [Description("The maps it shows as the model needs them: unpacked from the file they were saved in, and in the gamma of the document. Maps kept meanwhile stay")]
    private protected IO<Option<MaterialBake>> Unpacked(Option<RhinoDoc> document, float gamma)
        => from held in IO.lift(() => Shown).OnMainThread
           from unpacked in held.Traverse(bake => bake.Unpack(document)).As()
           from coded in held.Traverse(bake => bake.Coded(gamma)).As()
           from kept in coded.Traverse(bake => when(IO.lift(() => Shown.Map(static now => now.Identity) == Some(bake.Identity)), Kept(bake, refresh: unpacked.Exists(static count => count > 0))).As().OnMainThread).As()
           select coded;

    // --- [RHINO_MATERIALS]

    [Description("The design with the coordinates of what wears this material")]
    private protected abstract Fin<MaterialFinish> Worn(TState state);

    [Description("The maps it shows, formed again first where a design changed and this machine can")]
    private protected IO<Option<MaterialBake>> Renewed => Prepare().Bind(_ => IO.lift(() => Shown).OnMainThread);

    public IO<RenderMaterial> Physical(RhinoDoc doc, RenderTexture.TextureGeneration textures)
        => from bake in textures is RenderTexture.TextureGeneration.Allow ? Renewed : IO.pure(Option<MaterialBake>.None)
           from finish in IO.lift(() => Binding.Read().Bind(Worn)).OnMainThread
           from material in bake.Match(
               Some: held => held.Physical(doc, finish, Conversions.Present(Name)),
               None: () => Scopes.Acquired(Calls.Of(() => ConvertToPhysicallyBased(textures)?.Material))
                   .Bind(simulation => Scopes.Transfer(Calls.Of(() => RenderMaterial.FromMaterial(simulation, doc)), created =>
                       Contents.Edit(created, DesignMaterial.Remember(finish)).Map(_ => created))).Bracket().OnMainThread)
           select material;

    private protected Fin<Unit> Written(Option<MaterialBake> held, TState state, Material simulation, RenderTexture.TextureGeneration generation)
        => (from bake in held from finish in Worn(state).ToOption() select (Bake: bake, Finish: finish)).Match<Fin<Unit>>(
            Some: row => row.Bake.Written(simulation, DocumentAssoc, row.Finish, generation is not RenderTexture.TextureGeneration.Skip),
            None: () => fun(simulation.ToPhysicallyBased)());

    [Description("Files a model carries along: the images its design names, and the maps it shows, which a model from another machine still holds packed")]
    private protected static Option<Func<RenderContent, TState, IO<Seq<string>>>> Pictures
        => Some<Func<RenderContent, TState, IO<Seq<string>>>>(static (content, _) => Optional(content as TSelf).Map(static held => held.Files).IfNone(IO.pure(Seq<string>())));

    private IO<Seq<string>> Files
        => from document in IO.lift(() => Optional(DocumentAssoc))
           from finish in IO.lift(() => Finish.ToOption())
           from design in finish.Traverse(held => DesignMaterial.Resolve(held.Design, document)).As()
           from unpacked in Shown.Traverse(bake => bake.Unpack(document)).As()
           select (design.ToSeq().Bind(static held => held.Images.Filter(static image => image.Picture.IsNone).Map(static image => image.Path))
               + Shown.ToSeq().Bind(static bake => bake.Pictures.Map(static file => file.To()))).Distinct().Strict();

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

    private static readonly DesignForming s_processor = new();
    private static readonly Atom<Option<(TimeProvider Clock, Option<DesignForming> Forming)>> s_host = Atom(Option<(TimeProvider Clock, Option<DesignForming> Forming)>.None);

    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Atom<Option<(MaterialDesign Design, UnitsNet.Length Width, int Texels)>> _settled = Atom(Option<(MaterialDesign Design, UnitsNet.Length Width, int Texels)>.None);

    [Description("What forms designs on this machine: what a plug-in handed over, else the processor. Where the native library is missing, the refusal to show")]
    public static Fin<DesignForming> Forming
        => s_host.Value.Bind(static host => host.Forming).Match<Fin<DesignForming>>(Some: static forming => forming, None: static () => MaterialLibrary.Default.RunSafe().Map(static _ => s_processor));

    [Description("A preview of designs and other materials on the model, before any edit. A design is drawn at the pixels each view shows where this machine can, and as formed maps elsewhere")]
    public static IO<MaterialPreview> Preview(RhinoDoc doc) => MaterialPreview.Open(doc, Forming.ToOption().Bind(forming => forming.Painter(doc)));

    [Description("Whether it shows maps, formed on this machine or on another")]
    public bool HasMaps => Shown.IsSome;

    [Description("Whether the maps it shows belong to the design as it is now. A machine without the library cannot edit a design either, so there its width alone can differ")]
    public bool IsFormed
        => Binding.Read().ToOption().Exists(finish => Shown.Exists(bake => bake.Width == finish.Formed.Meters.ToDouble()) && (Forming.IsFail || _settled.Value == Some(finish.Formation)));

    public override bool IsFromAnotherVersion => base.IsFromAnotherVersion || Walls.Exists(static wall => wall.IsFromAnotherVersion);

    private Seq<FormedMaterial> Walls => Optional(DocumentOwner).ToSeq().Bind(doc => FormedMaterial.Of(doc, Id)).Strict();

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
        new MaterialFinish(MaterialListing.Current.Materials.Find(static material => material.Role == Some(MaterialRole.Substance))
            .ToFin(Fault.Of(ImagingReason.Missing, MaterialRole.Substance)).Bind(static material => material.Open()).ThrowIfFail())) {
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
            ContentField.Of<MaterialFinish, string>("state", static finish => Conversions.Unset(finish.Design.State),
                static (finish, state) => Conversions.Present(state).Match<Fin<MaterialFinish>>(
                    Some: name => finish.Design.In(name).Map(design => finish with { Design = design }),
                    None: () => finish with { Design = finish.Design.Whole() })),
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
            .Bind(clock => Seq(Mapping, MaterialEditor.Of(MaterialGrouping.Stage).Under<MaterialFinish>(static finish => Some(finish.Design),
                static (finish, design) => finish with { Design = design })).In(clock, ContentDefinition.Selected<MaterialFinish>)(scope))],
        Embedded = Pictures,
    };

    [Description("Every type of material a design needs, for the definition of a plug-in. Designs form on the processor unless something faster is handed over")]
    public static Seq<Registration> Registered(TimeProvider clock, Option<DesignForming> forming = default) => [
        Registration.Content<DesignMaterial>(s_host.SwapIO(_ => Some((clock, forming))).Map(unit)
            >> DocumentEvents.Each(doc => Linked(doc, clock))
            >> Contents.BeforeRender<DesignMaterial>(static material => material.Prepare())
            >> Contents.Changes.Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, change))
                .PerTurn().Within(static changes => toSeq(changes.Distinct().GroupBy(static change => change.Document)).IterM(static alike => RhinoDoc.Live(alike.Key).Map(doc =>
                    Followed(doc, toSeq(alike).Choose(change => change.Content.Bind(id => Optional(doc.RenderMaterials.Find(id) as DesignMaterial))).Strict())).IfNone(unitIO))).Scoped()
            >> RenderEvents.SettingsChanged
                .Choose(static change => Conversions.Present(change.Setting is RenderSetting.GammaLinearWorkflow, change.Document.RuntimeSerialNumber))
                .PerTurn().Within(static rows => rows.Distinct().Choose(RhinoDoc.Live).IterM(Recoded), Delivery.Started).Scoped()),
        Registration.Content<FormedMaterial>(Contents.BeforeRender<FormedMaterial>(static material => material.Prepare())),
    ];

    internal static Atom<long> PicturesChanged(RhinoDoc doc) => doc.RuntimeData.GetValue(typeof(DesignMaterial), static _ => Atom(0L));

    private static IO<Unit> Linked(RhinoDoc doc, TimeProvider clock) {
        return from links in IO.lift(static () => Atom(Seq<(Guid Design, string Path)>()))
               from stamps in IO.lift(static () => Ref(HashMap<string, Option<FileStamp>>()))
               from listed in (Contents.Changes.In(doc).Choose(static change => Conversions.Present(change.Kind is RenderContentKind.Material, unit))
                   + new HostEvent<Unit>(nameof(Linked), static deliver => IO.lift(() => deliver(unit)))).PerTurn().Within(_ =>
                       IO.lift(() => Contents.Listed<DesignMaterial>(doc).Bind(material => material.Finish.ToOption().ToSeq().Bind(finish =>
                           (finish.Design.Images + finish.Design.Whole().Images).Filter(static image => image.Picture.IsNone && image.Path.Length > 0)
                               .Map(image => (Design: material.Id, image.Path)))).Distinct().Strict()).OnMainThread.Bind(rows => links.SwapIO(_ => rows)).Map(unit))
               let poll = (from files in links.ValueIO
                           from times in files.Map(static row => row.Path).Distinct().MapM(Stamped)
                           let next = toHashMap(times)
                           from previous in stamps.Exchange(_ => next)
                           let moved = files.Filter(row => previous.Find(row.Path).Exists(earlier => next.Find(row.Path).Exists(current => earlier != current))).Map(static row => row.Design).Distinct().Strict()
                           from changed in unless(moved.IsEmpty, (from designs in Contents.Rows<DesignMaterial>(doc)
                                                                  from renewed in designs.Filter(material => moved.Exists(id => id == material.Id)).Strict().IterM(static material => material.Renew)
                                                                  from signaled in PicturesChanged(doc).SwapIO(static tick => tick + 1)
                                                                  select unit).OnMainThread).As()
                           select unit) | @catch(RhinoResults.NotCancelled, static error => IO.lift(() => Session.Failed(error, nameof(Linked))))
               let delay = IO.liftAsync(env => Task.Delay(TimeSpan.FromSeconds(1), clock, env.Token).ToUnit())
               from watching in Scopes.Forked((poll >> delay).Repeat())
               select unit;

        IO<(string Path, Option<FileStamp> Stamp)> Stamped(string path)
            => from original in IO.lift(() => FileStamp.At(path)).OffMainThread
               from stamp in original.IsSome ? IO.pure(original) : IO.lift(() => FindAsset(doc, path)).OnMainThread
                   .Bind(resolved => IO.lift(() => FileStamp.At(resolved)).OffMainThread)
               select (path, stamp);
    }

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
        => Opened(finish.Design) || finish.Reading.Shaders.Filter(_ => finish.Reading.Previous.ForAll(static previous => Opened(previous).IsNone));

    private static Option<string> Opened(MaterialDesign design)
        => design.Library.ToOption().Map(static library => library.ShaderLibraries).Filter(static files => !files.IsEmpty).Map(static files => JsonSerializer.Serialize<IEnumerable<string>>(files));

    private static Fin<MaterialFinish> Reconstructed(MaterialFinish finish, string text) {
        (Option<MaterialDesign> previous, Option<string> sources, Option<string> origin) = finish.Reading;
        return sources.Filter(_ => previous.IsNone).Match(
                Some: shaders => Reopened(shaders).BindFail(refusal => Read(finish.Design).MapFail(_ => refusal)),
                None: () => Read(previous.IfNone(finish.Design)))
            .Map(design => new MaterialFinish(design) { Reading = (None, sources, None) });

        Fin<MaterialDesign> Reopened(string shaders)
            => from forming in Forming
               from paths in RhinoJson.Decoded<string[]>(nameof(MaterialLibrary.ShaderLibraries), shaders)
               from design in Session.Run(Scopes.Transfer(forming.Open(toSeq(paths)), library => IO.lift(() => library.Design(text, origin))))
               select design;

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

    private static string FieldName(string key) => $"MaterialFinish-{key}";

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

    public override IO<Unit> Prepare() => IO.lift(() => Binding.Read().Map(finish => new Request(finish, this, preview: false))).OnMainThread.Bind(Followed);

    public override Seq<IO<Material>> Simulated(RhinoDoc doc, MaterialAppearance stated)
        => stated is MaterialFinish finish && (Forming.IsFail || (Shown.IsSome && Binding.Read().ToOption().Exists(held => held.Formation == finish.Formation)))
            ? [Renewed.Bind(held => use(static () => new Material())
                .Bind(made => IO.lift(() => held.Traverse(bake => bake.Written(made, doc, finish)).As().Map(_ => made))).OnMainThread)]
            : stated.Simulated(doc);

    [Description("The maps of the design as it is now. Those it shows answer while they belong to it, whichever machine and version of the library formed them, and where no others can be formed")]
    internal IO<MaterialBake> Baked => Renewed.Bind(static held => IO.lift(held.ToFin(Fault.Of(RhinoReason.Unavailable, nameof(FinishMaps)))));

    [Description("Properties of one repeat as it was last formed, on this machine or on another, at the width it was formed for. All where none is named. What Rhino has no slot for is missing")]
    public IO<MaterialMaps> Maps(params Seq<MaterialProperty> properties)
        => from bake in IO.lift(() => Shown.ToFin(Fault.Of(RhinoReason.Missing, nameof(HasMaps)))).OnMainThread
           from unpacked in bake.Unpack(Optional(DocumentAssoc))
           from maps in bake.Maps(properties)
           select maps;

    [Description("Forms the maps again by the version of the library in hand, and those of every object formed from this design as soon as an ObjectForming follows the model. They are seen as they were until then")]
    public IO<Unit> Renew
        => from forming in IO.lift(static () => Forming)
           from superseded in _requested.SwapIO(static _ => None)
           from left in IO.lift(() => Walls).OnMainThread.Bind(static walls => walls.IterM(static wall => wall.Outdated))
           from own in Outdated
           from asked in _settled.SwapIO(static _ => None)
           from followed in IO.lift(Binding.Read).OnMainThread.Bind(Follow)
           select followed;

    // --- [SIMULATION]

    protected override IO<Unit> Simulated(MaterialFinish state, Material simulation, RenderTexture.TextureGeneration generation) {
        bool cold = generation is RenderTexture.TextureGeneration.Allow && _settled.Value != Some(state.Formation);
        bool waits = cold && Forming.IsSucc && !RhinoApp.IsOnMainThread;
        Option<RhinoDoc> document = Optional(DocumentAssoc);
        return (waits
                ? Shown.Traverse(bake => bake.Unpack(document)).As().Bind(_ => MaterialBake.Of(state, document, (maps, extent) => Standing(state, maps, extent))).Map(static bake => Some(bake))
                    | @catch(RhinoResults.NotCancelled, error => IO.lift(() => Session.Failed(error, Name).Return(Shown)))
                : IO.lift(() => Shown))
            .Bind(held => IO.lift(() => Written(held, state, simulation, generation)))
            >> when(cold && !waits, Follow(state)).As();
    }

    protected override void OnMakeCopy(ref RenderContent newContent) {
        base.OnMakeCopy(ref newContent);
        _ = Optional(newContent as DesignMaterial).Iter(copy => {
            Binding.CopyContextTo(copy.Binding);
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
           from formed in Forming.IsFail ? IO.pure(value: true) : Formed(request, document, gamma).Map(static _ => true)
               | @catch(error => held.IsSome && RhinoResults.NotCancelled(error), error => IO.lift(() => Session.Failed(error, Name).Return(anything: false)))
           from settled in when(IO.lift(() => formed && Current(request)), _settled.SwapIO(_ => Some(request.Finish.Formation)).Map(unit)).As()
           select unit;

    private IO<Unit> Formed(Request request, Option<RhinoDoc> document, float gamma)
        => from maps in request.Finish.Source(document)
           from stages in IO.lift(MaterialBake.Stages(request.Finish).Traverse(static side => PixelExtent.Validated(side, side)).As())
           let asked = request.Preview && Standing(request.Finish, maps, stages[^1]).IsNone ? stages : [stages[^1]]
           from formed in asked.IterM(extent => when(IO.lift(() => Current(request) && !(request.Preview && _settled.Value == Some(request.Finish.Formation))),
               Standing(request.Finish, maps, extent).Match(Some: bake => bake.Coded(gamma), None: () => MaterialBake.Of(maps, request.Finish, extent, gamma)).Bind(bake => Live(request).Bind(_ => Kept(bake)).OnMainThread)).As())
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

    protected override void Dispose(bool disposing) {
        _ = _requested.Swap(static _ => None);
        base.Dispose(disposing);
    }

    // --- [PARAMETERS]

    private Option<(MaterialFinish Finish, Seq<double> Lanes)> Control(string name)
        => Fields.ContainsField(name) ? None
            : from finish in Binding.Read().ToOption()
              from held in finish.Design.Located(name)
              from lanes in held.Step.Lanes(held.Path)
              select (finish, lanes);

    public override object? GetParameter(string parameterName)
        => parameterName switch {
            Ready => Forming.IsSucc && _settled.Value.Exists(settled => Binding.Read().ToOption().Exists(finish => finish.Formation == settled)),
            _ => Control(parameterName).Bind(held => Read(held.Finish.Design, parameterName, held.Lanes)).IfNone(() => base.GetParameter(parameterName)),
        };

    public override bool SetParameter(string parameterName, object value)
        => Control(parameterName).Match(
            Some: held => Edited(held.Finish.Design, parameterName, value is Variant variant ? variant.AsObject() : value)
                .Match(Succ: next => base.SetParameter(Design, next.To())
                    && Binding.Retain(held.Finish with { Design = next }).Return(anything: true), Fail: static _ => false),
            None: () => base.SetParameter(parameterName, value));

    private static Option<object> Read(MaterialDesign design, string place, Seq<double> lanes)
        => design.Field(place).Bind(field => field switch {
            Field<MaterialDesign, Driven<Unicolour>> color => color.Member.Read(design).Map<object>(static held => RhinoTheme.ToColor4f(held.Value)),
            Field<MaterialDesign, Driven<MaterialCase>> choice => choice.Member.Read(design).Map<object>(static held => held.Value.Name),
            _ => None,
        }) || lanes switch {
            [var number] => Some<object>(number),
            [var x, var y] => Some<object>(new Vector2d(x, y)),
            [var x, var y, var z] => Some<object>(new Vector3d(x, y, z)),
            [var x, var y, var z, var w] => Some<object>(new Point4d(x, y, z, w)),
            _ => None,
        };

    private static Fin<MaterialDesign> Edited(MaterialDesign design, string place, object? value) {
        return value switch {
            string name => design.Edit(MaterialEdit.Set(place, name)),
            Color shown => Colored(new Color4f(shown)),
            Color4f shown => Colored(shown),
            Vector2d vector => Numbered(vector.X, vector.Y),
            Vector3d vector => Numbered(vector.X, vector.Y, vector.Z),
            Point4d point => Numbered(point.X, point.Y, point.Z, point.W),
            int or float or double => Numbered(Convert.ToDouble(value, CultureInfo.InvariantCulture)),
            _ => Fault.Of(RhinoReason.Mismatched, place),
        };

        Fin<MaterialDesign> Numbered(params Seq<double> lanes) => design.Edit(MaterialEdit.Set(place, lanes));

        Fin<MaterialDesign> Colored(Color4f shown)
            => from color in design.Field(place).Bind(static field => Optional(field as Field<MaterialDesign, Driven<Unicolour>>)).ToFin(Fault.Of(RhinoReason.Mismatched, place))
               from held in color.Member.Read(design).ToFin(Fault.Of(RhinoReason.Missing, place))
               from next in color.Member.Written(design, held with { Value = RhinoTheme.ToUnicolour(shown) })
               select next;
    }
}
