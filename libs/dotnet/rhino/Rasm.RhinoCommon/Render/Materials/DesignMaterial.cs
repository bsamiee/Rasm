using System.Collections.Generic;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Nodes;
using Rasm.Imaging;
using Rasm.Imaging.Materials;
using Rasm.Metal.Materials;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Guid("5f0b9c52-7a0e-4a36-9d0c-3f6d1b8a24e7")]
public sealed class DesignMaterial : DefinedMaterial<DesignMaterial, MaterialFinish>, IDefined<ContentDefinition<MaterialFinish>>, IAppearanceContent {
    private const string Design = "design";

    private sealed class Request(MaterialFinish finish, DesignMaterial content, bool preview) {
        public MaterialFinish Finish { get; } = finish;
        public Option<uint> Document { get; } = Conversions.Serial(content.DocumentAssoc);
        public Option<Guid> Owner { get; } = Optional(content.DocumentOwner).Map(_ => content.Id);
        public bool Preview { get; } = preview;
    }

    private sealed record Frame(MaterialFinish Finish, MaterialDetail Detail, MaterialBake Bake);

    private static readonly Atom<Option<TimeProvider>> s_clock = Atom(Option<TimeProvider>.None);

    private readonly Atom<Option<Request>> _requested = Atom(Option<Request>.None);
    private readonly Atom<Option<Frame>> _shown = Atom(Option<Frame>.None);
    private volatile bool _disposed;

    public DesignMaterial() => DefaultPreviewGeometryType = PreviewGeometryType.Plane;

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
        }) { Name = "Texture coordinates and height" };

    public static ContentDefinition<MaterialFinish> Definition { get; } = new(
        "Procedural", "A surface built and weathered at physical scale",
        new IconResource.Embedded(typeof(DesignMaterial).Assembly, "material.svg"),
        new MaterialFinish(toSeq(MaterialListing.Current.Stages).Find(static stage => stage.Role is material_role.substance && !stage.Presets.IsEmpty)
            .ToFin(Fault.Of(ImagingReason.Missing, material_role.substance)).Bind(static stage => MaterialDesign.From(stage, stage.Presets[0])).ThrowIfFail())) {
        Context = Some<Func<MaterialFinish, MaterialFinish, MaterialFinish>>(static (held, finish) =>
            held.Reading.Previous.Exists(previous => ReferenceEquals(previous, finish.Design)) ? held
                : held with { Reading = (Some(finish.Design), Sources(finish.Design), None) }),
        Fields = [
            ContentField.Of<MaterialFinish, string>("shaders", static finish => Conversions.Unset(Sources(finish.Design)),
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
        ],
        Form = [static scope => IO.lift(static () => s_clock.Value.ToFin(Fault.Of(RhinoReason.Missing, typeof(TimeProvider))))
            .Bind(clock => Seq(Mapping, MaterialForm.Steps.Under<MaterialFinish>(static finish => Some(finish.Design),
                static (finish, design) => finish with { Design = design })).In(clock, ContentDefinition.Selected<MaterialFinish>)(scope))],
        Embedded = Some<Func<RenderContent, MaterialFinish, IO<Seq<string>>>>(static (content, finish) =>
            Optional(content.DocumentAssoc).Match(
                Some: doc => Resolve(finish.Design, doc),
                None: () => IO.pure(finish.Design)).Map(static design => design.ImageBindings.Map(static image => image.Path).Distinct().Strict())),
    };

    public static Registration Registered(TimeProvider clock) {
        HostEvent<(uint Document, Guid Content)> changes = ContentEvent.Family.Of<ContentEvent.Added>().Choose(static change => Owner(change.Content))
            + ContentEvent.Family.Of<ContentEvent.Replaced>().Choose(static change => Owner(change.Content))
            + ContentEvent.Family.Of<ContentEvent.Changed>().Choose(static change => Owner(change.Content));
        return Registrations.Content<DesignMaterial>(s_clock.SwapIO(_ => Some(clock)).Map(unit)
            >> Contents.BeforeRender<DesignMaterial>(static material => material.Prepare())
            >> changes.PerTurn().Within(static rows => rows.Distinct().IterM(static row =>
                Optional(RhinoDoc.FromRuntimeSerialNumber(row.Document)).Filter(static doc => !doc.IsClosing)
                    .Bind(doc => Optional(FromId(doc, row.Content) as DesignMaterial))
                    .Filter(static material => material.UseCount() > 0)
                    .Match(Some: static material => IO.lift(material.Binding.Read).Bind(material.Follow), None: static () => unitIO))).Scoped());

        static Option<(uint Document, Guid Content)> Owner(RenderContent content)
            => content is DesignMaterial { DocumentOwner: { } owner } material ? Some((owner.RuntimeSerialNumber, material.Id)) : None;
    }

    // --- [DESIGNS]

    private static Option<string> Sources(MaterialDesign design)
        => design.Library.ToOption().Filter(static library => !library.ShaderLibraries.IsEmpty)
            .Map(static library => JsonSerializer.Serialize<IEnumerable<string>>(library.ShaderLibraries));

    private static Fin<MaterialFinish> Reconstructed(MaterialFinish finish, string text) {
        (Option<MaterialDesign> previous, Option<string> sources, Option<string> origin) = finish.Reading;
        return previous.Match(Some: Read, None: () => sources.Match(Some: Reopen, None: () => Read(finish.Design)))
            .Map(static design => new MaterialFinish(design));

        Fin<MaterialDesign> Reopen(string shaders)
            => from paths in DictionaryCodec.Decoded(nameof(MaterialLibrary.ShaderLibraries), () => JsonSerializer.Deserialize<string[]>(shaders))
               from standard in finish.Design.Library
               from design in Session.Run(Scopes.Transfer(MaterialLibrary.Open(standard.Device, shaderLibraries: toSeq(paths)), Parse))
               select design;

        IO<MaterialDesign> Parse(MaterialLibrary library) => IO.lift(() => library.Design(text, origin));

        Fin<MaterialDesign> Read(MaterialDesign design)
            => string.Equals(design.To(), text, StringComparison.Ordinal) && design.Origin == origin ? design
                : design.Library.Match(Succ: library => library.Design(text, origin),
                    Fail: _ => MaterialDesign.From(text).Map(read => origin.Map(read.At).IfNone(read)));
    }

    public static string FindAsset(RhinoDoc doc, string original)
        => Conversions.Present(Utilities.FindFile(doc, original, unpackFromBitmapTableIfNecessary: true)).IfNone(original);

    public static IO<MaterialDesign> Resolve(MaterialDesign design, RhinoDoc doc)
        => IO.lift(() => design.ImageBindings.Map(static image => image.Path).Distinct().Filter(static path => !File.Exists(path)).Strict())
            .Bind(missing => missing switch {
                [] => IO.pure(design),
                _ => IO.lift(() => {
                    FrozenDictionary<string, string> assets = missing.ToFrozenDictionary(identity, path => FindAsset(doc, path), StringComparer.Ordinal);
                    return design.Relocated(design.Origin.IfNone(() => Path.GetDirectoryName(missing[0]) ?? Directory.GetCurrentDirectory()),
                        path => assets.GetValueOrDefault(path, path));
                }).OnMainThread,
            });

    private static string FieldName(string key) => $"{nameof(MaterialFinish)}-{key}";

    internal static Fin<Option<MaterialFinish>> Original(RenderContent content)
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

    internal static Step<RenderContent> Forget => Step.Write<RenderContent>(content =>
        IO.lift(() => Definition.Fields.Iter(row => content.Fields.RemoveField(FieldName(row.Key)))));

    public IO<MaterialAppearance> Appearance => IO.lift(Binding.Read).Map<MaterialAppearance>(static finish => finish).OnMainThread;

    public Option<int> MappingChannel => Binding.Read().Map(static finish => finish.MappingChannel).ToOption();

    public IO<Unit> Prepare() => Baked().Map(static _ => unit);

    public IO<RenderMaterial> Physical(RhinoDoc doc, RenderTexture.TextureGeneration textures)
        => from bake in textures is RenderTexture.TextureGeneration.Allow ? Baked().Map(static held => Some(held)) : IO.pure(Option<MaterialBake>.None)
           from finish in IO.lift(Binding.Read).OnMainThread
           from material in bake.Match(
               Some: held => held.Physical(doc, finish, Conversions.Present(Name)),
               None: () => Scopes.Acquired(Calls.Of(() => ConvertToPhysicallyBased(textures)?.Material))
                   .Bind(simulation => Scopes.Transfer(Calls.Of(() => RenderMaterial.FromMaterial(simulation, doc)), created =>
                       Contents.Edit(created, Remember(finish)).Map(_ => created))).Bracket().OnMainThread)
           select material;

    public IO<MaterialBake> Baked()
        => IO.lift(() => Binding.Read().Map(finish => new Request(finish, this, preview: false))).OnMainThread
            .Bind(request => Resolved(request).Bind(static finish => MaterialBake.Of(finish, MaterialDetail.Resting))
                .Bind(bake => Shown(request, bake, MaterialDetail.Resting).Map(_ => bake)));

    // --- [SIMULATION]

    protected override uint Revision => _shown.Value.Map(static frame => frame.Bake.Revision).IfNone(0u);

    protected override IO<Unit> Simulated(MaterialFinish state, Material simulation, RenderTexture.TextureGeneration generation) {
        Option<Frame> shown = _shown.Value.Filter(frame => frame.Finish.Formation == state.Formation);
        bool cold = generation is RenderTexture.TextureGeneration.Allow && !shown.Exists(static frame => frame.Detail == MaterialDetail.Resting);
        return cold && !RhinoApp.IsOnMainThread
            ? MaterialBake.Of(state, MaterialDetail.Resting, Optional(DocumentAssoc)).Map(bake => bake.Written(simulation, DocumentAssoc, state))
            : shown.Match(
                Some: frame => IO.lift(() => frame.Bake.Written(simulation, DocumentAssoc, state, generation is not RenderTexture.TextureGeneration.Skip)),
                None: () => IO.lift(simulation.ToPhysicallyBased))
                >> when(cold, Follow(state)).As();
    }

    protected override void OnMakeCopy(ref RenderContent newContent) {
        base.OnMakeCopy(ref newContent);
        _ = Optional(newContent as DesignMaterial).Iter(copy => {
            _ = copy.Binding.Context.Swap(_ => Binding.Context.Value);
            _ = copy._shown.Swap(_ => _shown.Value);
        });
    }

    private IO<Unit> Follow(MaterialFinish finish)
        => IO.lift(() => {
            Request request = new(finish, this, preview: true);
            Option<Request> active = _requested.Swap(previous => previous.Filter(held => held.Finish.Formation == finish.Formation)
                || Conversions.Present(!_shown.Value.Exists(frame => frame.Detail == MaterialDetail.Resting && frame.Finish.Formation == finish.Formation), request));
            return active.Filter(held => ReferenceEquals(held, request))
                .Iter(held => ignore(Session.StartAsync(Followed(held).Ensuring(Completed(held)))));
        }).OnMainThread;

    private IO<MaterialFinish> Resolved(Request request)
        => Live(request).Bind(document => document.Match(
            Some: doc => Resolve(request.Finish.Design, doc).Map(design => request.Finish with { Design = design }),
            None: () => IO.pure(request.Finish))).OnMainThread;

    private IO<Unit> Followed(Request request)
        => Resolved(request).Bind(finish => MaterialBake.InBackground(MaterialBake.Read(finish).Bind(source =>
            Seq(MaterialDetail.Moving, MaterialDetail.Resting).IterM(detail =>
                when(IO.lift(() => Current(request)), source.Bake(detail).Bind(bake => Shown(request, bake, detail))).As()))));

    private IO<Unit> Completed(Request request)
        => _requested.SwapIO(active => active.Filter(held => !ReferenceEquals(held, request))).Map(unit);

    private bool Current(Request request) => !_disposed && (!request.Preview || _requested.Value.Exists(held => ReferenceEquals(held, request)));

    private IO<Option<RhinoDoc>> Live(Request request)
        => (from document in IO.lift(() => request.Document.Bind(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Filter(static doc => !doc.IsClosing))
            let live = Current(request) && document.IsSome == request.Document.IsSome
                && request.Owner.ForAll(id => document.Exists(doc => ReferenceEquals(FromId(doc, id), this)))
            from finish in live switch {
                true => IO.lift(Binding.Read),
                false => IO.fail<MaterialFinish>(Errors.Cancelled),
            }
            from current in unless(finish.Formation == request.Finish.Formation, IO.fail<Unit>(Errors.Cancelled)).As()
            select document).OnMainThread;

    private IO<Unit> Shown(Request request, MaterialBake bake, MaterialDetail detail)
        => Live(request).Bind(document => unless(_shown.Value.Exists(frame => frame.Finish.Formation == request.Finish.Formation
                && (frame.Bake.Revision == bake.Revision || (frame.Detail == MaterialDetail.Resting && detail == MaterialDetail.Moving))),
            _shown.SwapIO(_ => Some(new Frame(request.Finish, detail, bake))).Map(unit)
            >> Contents.Refresh(this)
            >> IO.lift(() => document.Iter(static doc => doc.Views.Redraw(deferred: true)))).As()).OnMainThread;

    protected override void Dispose(bool disposing) {
        _disposed = true;
        _ = _requested.Swap(static _ => None);
        base.Dispose(disposing);
    }

    // --- [PARAMETERS]

    private Option<(MaterialFinish Finish, MaterialStep Step, MaterialParameter Parameter)> Control(string name)
        => Fields.ContainsField(name) ? None
            : from finish in Binding.Read().ToOption()
              from held in finish.Design.Control(name)
              select (finish, held.Step, held.Parameter);

    public override object? GetParameter(string parameterName)
        => (from held in Control(parameterName)
            from lanes in held.Step.Lanes(held.Parameter)
            from shown in Read(held.Parameter, lanes)
            select shown).IfNone(() => base.GetParameter(parameterName));

    public override bool SetParameter(string parameterName, object value)
        => Control(parameterName).Match(
            Some: held => Encode(held.Parameter, value switch { Variant variant => variant.AsObject(), _ => value })
                .Bind(node => held.Finish.Design.Edit(parameterName, node))
                .Match(Succ: next => base.SetParameter(Design, next.To())
                    && Binding.Retain(held.Finish with { Design = next }).Return(anything: true), Fail: static _ => false),
            None: () => base.SetParameter(parameterName, value));

    private static Option<object> Read(MaterialParameter parameter, Arr<double> lanes)
        => (parameter, lanes) switch {
            ( { Color: true }, { Count: 3 or 4 }) => ValueKind.Unicolour.Read(MaterialParameter.ReadColor(lanes)),
            ( { Cases.IsEmpty: false }, _) => parameter.Choice(lanes[0]).Map<object>(static name => name),
            (_, { Count: 1 }) => lanes[0],
            (_, { Count: 2 }) => new Vector2d(lanes[0], lanes[1]),
            (_, { Count: 3 }) => new Vector3d(lanes[0], lanes[1], lanes[2]),
            (_, { Count: 4 }) => new Point4d(lanes[0], lanes[1], lanes[2], lanes[3]),
            _ => None,
        };

    private static Fin<JsonNode> Encode(MaterialParameter parameter, object? value)
        => value switch {
            string name => parameter.Encode(name),
            _ => Lanes(parameter, value).Bind(parameter.Encode),
        };

    private static Fin<Arr<double>> Lanes(MaterialParameter parameter, object? value)
        => value switch {
            Color color when parameter.Color => parameter.ColorLanes(ValueKind.Unicolour.Made(new Color4f(color))),
            Color4f color when parameter.Color => parameter.ColorLanes(ValueKind.Unicolour.Made(color)),
            Vector2d vector => Array(vector.X, vector.Y),
            Vector3d vector => Array(vector.X, vector.Y, vector.Z),
            Point4d point => Array(point.X, point.Y, point.Z, point.W),
            int number => Array((double)number),
            float number => Array((double)number),
            _ => Conversions.Cast<double>(value, parameter.Path).Map(static number => Array(number)),
        };
}
