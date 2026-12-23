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

public sealed record ViewportLight(Vector3d Direction, Color Diffuse, Color Specular) {
    public Guid Id { get; init; }
    public double Intensity { get; init; } = 1d;

    internal Light Geometry() {
        Vector3d direction = Direction;
        _ = direction.Unitize();
        return new Light {
            Id = Id,
            LightStyle = LightStyle.CameraDirectional,
            Direction = direction,
            Diffuse = Diffuse,
            Specular = Specular,
            Intensity = Intensity,
        };
    }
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

public sealed class DisplayModeAppearance {
    private readonly Seq<Func<DisplayModeDescription?, Step<DisplayModeDescription>>> _steps;
    private readonly Seq<Func<ModeTable, ModeTable, Option<FolderPath>, ModePatch, Fin<ModePatch>>> _profile;
    private readonly HashMap<ModeKey, ModeValue> _pending;

    public DisplayModeAppearance(Seq<Step<DisplayModeDescription>> steps, HashMap<ModeKey, ModeValue> keys) {
        Keys = keys;
        _pending = keys;
        _steps = steps.Map(static step => new Func<DisplayModeDescription?, Step<DisplayModeDescription>>(_ => step)).Strict();
    }

    private DisplayModeAppearance(
        Seq<Func<DisplayModeDescription?, Step<DisplayModeDescription>>> steps,
        Seq<Func<ModeTable, ModeTable, Option<FolderPath>, ModePatch, Fin<ModePatch>>> profile, HashMap<ModeKey, ModeValue> pending, HashMap<ModeKey, ModeValue> keys,
        bool needsBasis, bool needsBasisDraft, NativeAppearance native = NativeAppearance.None) {
        _steps = steps;
        _profile = profile;
        _pending = pending;
        Keys = keys;
        NeedsBasis = needsBasis;
        NeedsBasisDraft = needsBasisDraft;
        Runtime = native;
    }

    public static DisplayModeAppearance Empty { get; } = new([], []);
    public HashMap<ModeKey, ModeValue> Keys { get; }
    internal bool NeedsBasis { get; }
    internal bool NeedsBasisDraft { get; }
    internal NativeAppearance Runtime { get; }
    internal bool HasSteps => !_steps.IsEmpty;
    internal bool HasProfile => !_profile.IsEmpty || !_pending.IsEmpty;

    public static DisplayModeAppearance operator +(DisplayModeAppearance earlier, DisplayModeAppearance later)
        => new(earlier._steps + later._steps,
            later._profile.IsEmpty ? earlier._profile : earlier.CommittedProfile() + later._profile,
            later._profile.IsEmpty ? earlier._pending.AddOrUpdateRange(later._pending.AsIterable()) : later._pending,
            earlier.Keys.AddOrUpdateRange(later.Keys.AsIterable()),
            earlier.NeedsBasis || later.NeedsBasis, earlier.NeedsBasisDraft || later.NeedsBasisDraft, earlier.Runtime | later.Runtime);

    internal DisplayModeAppearance Native(NativeAppearance fields)
        => fields is NativeAppearance.None ? this : new DisplayModeAppearance(_steps, _profile, _pending, Keys, NeedsBasis, NeedsBasisDraft, Runtime | fields);

    internal Seq<Step<DisplayModeDescription>> Steps(DisplayModeDescription? basis)
        => _steps.Map(step => step(basis)).Strict();

    internal Fin<ModePatch> Patch(ModeTable current, ModeTable basis, Option<FolderPath> package = default)
        => _profile.Fold(Fin.Succ(ModePatch.Empty), (state, change) => state.Bind(held => change(current, basis, package, held)))
            .Bind(held => _pending.IsEmpty ? held : ModePatch.Of(_pending, package).Map(held.With));

    private Seq<Func<ModeTable, ModeTable, Option<FolderPath>, ModePatch, Fin<ModePatch>>> CommittedProfile() {
        HashMap<ModeKey, ModeValue> pending = _pending;
        return pending.IsEmpty ? _profile : _profile.Add((_, _, package, held) => ModePatch.Of(pending, package).Map(held.With));
    }

    internal static DisplayModeAppearance Profile(Func<ModeTable, ModeTable, Fin<HashMap<ModeKey, ModeValue>>> edited, bool needsBasis = false)
        => new([], [(current, basis, package, held) => edited(current.With(held.Table), basis)
            .Bind(keys => ModePatch.Of(keys, package)).Map(held.With)], [], [], needsBasis, needsBasisDraft: false);

    internal static DisplayModeAppearance Attribute(Func<DisplayModeDescription?, Step<DisplayModeDescription>> step, bool needsBasis = false)
        => new([step], [], [], [], needsBasis: false, needsBasisDraft: needsBasis);

    internal static DisplayModeAppearance FromBasis(Func<DisplayModeDescription, DisplayModeDescription, IO<Unit>> inherit)
        => Attribute(basis => Step.Write<DisplayModeDescription>(draft => basis is null
            ? IO.fail<Unit>(Fault.Of(RhinoReason.Missing, draft.Id))
            : inherit(draft, basis)), needsBasis: true);
}

public sealed class ModeSetting<T> {
    private readonly Func<DisplayModeDescription, Fin<T>> _read;
    private readonly Func<DisplayModeDescription, T, Fin<Unit>> _write;
    private readonly NativeAppearance _native;

    public ModeSetting(Func<DisplayPipelineAttributes, T> read, Action<DisplayPipelineAttributes, T> write)
        : this(read, write, NativeAppearance.None) { }

    internal ModeSetting(Func<DisplayPipelineAttributes, T> read, Action<DisplayPipelineAttributes, T> write, NativeAppearance native)
        : this(draft => read(draft.DisplayAttributes), (draft, value) => {
            write(draft.DisplayAttributes, value);
            return unit;
        }, native) { }

    internal ModeSetting(Func<DisplayModeDescription, Fin<T>> read, Func<DisplayModeDescription, T, Fin<Unit>> write, NativeAppearance native = NativeAppearance.None)
        => (_read, _write, _native) = (read, write, native);

    public IO<T> Read(DisplayModeDescription draft) => IO.lift(() => _read(draft)).OnMainThread;

    internal IO<Unit> Write(DisplayModeDescription draft, T value) => IO.lift(() => _write(draft, value)).OnMainThread;

    public DisplayModeAppearance Set(T value) => new DisplayModeAppearance([Edit(value)], []).Native(_native);

    public DisplayModeAppearance Reset()
        => DisplayModeAppearance.Attribute(basis => {
            Fin<T> selected = basis is null ? Fault.Of(RhinoReason.Missing, this) : _read(basis);
            return Step.Write<DisplayModeDescription>(draft => IO.lift(() => selected.Bind(value => _write(draft, value))));
        }, needsBasis: true).Native(_native);

    public DisplayModeAppearance Derive<TSource>(ModeSetting<TSource> source, Func<TSource, T> derive)
        => new DisplayModeAppearance([Step.Write<DisplayModeDescription>(draft =>
            IO.lift(() => source._read(draft).Bind(value => _write(draft, derive(value)))))], []).Native(_native);

    public ModeSetting<TPart> Focus<TPart>(Func<T, TPart> read, Func<T, TPart, T> write)
        => new(draft => _read(draft).Map(read), (draft, value) => _read(draft).Bind(current => _write(draft, write(current, value))), _native);

    private Step<DisplayModeDescription> Edit(T value)
        => Step.Write<DisplayModeDescription>(draft => IO.lift(() => _write(draft, value)));
}

public enum ViewportDynamicRange {
    Standard = rhino_mode_dynamic_range.standard,
    Float16 = rhino_mode_dynamic_range.float16,
    Float32 = rhino_mode_dynamic_range.float32,
}

public sealed record ViewportRendering(ViewportDynamicRange DynamicRange, double SsaoRadiusMultiplier, bool CustomRenderMeshes, bool PostGamma, bool SurfaceColor);

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<Guid> Identity { get; init; }
    public Option<DisplayModeBasis> Basis { get; init; }
    public bool InMenu { get; init; } = true;
    public DisplayModeAppearance Appearance { get; init; } = DisplayModeAppearance.Empty;
    public Option<PipelineDefinition> Pipeline { get; init; }

    public DisplayModeDefinition Styled(DisplayModeAppearance appearance) => this with { Appearance = Appearance + appearance };

    internal Fin<ModePatch> Overrides(ModeTable current, ModeTable basis, Option<FolderPath> package = default)
        => from appearance in Appearance.Patch(current, basis, package)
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

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode)
        => Uuid.NewNameBased(owner, mode.Identity.Map(static identity => identity.ToString("D")).IfNone(mode.Name));

    public static IO<Guid> Concept => ModeStore.Concept;

    public static IO<Seq<DisplayModeInfo>> Catalog
        => (from modes in Scopes.Acquired(Calls.Many<DisplayModeDescription>(DisplayModeDescription.GetDisplayModes))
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
            return Fault.Unless(Shown(viewport) == Some(id), RhinoReason.Declined, (viewport.Id, Mode: id));
        }));

    public static IO<Unit> RefreshPipelines(RhinoDoc doc)
        => Native.Available ? IO.lift(() => Native.Value<Unit>(doc.RuntimeSerialNumber,
            _ => HostNative.rhino_display_pipelines_reset(doc.RuntimeSerialNumber))).OnMainThread : unitIO;

    // --- [REGISTRATION]

    private static readonly AsyncSemaphore s_registry = new(1);

    internal static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    public static IO<Unit> Declared(DisplayModeSpec spec) => ModeRegistry.Current.Bind(registry => registry.Declare(spec)).OnMainThread;

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => Serialized(ModeRegistry.Current.Bind(registry => spec.Modes.Bind(modes => registry.Reconcile(spec, modes))));

    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode) => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Ensure(mode)));

    public static IO<Unit> Remove(Guid owner, Guid id)
        => Serialized(ModeRegistry.For(owner).Bind(registry => registry.Remove(id)));

    // --- [EDITS]

    public static IO<Unit> Edit(Seq<Guid> modes, DisplayModeAppearance appearance, Option<(Guid Mode, DisplayModeBasis Basis)> basis = default)
        => Serialized(from saved in Commit(modes.Distinct().Map(id => Edit(id, appearance, basis)), notifyImported: appearance.HasProfile)
                      select unit);

    private static IO<Option<Guid>> Edit(Guid id, DisplayModeAppearance appearance, Option<(Guid Mode, DisplayModeBasis Basis)> basis)
        => from before in Keys(id)
           let source = basis.Map(static chosen => (chosen.Mode, Basis: Some(chosen.Basis))).IfNone(() => before.Rows.Find(ModeKey.DerivedFrom)
               .Bind(parseGuid).Filter(mode => mode != Guid.Empty && mode != id).Map(static mode => (Mode: mode, Basis: Option<DisplayModeBasis>.None))
               .IfNone((id, Some(DisplayModeBasis.Factory))))
           from baseline in appearance.NeedsBasis ? ModeStore.Basis(source.Mode, source.Basis) : IO.pure(before)
           from patch in IO.lift(() => appearance.Patch(before, baseline))
           from changed in appearance.NeedsBasisDraft
               ? ModeStore.WithBasis(source.Mode, source.Basis, draft => ModeStore.Edit(id, appearance.Steps(draft), patch, appearance.Runtime))
               : ModeStore.Edit(id, appearance.Steps(basis: null), patch, appearance.Runtime)
           select changed;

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

    // --- [SETTINGS]

    public static ModeSetting<(Color Color, float Amount)> ColorFade { get; } = new(
        static attributes => {
            attributes.GetColorFadeEffect(out Color color, out float amount);
            return (color, amount);
        },
        static (attributes, effect) => attributes.SetColorFadeEffect(in effect.Color, in effect.Amount), NativeAppearance.Fade);

    public static ModeSetting<float> DitherTransparency { get; } = new(
        static attributes => attributes.GetDitherTransparencyEffect(),
        static (attributes, amount) => attributes.SetDitherTransparencyEffect(in amount), NativeAppearance.Dither);

    public static ModeSetting<(float Strength, float WidthInPixels)> DiagonalHatch { get; } = new(
        static attributes => {
            attributes.GetDiagonalHatchEffect(out float strength, out float width);
            return (strength, width);
        },
        static (attributes, effect) => attributes.SetDiagonalHatchEffect(in effect.Strength, in effect.WidthInPixels), NativeAppearance.Hatch);

    public static ModeSetting<ViewportRendering> Rendering { get; } = new(ReadRendering, WriteRendering, NativeAppearance.Rendering);

    public static ModeSetting<Option<IsoDrawEffect>> IsoContours { get; } = new(
        static draft => ReadIso(draft).Map(static profile => profile.Map(static held => held.Effect())),
        static (draft, effect) => WriteIso(draft, effect.Map(ModeIsoProfile.From)), NativeAppearance.Iso);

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

    private static unsafe Fin<ViewportRendering> ReadRendering(DisplayModeDescription draft)
        => Native.Value<rhino_mode_rendering>(draft.Id, found => HostNative.rhino_display_mode_draft_rendering_read((void*)ModeStore.Pointer(draft), found), draft)
            .Map(static found => new ViewportRendering((ViewportDynamicRange)found.dynamic_range, found.ssao_radius_multiplier,
                found.custom_render_meshes, found.post_gamma, found.surface_color));

    private static unsafe Fin<Unit> WriteRendering(DisplayModeDescription draft, ViewportRendering settings)
        => Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_rendering_write((void*)ModeStore.Pointer(draft), new() {
            dynamic_range = (rhino_mode_dynamic_range)settings.DynamicRange,
            ssao_radius_multiplier = settings.SsaoRadiusMultiplier,
            custom_render_meshes = settings.CustomRenderMeshes,
            post_gamma = settings.PostGamma,
            surface_color = settings.SurfaceColor,
        }), draft);

    // --- [LIGHTS]

    public static IO<T> LightRig<T>(DisplayModeDescription draft, Func<Seq<(Guid Id, Light Light)>, IO<T>> body)
        => Scopes.Captured(IO.lift(() => ReadLights(draft)), static lights => lights.Select(static entry => entry.Light))
            .Bind(body).Bracket().OnMainThread;

    public static DisplayModeAppearance LightRig(Seq<Light> lights)
        => new([Step.Write<DisplayModeDescription>(draft => lights.Map((light, index) => Conversions.Present(light.Id).IsSome
                ? IO.pure(light)
                : Scopes.Acquired(Calls.Copied(light, copy => copy.Id = LightId(draft, index))))
            .MapM(identity).Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket())], []);

    public static DisplayModeAppearance LightRig(Seq<ViewportLight> lights)
        => new([Step.Write<DisplayModeDescription>(draft => WriteDirectionalLights(draft, lights))], []);

    internal static DisplayModeAppearance RestoreLightRig()
        => DisplayModeAppearance.FromBasis(static (draft, basis) => LightRig(basis, lights =>
            IO.lift(() => WriteLights(draft, lights.Map(static entry => entry.Light).Strict()))));

    private static IO<Unit> WriteDirectionalLights(DisplayModeDescription draft, Seq<ViewportLight> lights)
        => lights.Map((light, index) => Conversions.Present(light.Id).IsSome
                ? light : light with { Id = LightId(draft, index) })
            .MapM(static light => Scopes.Acquired(IO.lift(light.Geometry)))
            .Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket();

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

    public static Step<DisplayModeDescription> Lighting(params Seq<(Vector3d Direction, Color Color)> lights)
        => Lighting(lights.Map(static light => new ViewportLight(light.Direction, light.Color, Color.White)));

    public static Step<DisplayModeDescription> Lighting(Seq<ViewportLight> lights)
        => Step.Write<DisplayModeDescription>(draft => WriteDirectionalLights(draft, lights) >> IO.lift(() => {
            DisplayPipelineAttributes attributes = draft.DisplayAttributes;
            attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.CustomLighting;
            attributes.ShowLighting = true;
            attributes.UseLightColor = true;
        }));

    public static DisplayModeAppearance CustomLighting(Seq<ViewportLight> lights) => new([Lighting(lights)], []);

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Calls.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Keys(mode);

    public static IO<ModeTable> Keys(DisplayModeDefinition definition) => ModeStore.Basis(definition.Base, definition.Basis);

    internal static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return mode is not null ? Some(mode.Id) : StoredMode(viewport);

        static Option<Guid> StoredMode(RhinoViewport held) {
            using ViewInfo recorded = new(held);
            return Conversions.Present(recorded.DisplayModeId);
        }
    }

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

    // --- [SIGNALS]

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    private static HostEvent<DisplayModeChangedEventArgs> ModeChanged
        => HostEvent.Of<DisplayModeChangedEventArgs>(
            static handler => DisplayPipeline.DisplayModeChanged += handler, static handler => DisplayPipeline.DisplayModeChanged -= handler);

    public static HostEvent<Guid> Changed { get; } = HostEvent.Of(s_raised).Choose(identity)
        + ModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        ModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documented(static args => Conversions.Serial(args.RhinoDoc));

    private static bool Switched(DisplayModeChangedEventArgs args)
        => Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    internal static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => Calls.Each(Seq(
            front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As().Map(unit),
            back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As().Map(unit))).Map(unit));

    internal static IO<Unit> CopyTextures(DisplayAttributeMaterial target, DisplayAttributeMaterial source)
        => Textures(target, source.GetTextures);

    private static IO<Unit> Copied(DisplayAttributeMaterial slot, Material material)
        => IO.lift(() => {
            (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting);
        }) >> Textures(slot, material.GetTextures);

    private static IO<Unit> Textures(DisplayAttributeMaterial slot, Func<Texture[]> read)
        => (from textures in Scopes.Acquired(Calls.Many<Texture>(read, minimum: 0))
            from unique in IO.lift(Conversions.Unique(textures, static texture => texture.TextureType))
            let types = toHashSet(unique.Map(static texture => texture.TextureType))
            from existing in Scopes.Acquired(Calls.Many<Texture>(slot.GetTextures, minimum: 0))
            let removed = existing.Map(static texture => texture.TextureType).Distinct().Filter(type => !types.Contains(type)).Strict()
            from cleared in IO.lift(() => Calls.Each(removed, (type, index) => Fault.Unless(slot.RemoveTexture(type), RhinoReason.Declined, type, index)))
            from assigned in IO.lift(() => Calls.Each(unique, (texture, index) => Fault.Unless(
                slot.SetTexture(texture, texture.TextureType), RhinoReason.Declined, texture.TextureType, index)))
            select unit).Bracket();
}
