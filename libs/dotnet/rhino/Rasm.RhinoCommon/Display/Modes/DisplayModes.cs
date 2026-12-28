using System.Drawing;
using Microsoft.VisualStudio.Threading;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DisplayModeBasis {
    Factory,
    Registered,
}

public sealed record DisplayModeInfo(Guid Id, string Name, string EnglishName) {
    public bool InMenu { get; init; }
    public bool IsTechnical { get; init; }
    public bool AllowObjectAssignment { get; init; }
    public bool SupportsShading { get; init; }
    public bool SupportsViewportCapture { get; init; }
}

[Flags]
internal enum NativeAppearance {
    None = 0,
    Rendering = 1,
    Fade = 1 << 1,
    Dither = 1 << 2,
    Hatch = 1 << 3,
    Iso = 1 << 4,
}

public sealed record DisplayModeAppearance(Seq<Step<DisplayModeDescription>> Steps, HashMap<ModeKey, ModeValue> Keys) {
    public static DisplayModeAppearance Empty { get; } = new([], []);

    internal NativeAppearance Runtime { get; init; }

    public static DisplayModeAppearance operator +(DisplayModeAppearance earlier, DisplayModeAppearance later)
        => new(earlier.Steps + later.Steps, later.Keys.AsIterable().Fold(earlier.Keys, static (keys, row) => keys.AddOrUpdate(row.Key, row.Value.Over(keys.Find(row.Key))))) {
            Runtime = earlier.Runtime | later.Runtime,
        };
}

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Basis { get; init; }
    public bool InMenu { get; init; } = true;
    public ViewportStyle Style { get; init; } = new();
    public DisplayModeAppearance Appearance { get; init; } = DisplayModeAppearance.Empty;
    public Option<PipelineDefinition> Pipeline { get; init; }

    internal DisplayModeAppearance Stated() => Style.Appearance() + Appearance;

    internal Fin<ModePatch> Overrides(ModeTable current, Option<FolderPath> package = default)
        => from appearance in ModePatch.Of(Stated().Keys, current, package)
           from pipeline in ModePatch.Of(toHashMap(Pipeline.Map(static held => (ModeKey.PipelineId, (ModeValue)new ModeValue.Id(held.Id))).ToSeq()))
           select appearance.WithoutRegistration.With(pipeline);

    internal HashMap<ModeKey, ModeValue> Registration
        => HashMap<ModeKey, ModeValue>((ModeKey.Name, new ModeValue.Text(Name)), (ModeKey.AddToMenu, new ModeValue.Flag(InMenu)));
}

public sealed record DisplayModeSpec(IO<Seq<DisplayModeDefinition>> Modes) {
    public HashMap<string, DisplayModeDefinition> Successors { get; init; }
    public Seq<HostEvent<Unit>> Refreshed { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {
    private static readonly AsyncSemaphore s_registry = new(1);

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode)
        => Uuid.NewNameBased(owner, mode.Identity.Map(static identity => identity.ToString("D")).IfNone(mode.Name));

    public static IO<Guid> Concept => ModeStore.Concept;

    public static IO<Seq<DisplayModeInfo>> Catalog
        => (from modes in Scopes.Acquired(Calls.Many(DisplayModeDescription.GetDisplayModes))
            from raytraced in IO.lift(static () => DisplayModeDescription.RaytracedId)
            select modes.Map(mode => {
                Guid id = mode.Id;
                return new DisplayModeInfo(id, mode.LocalName, mode.EnglishName) {
                    InMenu = mode.InMenu,
                    IsTechnical = mode.IsTechnical,
                    AllowObjectAssignment = mode.AllowObjectAssignment,
                    SupportsShading = mode.SupportsShading,
                    SupportsViewportCapture = id != raytraced && mode.DisplayAttributes.RealtimeDisplayId == Guid.Empty,
                };
            }).Strict()).Bracket().OnMainThread;

    public static IO<Seq<(Guid Id, string Name)>> Available
        => Catalog.Map(static modes => modes.Filter(static mode => mode.InMenu).Map(static mode => (mode.Id, mode.Name)).Strict());

    public static IO<Unit> Select(RhinoViewport viewport, Guid id)
        => With(id, mode => IO.lift(() => {
            viewport.DisplayMode = mode;
            return Fault.Unless(Viewports.Mode(viewport) == Some(id), RhinoReason.Declined, (viewport.Id, Mode: id));
        }));

    public static IO<Unit> RefreshPipelines(RhinoDoc doc)
        => Native.Available ? IO.lift(() => Native.Value<Unit>(doc.RuntimeSerialNumber,
            _ => HostNative.rhino_display_pipelines_reset(doc.RuntimeSerialNumber))).OnMainThread : unitIO;

    // --- [REGISTRATION]

    internal static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    public static IO<Unit> Declared(DisplayModeSpec spec) => ModeRegistry.Current.Bind(registry => registry.Declare(spec)).OnMainThread;

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => Serialized(ModeRegistry.Current.Bind(registry => spec.Modes.Bind(modes => registry.Reconcile(spec, modes))));

    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode) => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Ensure(mode)));

    public static IO<Unit> Remove(Guid owner, Guid id)
        => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Remove(id)));

    // --- [EDITS]

    public static IO<ViewportStyle> Style(Guid mode, Option<DisplayModeBasis> basis = default)
        => basis.Match(Some: chosen => ModeStore.WithBasis(mode, chosen, ViewportStyle.Read), None: () => With(mode, ViewportStyle.Read));

    public static IO<Unit> Edit(Seq<Guid> modes, DisplayModeAppearance appearance)
        => Serialized(Commit(modes.Distinct().Map(id => Edit(id, appearance)), notifyImported: !appearance.Keys.IsEmpty)).Map(static _ => unit);

    private static IO<Option<Guid>> Edit(Guid id, DisplayModeAppearance appearance)
        => from before in Keys(id)
           from patch in IO.lift(() => ModePatch.Of(appearance.Keys, before))
           from changed in ModeStore.Edit(id, appearance.Steps, patch, appearance.Runtime)
           select changed;

    internal static IO<Seq<Guid>> Commit(Seq<IO<Option<Guid>>> edits, Option<IO<Seq<Guid>>> retire = default, bool notifyImported = true)
        => from outcomes in edits.MapM(static edit => edit.Try().runFin.As())
           let changed = outcomes.Choose(static result => result.IfFail(Option<Guid>.None)).Strict()
           from completed in IO.lift(outcomes.Traverse(identity).As())
               .Bind(_ => retire.IfNone(IO.pure(Seq<Guid>())))
               .Ensuring(removed => Published(changed, removed.IfFail(Seq<Guid>()), notifyImported))
           select changed;

    internal static IO<Unit> Published(Seq<Guid> imported, Seq<Guid> retired = default, bool notifyImported = true)
        => when(!imported.IsEmpty || !retired.IsEmpty, IO.lift(() => {
            DisplayModeDescription.SaveDisplayModes();
            Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw());
            Raise(!Native.Available && notifyImported ? imported + retired : retired);
        })).As().OnMainThread;

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Keys(mode);

    public static IO<ModeTable> Keys(DisplayModeDefinition definition) => ModeStore.Basis(definition.Base, definition.Basis);

    public static IO<Unit> Restore(Guid mode) => Serialized(ModeStore.Restore(mode).Bind(static changed => Published(changed.ToSeq())));

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body) => use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

    public static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body, Option<ModeTable> basis = default)
        => ModeStore.Preview(mode.Base, mode, basis, body);

    public static IO<T> Preview<T>(Guid owner, DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => ModeRegistry.For(owner).Bind(registry => registry.Preview(mode, body)).OnMainThread;

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from added in Scopes.Acquired(ModeStore.Temporary(mode), ModeStore.Delete)
            from used in body(added)
            select used).Bracket();

    public static Step<DisplayModeDescription> Attributes(Action<DisplayPipelineAttributes> edit)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => edit(mode.DisplayAttributes)));

    // --- [RUNTIME]

    internal static unsafe Fin<Option<ModeIsoProfile>> ReadIso(DisplayModeDescription draft)
        => Native.Rows<rhino_mode_iso, rhino_color, Color>(draft.Id, Native.Argb,
            (settings, bands) => HostNative.rhino_display_mode_draft_iso_read((void*)ModeStore.Pointer(draft), settings, bands), draft)
            .Map(static held => Some(ModeIsoProfile.From(held.Value, held.Rows)))
            .BindFail(static error => error.Only(RhinoReason.Missing) ? Option<ModeIsoProfile>.None : error);

    internal static unsafe Fin<Unit> WriteIso(DisplayModeDescription draft, Option<ModeIsoProfile> effect)
        => Native.Value<Unit>(draft.Id, _ => effect.Match(
            Some: held => SentIso(draft, held),
            None: () => HostNative.rhino_display_mode_draft_iso_write((void*)ModeStore.Pointer(draft), iso: null, bands: null, count: 0)), draft);

    private static unsafe rhino_status SentIso(DisplayModeDescription draft, ModeIsoProfile effect) {
        rhino_mode_iso settings = new() {
            mode = (int)effect.Mode,
            frequency = effect.Frequency,
            used_band_count = effect.Count,
            gap_color = Native.Argb(effect.GapColor),
            gap_size = effect.GapSize,
            falloff = effect.Falloff,
            rotation_radians = effect.RotationRadians,
            discard_gap = effect.DiscardGap,
            point = effect.Point,
            direction = effect.Direction,
        };
        rhino_color[] colors = [.. effect.Bands.Map(Native.Argb)];
        fixed (rhino_color* bands = colors)
            return HostNative.rhino_display_mode_draft_iso_write((void*)ModeStore.Pointer(draft), &settings, bands, (nuint)colors.Length);
    }

    internal static unsafe Fin<rhino_mode_rendering> ReadRendering(DisplayModeDescription draft)
        => Native.Value<rhino_mode_rendering>(draft.Id, found => HostNative.rhino_display_mode_draft_rendering_read((void*)ModeStore.Pointer(draft), found), draft);

    internal static unsafe Fin<Unit> WriteRendering(DisplayModeDescription draft, rhino_mode_rendering rendering)
        => Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_rendering_write((void*)ModeStore.Pointer(draft), rendering), draft);

    // --- [LIGHTS]

    public static IO<T> LightRig<T>(DisplayModeDescription draft, Func<Seq<(Guid Id, Light Light)>, IO<T>> body)
        => Scopes.Captured(IO.lift(() => ReadLights(draft)), static lights => lights.Select(static entry => entry.Light))
            .Bind(body).Bracket().OnMainThread;

    public static Step<DisplayModeDescription> LightRig(Seq<Light> lights)
        => Step.Write<DisplayModeDescription>(draft => lights.Map((light, index) => Conversions.Present(light.Id).IsSome
                ? IO.pure(light)
                : Scopes.Acquired(Calls.Copied(light, copy => copy.Id = LightId(draft, index))))
            .MapM(identity).Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket());

    internal static Step<DisplayModeDescription> Lit(Seq<ViewportLight> lights)
        => Step.Write<DisplayModeDescription>(draft => {
            Seq<ViewportLight> stated = lights.Map((light, index) => light.Id == Guid.Empty ? light with { Id = LightId(draft, index) } : light).Strict();
            return LightRig(draft, static held => IO.pure(ViewportLight.Read(held))).Bind(current => unless(current == Some(stated),
                stated.MapM(static light => Scopes.Acquired(IO.lift(light.Geometry))).Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket()).As());
        });

    private static Guid LightId(DisplayModeDescription draft, int index)
        => Uuid.NewNameBased(draft.Id, index.ToString(System.Globalization.CultureInfo.InvariantCulture));

    private static unsafe Fin<Seq<(Guid Id, Light Light)>> ReadLights(DisplayModeDescription draft)
        => Native.GeometryRows<Guid, (Guid, Light)>(draft.Id,
            static (id, geometry) => geometry.ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(value => Conversions.Cast<Light>(value, id)).Map(light => (id, light)),
            rows => HostNative.rhino_display_mode_draft_lights_read((void*)ModeStore.Pointer(draft), *rows), draft);

    internal static unsafe Fin<Unit> WriteLights(DisplayModeDescription draft, Seq<Light> lights) {
        nint[] pointers = [.. lights.Map(static light => Interop.NativeGeometryConstPointer(light))];
        return Native.Pinned<nint, Fin<Unit>>(pointers, held => {
            nint rows = (nint)held;
            return Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_light_geometry_write(
                (void*)ModeStore.Pointer(draft), (void**)rows, (nuint)pointers.Length), draft, lights);
        });
    }

    // --- [VIEWPORTS]

    public static Preference<Guid> Of(RhinoDoc doc, ViewportTarget target)
        => Viewports.Member(doc, target, static viewport => use(Calls.Of(() => viewport.DisplayMode)).Map(static mode => mode.Id).Bracket(), Select);

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Calls.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    // --- [SIGNALS]

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + HostEvent.Of<DisplayModeChangedEventArgs>(
            static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler, mainThread: true)
            .Choose(static args => Conversions.Present(!Viewports.Switched(args), args.ChangedDisplayModeId));

    internal static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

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
