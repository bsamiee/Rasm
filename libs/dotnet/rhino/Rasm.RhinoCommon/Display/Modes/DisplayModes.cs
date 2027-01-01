using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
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

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<Guid> Identity { get; init; }
    public bool AsRegistered { get; init; }
    public Seq<string> Replaces { get; init; }

    public bool InMenu { get; init; } = true;
    public Option<bool> AllowObjectAssignment { get; init; }
    public Option<bool> SupportsShadeCommand { get; init; }
    public ViewportStyle Style { get; init; } = new();

    public HashMap<ModeKey, string> Rows { get; init; }
    public Seq<Step<DisplayModeDescription>> Steps { get; init; }
    public Option<PipelineDefinition> Pipeline { get; init; }

    internal HashMap<ModeKey, ModeValue> Registration
        => HashMap<ModeKey, ModeValue>((ModeKey.Name, Name), (ModeKey.AddToMenu, InMenu));

    internal Fin<ModePatch> Overrides(HashMap<ModeKey, ModeValue> styled, ModeTable current, Option<FolderPath> package)
        => ModePatch.Of(styled.AddOrUpdateRange(Seq(
                AllowObjectAssignment.Map(static on => (ModeKey.AllowObjectAssignment, (ModeValue)on)),
                SupportsShadeCommand.Map(static on => (ModeKey.SupportsShadeCommand, (ModeValue)on))).Somes())
            .AddOrUpdateRange(ModeValue.Stated(Rows).AsIterable())
            .Filter(static (key, _) => !key.IsRegistration)
            .AddOrUpdateRange(Pipeline.Map(static held => (ModeKey.PipelineId, (ModeValue)held.Id)).ToSeq()), current, package);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {
    private static readonly AsyncSemaphore s_registry = new(1);
    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + HostEvent.Of<DisplayModeChangedEventArgs>(
            static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler)
            .Choose(static args => Conversions.Present(!Viewports.Switched(args), args.ChangedDisplayModeId));

    // --- [LISTING]

    public static unsafe IO<Guid> Concept
        => (Native.Available
            ? IO.lift(static () => Native.Value<Guid>(nameof(Concept), NativeMethods.rhino_display_mode_concept_read))
            : use(Calls.Of(static () => DisplayModeDescription.FindByName(nameof(Concept)))).Map(static mode => mode.Id).Bracket()).OnMainThread;

    public static IO<Seq<DisplayModeInfo>> Catalog
        => Scopes.Acquired(Calls.Many(DisplayModeDescription.GetDisplayModes))
            .Map(static modes => modes.Map(static mode => new DisplayModeInfo(mode.Id, mode.LocalName, mode.EnglishName) {
                InMenu = mode.InMenu,
                IsTechnical = mode.IsTechnical,
                AllowObjectAssignment = mode.AllowObjectAssignment,
                SupportsShading = mode.SupportsShading,
                HostsRenderer = HostsRenderer(mode),
            }).Strict()).Bracket().OnMainThread;

    public static Guid Id(Guid owner, DisplayModeDefinition mode)
        => Uuid.NewNameBased(owner, mode.Identity.Map(static identity => identity.ToString("D")).IfNone(mode.Name));

    internal static bool HostsRenderer(DisplayModeDescription mode)
        => mode.DisplayAttributes.RealtimeDisplayId != Guid.Empty || mode.Id == DisplayModeDescription.RaytracedId;

    // --- [REGISTRATION]

    public static IO<Seq<DisplayModeInfo>> Ensured(Guid owner) => Serialized(ModeRegistry.For(owner).Bind(static registry => registry.Ensured));

    internal static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    public static IO<Unit> Declared(IO<Seq<DisplayModeDefinition>> modes, params Seq<HostEvent<Unit>> refreshed)
        => ModeRegistry.Current.Bind(registry => registry.Declare(modes, refreshed)).OnMainThread;

    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode) => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Ensure(mode)));

    public static IO<Unit> Remove(Guid owner, Guid id)
        => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Remove(id)));

    // --- [READS]

    public static IO<ViewportStyle> Style(Guid mode, bool builtIn = false) => ModeStore.With(mode, builtIn, ViewportStyle.Read);
    public static IO<HashMap<ModeKey, string>> Rows(Guid mode, bool builtIn = false) => ModeStore.With(mode, builtIn, ModeStore.Rows).Map(static table => table.Rows);

    public static IO<DisplayModeDefinition> Definition(Guid mode)
        => With(mode, static draft => ModeStore.Shown(draft)).Bind(read => ModeStore.Defined(mode, read.Rows, read.Style)).OnMainThread;

    public static IO<DisplayModeDefinition> Definition(FilePath file)
        => (from read in IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())))
            from id in IO.lift(read.Mode.ToFin(Fault.Of(RhinoReason.Unreadable, file)))
            from definition in ModeStore.Defined(id, read.Rows, None)
            select definition).OnMainThread;

    // --- [EDITS]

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

    internal static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));
    public static IO<Unit> Restore(Guid mode) => Serialized(ModeStore.Restore(mode).Bind(static changed => Published(changed.ToSeq())));
    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body) => use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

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

    public static Preference<Guid> Of(RhinoDoc doc, ViewportTarget target)
        => Viewports.Member(doc, target, static viewport => use(Calls.Of(() => viewport.DisplayMode)).Map(static mode => mode.Id).Bracket(), Select);

    internal static IO<Unit> Select(RhinoViewport viewport, Guid id)
        => With(id, mode =>
            from reset in IO.lift(() => Native.Available && viewport.ParentView is { Document: { } doc }
                ? Viewports.Mode(viewport).Filter(prior => prior != id).Map(prior => (Document: doc.RuntimeSerialNumber, Mode: prior)) : None)
            from stale in reset.Traverse(held => With(held.Mode, previous => KeepsPipeline(previous, mode))).As()
            from shown in IO.lift(() => {
                viewport.DisplayMode = mode;
                return Fault.Unless(Viewports.Mode(viewport) == Some(id), RhinoReason.Declined, (viewport.Id, Mode: id));
            })
            from renewed in IO.lift(() => reset.Filter(_ => stale == Some(value: true)).Traverse(held =>
                Native.Value<Unit>(held.Document, _ => NativeMethods.rhino_display_pipelines_reset(held.Document))).As())
            select unit);

    private static IO<bool> KeepsPipeline(DisplayModeDescription previous, DisplayModeDescription next)
        => previous.IsTechnical || next.IsTechnical ? IO.pure(value: true)
            : Concept.Bind(concept => Seq(previous, next).ExistsM(mode => mode.Id == concept ? IO.pure(value: true)
                : ModeStore.Rows(mode).Map(rows => rows.Id(ModeKey.DerivedFrom) == Some(concept))))
            | @catch(static error => error.Only(RhinoReason.Missing) || error.Only(RhinoReason.Unsupported), static _ => IO.pure(value: false));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => ModeStore.Export(description, file));

    // --- [STEPS]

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
