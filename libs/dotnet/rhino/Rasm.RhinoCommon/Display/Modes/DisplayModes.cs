using System.ComponentModel;
using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DisplayModeInfo(Guid Id, string Name, string EnglishName) {
    public bool InMenu { get; init; }
    public bool IsTechnical { get; init; }
    public bool AllowObjectAssignment { get; init; }
    public bool SupportsShading { get; init; }
    public bool HostsRenderer { get; init; }
}

[Description("A display mode of a plug-in's own: a mode it starts from, and what is different in it. Its identity keeps it one mode under another name")]
public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<Guid> Identity { get; init; }

    [Description("Starts from the base as it stands in Rhino now, with what a person changed in it, and not from what Rhino ships")]
    public bool AsRegistered { get; init; }

    [Description("Names, or identities as text, of modes an earlier version had. Views, objects and models that still use one get this mode")]
    public Seq<string> Replaces { get; init; }

    public bool InMenu { get; init; } = true;
    public Option<bool> AllowObjectAssignment { get; init; }
    public Option<bool> SupportsShadeCommand { get; init; }
    public ViewportStyle Style { get; init; } = new();

    [Description("Values of Rhino's display mode file that no field of the style stands for")]
    public HashMap<ModeKey, string> Rows { get; init; }

    public Seq<Step<DisplayModeDescription>> Steps { get; init; }
    public Option<PipelineDefinition> Pipeline { get; init; }

    internal Fin<ModePatch> Overrides(HashMap<ModeKey, ModeValue> styled, ModeTable current, Option<FolderPath> package) {
        HashMap<ModeKey, ModeValue> offered = toHashMap(Seq(
            AllowObjectAssignment.Map(static on => (ModeKey.AllowObjectAssignment, (ModeValue)on)),
            SupportsShadeCommand.Map(static on => (ModeKey.SupportsShadeCommand, (ModeValue)on))).Somes());
        return from appearance in ModePatch.Of(ModeValue.Overlaid(ModeValue.Overlaid(styled, offered), ModeValue.Stated(Rows)), current, package)
               from pipeline in ModePatch.Of(toHashMap(Pipeline.Map(static held => (ModeKey.PipelineId, (ModeValue)held.Id)).ToSeq()))
               select appearance.WithoutRegistration.With(pipeline);
    }

    internal HashMap<ModeKey, ModeValue> Registration
        => HashMap<ModeKey, ModeValue>((ModeKey.Name, Name), (ModeKey.AddToMenu, InMenu));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {
    private static readonly AsyncSemaphore s_registry = new(1);

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    // --- [LISTING]

    public static Guid Id(Guid owner, DisplayModeDefinition mode)
        => Uuid.NewNameBased(owner, mode.Identity.Map(static identity => identity.ToString("D")).IfNone(mode.Name));

    public static IO<Guid> Concept => ModeStore.Concept;

    public static IO<Seq<DisplayModeInfo>> Catalog
        => (from modes in Scopes.Acquired(Calls.Many(DisplayModeDescription.GetDisplayModes))
            from listed in IO.lift(() => modes.Map(static mode => new DisplayModeInfo(mode.Id, mode.LocalName, mode.EnglishName) {
                InMenu = mode.InMenu,
                IsTechnical = mode.IsTechnical,
                AllowObjectAssignment = mode.AllowObjectAssignment,
                SupportsShading = mode.SupportsShading,
                HostsRenderer = HostsRenderer(mode),
            }).Strict())
            select listed).Bracket().OnMainThread;

    internal static bool HostsRenderer(DisplayModeDescription mode)
        => mode.DisplayAttributes.RealtimeDisplayId != Guid.Empty || mode.Id == DisplayModeDescription.RaytracedId;

    // --- [REGISTRATION]

    internal static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    [Description("Keeps the modes of the running plug-in registered as declared, now and after each signal. A next version leaves what a person changed, and a mode no longer declared goes once nobody changed it")]
    public static IO<Unit> Declared(IO<Seq<DisplayModeDefinition>> modes, params Seq<HostEvent<Unit>> refreshed)
        => ModeRegistry.Current.Bind(registry => registry.Declare(modes, refreshed)).OnMainThread;

    [Description("Registers one mode for a plug-in, or brings it to this version and leaves what a person changed in it")]
    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode) => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Ensure(mode)));

    public static IO<Seq<DisplayModeInfo>> Ensured(Guid owner) => ModeRegistry.For(owner).Bind(static registry => registry.Ensured).OnMainThread;

    public static IO<Unit> Remove(Guid owner, Guid id)
        => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Remove(id)));

    // --- [READS]

    [Description("Everything a mode looks like, as it stands in Rhino now or as Rhino ships it")]
    public static IO<ViewportStyle> Style(Guid mode, bool shipped = false) => ModeStore.With(mode, shipped, ViewportStyle.Read);

    public static IO<HashMap<ModeKey, string>> Rows(Guid mode, bool shipped = false) => ModeStore.With(mode, shipped, ModeStore.Rows).Map(static table => table.Rows);

    public static IO<DisplayModeDefinition> Definition(Guid mode)
        => With(mode, static draft => from rows in ModeStore.Rows(draft) from style in ModeStore.Style(draft) select (Rows: rows, Style: style))
            .Bind(read => ModeStore.Defined(mode, read.Rows, read.Style)).OnMainThread;

    public static IO<DisplayModeDefinition> Definition(FilePath file)
        => (from read in IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())))
            from id in IO.lift(read.Mode.ToFin(Fault.Of(RhinoReason.Unreadable, file)))
            from definition in ModeStore.Defined(id, read.Rows, None)
            select definition).OnMainThread;

    // --- [EDITS]

    [Description("Changes modes that exist. What the style leaves out stays, and only what differs is written")]
    public static IO<Unit> Edit(Seq<Guid> modes, ViewportStyle style, HashMap<ModeKey, string> rows = default, Seq<Step<DisplayModeDescription>> steps = default)
        => Serialized(Commit(modes.Distinct().Map(id => ModeStore.Edit(id, style, rows, steps)))).Map(static _ => unit);

    internal static IO<Seq<Guid>> Commit(Seq<IO<Option<Guid>>> edits, Option<IO<Seq<Guid>>> retire = default)
        => from outcomes in edits.MapM(static edit => edit.Try().runFin.As())
           let changed = outcomes.Choose(static result => result.IfFail(Option<Guid>.None)).Strict()
           from completed in IO.lift(outcomes.Traverse(identity).As())
               .Bind(_ => retire.IfNone(IO.pure(Seq<Guid>())))
               .Ensuring(removed => Published(changed, removed.IfFail(Seq<Guid>())))
           select changed;

    internal static IO<Unit> Published(Seq<Guid> imported, Seq<Guid> retired = default)
        => when(!imported.IsEmpty || !retired.IsEmpty, IO.lift(() => {
            DisplayModeDescription.SaveDisplayModes();
            Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw());
            Raise(Native.Available ? retired : imported + retired);
        })).As().OnMainThread;

    public static IO<Unit> Restore(Guid mode) => Serialized(ModeStore.Restore(mode).Bind(static changed => Published(changed.ToSeq())));

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body) => use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

    [Description("Opens a mode as it would look, with nothing registered. For an owner it keeps what a person changed in the mode that plug-in has registered")]
    public static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body, Option<Guid> owner = default)
        => owner.Match(
            Some: id => ModeRegistry.For(id).Bind(registry => registry.Preview(mode, body)),
            None: () => ModeStore.Preview(mode, body)).OnMainThread;

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from added in Scopes.Acquired(ModeStore.Temporary(mode), ModeStore.Delete)
            from used in body(added)
            select used).Bracket();

    // --- [VIEWPORTS]

    [Description("The mode of a viewport, to read, write, follow or hold. Writing one makes the display pipelines anew where Rhino would draw on with old ones: before and after a mode with technical lines, Concept, or a mode built on that")]
    public static Preference<Guid> Of(RhinoDoc doc, ViewportTarget target)
        => Viewports.Member(doc, target, static viewport => use(Calls.Of(() => viewport.DisplayMode)).Map(static mode => mode.Id).Bracket(), Select);

    internal static IO<Unit> Select(RhinoViewport viewport, Guid id)
        => from held in IO.lift(() => Viewports.Mode(viewport).Filter(mode => mode != id))
           from shown in With(id, mode => IO.lift(() => {
               viewport.DisplayMode = mode;
               return Fault.Unless(Viewports.Mode(viewport) == Some(id), RhinoReason.Declined, (viewport.Id, Mode: id));
           }))
           from stale in Native.Available ? held.ToSeq().Bind(prior => Seq(prior, id)).MapM(KeepsPipeline) : IO.pure(Seq<bool>())
           from renewed in when(stale.Exists(identity), IO.lift(() => Optional(viewport.ParentView?.Document).Traverse(static doc =>
               Native.Value<Unit>(doc.RuntimeSerialNumber, _ => HostNative.rhino_display_pipelines_reset(doc.RuntimeSerialNumber))).As().Map(static _ => unit))).As().OnMainThread
           select renewed;

    private static IO<bool> KeepsPipeline(Guid mode)
        => With(mode, static held => IO.lift(() => held.IsTechnical)).Bind(technical => technical ? IO.pure(value: true)
            : (from concept in Concept
               from table in ModeStore.Existing(mode)
               select mode == concept || table.Bind(static rows => rows.Id(ModeKey.DerivedFrom)) == Some(concept))
                | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unsupported), static _ => IO.pure(value: false)));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => ModeStore.Export(description, file));

    // --- [SIGNALS]

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + HostEvent.Of<DisplayModeChangedEventArgs>(
            static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler)
            .Choose(static args => Conversions.Present(!Viewports.Switched(args), args.ChangedDisplayModeId));

    internal static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [STEPS]

    [Description("Lights of any kind for a mode's own rig. Those fixed to the camera that shine one way need no step, as ViewportStyle states them")]
    public static Step<DisplayModeDescription> LightRig(Seq<Light> lights)
        => Step.Write<DisplayModeDescription>(draft => lights.Map((light, index) => Conversions.Present(light.Id).IsSome
                ? IO.pure(light)
                : Scopes.Acquired(Calls.Copied(light, copy => copy.Id = ModeStore.LightId(index))))
            .MapM(identity).Bind(rig => IO.lift(() => ModeStore.Write(draft, lights: rig))).Bracket());

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => Calls.Each(Seq(
            front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As().Map(unit),
            back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As().Map(unit))).Map(unit));

    private static IO<Unit> Copied(DisplayAttributeMaterial slot, Material material)
        => IO.lift(() => {
            (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting);
        }) >> Textures(slot, material.GetTextures);

    private static IO<Unit> Textures(DisplayAttributeMaterial slot, Func<Texture[]> read)
        => (from textures in Scopes.Acquired(Calls.Many(read, minimum: 0))
            from unique in IO.lift(Conversions.Unique(textures, static texture => texture.TextureType))
            let types = toHashSet(unique.Map(static texture => texture.TextureType))
            from existing in Scopes.Acquired(Calls.Many(slot.GetTextures, minimum: 0))
            let removed = existing.Map(static texture => texture.TextureType).Distinct().Filter(type => !types.Contains(type)).Strict()
            from cleared in IO.lift(() => Calls.Each(removed, (type, index) => Fault.Unless(slot.RemoveTexture(type), RhinoReason.Declined, type, index)))
            from assigned in IO.lift(() => Calls.Each(unique, (texture, index) => Fault.Unless(
                slot.SetTexture(texture, texture.TextureType), RhinoReason.Declined, texture.TextureType, index)))
            select unit).Bracket();
}
