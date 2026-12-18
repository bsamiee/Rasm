using System.Drawing;
using System.Globalization;
using Microsoft.VisualStudio.Threading;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

public enum DisplayModeBasis {
    Factory,
    Registered,
}

/// <summary>A camera-relative directional light in a Rhino display mode.</summary>
public sealed record ViewportLight(Vector3d Direction, Color Diffuse, Color Specular) {
    /// <summary>Scales the two profile RGB colors uniformly from black (0) to their full channel values (1).</summary>
    public double Intensity { get; init; } = 1d;

    internal static Fin<Seq<ViewportLight>> Profile(Seq<ViewportLight> lights)
        => Fault.Unless(lights.Count is >= 1 and <= 8, RhinoReason.OutOfRange, lights.Count)
            .Bind(_ => lights.Traverse(static light => light.Prepared).As());

    private Fin<ViewportLight> Prepared {
        get {
            Vector3d direction = Direction;
            return from unitized in Fault.Unless(direction.IsValid && direction.Unitize(), RhinoReason.Invalid, Direction)
                   from colors in Fault.Unless(Diffuse is { IsEmpty: false, A: byte.MaxValue } && Specular is { IsEmpty: false, A: byte.MaxValue }
                       && Intensity is >= 0d and <= 1d, RhinoReason.OutOfRange, this)
                   select new ViewportLight(direction, WithIntensity(Diffuse), WithIntensity(Specular));
        }
    }

    internal rhino_mode_light NativeLight => new() { direction = Direction, diffuse = Native.Argb(Diffuse), specular = Native.Argb(Specular) };

    private Color WithIntensity(Color color) => Color.FromArgb(Channel(color.R), Channel(color.G), Channel(color.B));

    private int Channel(byte value) => (int)double.Round(value * Intensity);
}

public sealed record DisplayModeInfo(Guid Id, string Name, string EnglishName) {
    public bool InMenu { get; init; }
    public bool IsTechnical { get; init; }
    public bool AllowObjectAssignment { get; init; }
    public bool SupportsShading { get; init; }
    public bool SupportsViewportCapture { get; init; }
}

public sealed record DisplayModeAppearance(Seq<Step<DisplayModeDescription>> Steps, HashMap<ModeKey, ModeValue> Keys) {
    public static DisplayModeAppearance operator +(DisplayModeAppearance earlier, DisplayModeAppearance later)
        => new(earlier.Steps + later.Steps, earlier.Keys.AddOrUpdateRange(later.Keys.AsIterable()));
}

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Option<DisplayModeBasis> Basis { get; init; }
    public bool InMenu { get; init; } = true;
    public Seq<Step<DisplayModeDescription>> Steps { get; init; }
    public HashMap<ModeKey, ModeValue> Keys { get; init; }
    public Option<PipelineDefinition> Pipeline { get; init; }

    public DisplayModeDefinition Styled(DisplayModeAppearance appearance)
        => this with { Steps = Steps + appearance.Steps, Keys = Keys.AddOrUpdateRange(appearance.Keys.AsIterable()) };

    internal HashMap<ModeKey, ModeValue> Appearance
        => Keys.Filter(static (key, _) => !key.IsRegistration)
            .AddOrUpdateRange(Pipeline.Map(static pipeline => (ModeKey.PipelineId, (ModeValue)new ModeValue.Id(pipeline.Id))).ToSeq());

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

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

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

    private static IO<Guid> Owner => IO.lift(static () => Session.Product);

    // --- [REGISTRATION]

    private static readonly AsyncSemaphore s_registry = new(1);

    private static IO<T> Serialized<T>(IO<T> body)
        => use(IO.liftAsync(environment => s_registry.EnterAsync(environment.Token))).Bind(_ => body.OnMainThread).Bracket();

    public static IO<Unit> Declared(DisplayModeSpec spec)
        => (from scope in IO.env
            from owner in Owner
            from registered in atomIO(HashMap<Guid, Owned<PipelineDefinition>>())
            let successors = toHashMap(spec.Successors.AsIterable().Map(pair => (Uuid.NewNameBased(owner, pair.Key), Id(owner, pair.Value))))
            let register = (PipelineDefinition pipeline) => registered.Value.Find(pipeline.Id).Match<IO<Unit>>(
                Some: held => IO.lift(Fault.Unless(held.Value == pipeline, RhinoReason.Taken, pipeline.Id)),
                None: () => (Scopes.Owned(pipeline.Register().Map(_ => pipeline)).Scoped(Some(scope))
                    .Bind(held => registered.SwapIO(current => current.TryAdd(pipeline.Id, held))).Map(unit)).Uninterrupted)
            let refresh = Serialized(from modes in spec.Modes
                                     from pipelines in IO.lift(Conversions.Unique(modes.Choose(static mode => mode.Pipeline).Distinct(), static pipeline => pipeline.Id))
                                     from added in pipelines.MapM(register)
                                     from reconciled in Reconcile(owner, spec, modes)
                                     let active = toHashSet(pipelines.Map(static pipeline => pipeline.Id))
                                     let unused = toSeq(registered.Value.Keys).Filter(id => !active.Contains(id)).Strict()
                                     from released in when(!unused.IsEmpty, ModeStore.Pipelines.Bind(referenced => unused.Filter(id => !referenced.Contains(id))
                                         .MapM(id => registered.Value.Find(id).Traverse(held => held.Release >> registered.SwapIO(current => current.Remove(id))).As()).Map(unit))).As()
                                     select unit)
            from loaded in refresh
            from opened in when(!successors.IsEmpty, DocumentEvents.Opened.Within(args =>
                from doc in IO.lift(() => Conversions.Required(args.Document))
                from installed in Catalog.Map(static modes => toHashSet(modes.Map(static mode => mode.Id)))
                let absent = successors.Filter((source, _) => !installed.Contains(source))
                let accepted = toHashMap(toSeq(absent.Keys).Choose(source => Destination(absent, [], source).Filter(installed.Contains).Map(target => (source, target))))
                from moved in Reassigned(doc, accepted)
                select unit)).As()
            from refreshed in spec.Refreshed.Fold(HostEvent.Empty<Unit>(), static (all, next) => all + next).Within(_ => refresh)
            select unit).Scoped();

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec) => Serialized(Owner.Bind(owner => spec.Modes.Bind(modes => Reconcile(owner, spec, modes))));

    public static IO<Guid> Ensure(Guid owner, DisplayModeDefinition mode)
        => Serialized(from package in Package(owner)
                      let id = Id(owner, mode)
                      from present in Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(id))).Map(static found => found.IsSome).Bracket()
                      from basis in ModeStore.Basis(mode.Base, mode.Basis)
                      from plan in Planned(Records(owner).Child(nameof(Ensure)), id, mode, basis, package, present)
                      from changed in plan
                      from saved in when(changed.IsSome, IO.lift(DisplayModeDescription.SaveDisplayModes) >> Redrawn).As()
                      from raised in when(!Native.Available && changed.IsSome, IO.lift(() => Raise(changed.ToSeq()))).As()
                      select id);

    private static IO<Seq<Guid>> Reconcile(Guid owner, DisplayModeSpec spec, Seq<DisplayModeDefinition> definitions)
        => from declared in IO.lift(Conversions.Unique(definitions.Map(mode => (Id: Id(owner, mode), Mode: mode)).Strict(), static row => row.Id))
           from package in IO.lift(static () => Session.Assembly.Bind(static assembly => FilePath.From(assembly.Location)).Map(static file => file.Folder))
           from present in Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
               .Map(static held => toHashMap(held.Map(static mode => (mode.Id, mode.EnglishName))))
               .Bracket().OnMainThread
           from bases in declared.Map(static row => (row.Mode.Base, row.Mode.Basis)).Distinct()
               .MapM(static source => ModeStore.Basis(source.Base, source.Basis).Map(table => (source, table)))
           let sources = toHashMap(bases)
           let records = Records(owner)
           from plans in declared.MapM(row => Planned(records, row.Id, row.Mode, sources[(row.Mode.Base, row.Mode.Basis)], package, present.ContainsKey(row.Id)))
           let active = toHashSet(declared.Map(static row => row.Id))
           let candidates = toSeq<(Guid Id, string Name)>(present)
               .Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.Name) && !active.Contains(mode.Id))
               .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.Name).Map(successor => Id(owner, successor))))
               .Strict()
           from changes in (from applied in plans.MapM(static commit => commit)
                            from retired in Retired(records, candidates)
                            select (Imported: applied.Somes().Strict(), Retired: retired))
               .Ensuring(IO.lift(DisplayModeDescription.SaveDisplayModes).OnMainThread)
           from redrawn in when(!changes.Imported.IsEmpty || !changes.Retired.IsEmpty, Redrawn).As()
           from raised in IO.lift(() => Raise(Native.Available ? changes.Retired : changes.Imported + changes.Retired))
           select changes.Imported;

    private static IO<IO<Option<Guid>>> Planned(SettingsNode records, Guid id, DisplayModeDefinition mode, ModeTable source, FolderPath package, bool present)
        => from valid in IO.lift(Fault.Unless(id != mode.Base, RhinoReason.Invalid, id))
           from patch in Prepared(mode, source, package)
           select Rebased(Stored(records, id), id, mode, patch, present);

    private static IO<ModePatch> Prepared(DisplayModeDefinition mode, ModeTable source, FolderPath package)
        => from piped in IO.lift(Fault.Unless(mode.Pipeline.IsNone || source.Rows.ContainsKey(ModeKey.PipelineId), RhinoReason.Missing, (mode.Name, Key: ModeKey.PipelineId)))
           from patch in IO.lift(ModePatch.Of(mode.Appearance, package))
           from baseline in ModeStore.Prepared(mode, source, patch)
           from origin in IO.lift(ModePatch.Of(mode.Registration.AddOrUpdate(ModeKey.Order, new ModeValue.Whole(0))
               .AddOrUpdate(ModeKey.DerivedFrom, new ModeValue.Id(mode.Base))))
           select new ModePatch(baseline.With(origin.Table), patch.Keys.AddOrUpdateRange(origin.Keys.AsIterable()));

    private static IO<Option<Guid>> Rebased(Preference<Option<string>> entry, Guid id, DisplayModeDefinition mode, ModePatch patch, bool present)
        => from live in present ? Keys(id).Map(Some) : IO.pure(Option<ModeTable>.None)
           from recorded in Recorded(entry)
           let baseline = patch.Table
           from desired in Effective(live, recorded, baseline)
           let changed = live != Some(desired)
           from written in when(changed,
               ModeStore.Apply(id, mode, live, live.Match(held => patch.Applying(held, desired), () => patch with { Table = desired })).Map(unit)).As()
           from stored in when((recorded.IsSome || desired == baseline) && recorded != Some<ModeRecord>(new ModeRecord.Baseline(baseline)),
               entry.Write(Some(ModeRecord.Encode(baseline)))).As()
           select Conversions.Present(changed, id);

    private static IO<ModeTable> Effective(Option<ModeTable> live, Option<ModeRecord> recorded, ModeTable baseline)
        => live.Match(
            Some: held => recorded.Match(Some: record => Prior(held, record).Map(prior => held.Rebasing(prior, baseline)), None: () => IO.pure(held)),
            None: () => IO.pure(baseline));

    private static IO<ModeTable> Prior(ModeTable live, ModeRecord record)
        => record switch {
            ModeRecord.Baseline baseline => IO.pure(baseline.Table),
            ModeRecord.Legacy legacy when Native.Available => live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid)
                .Traverse(basis => ModeStore.Basis(basis, Some(DisplayModeBasis.Factory))
                    | @catch(static error => error.Only(RhinoReason.Missing), static _ => IO.pure(ModeTable.Unconfigured))).As()
                .Map(source => source.Filter(static held => !held.Rows.IsEmpty).Map(held =>
                    held.With(new ModeTable(live.Rows.Filter(static (key, _) => key == ModeKey.DerivedFrom)))).IfNone(ModeTable.Unconfigured).With(legacy.Table)),
            ModeRecord.Legacy legacy => IO.pure(legacy.Table),
        };

    private static IO<Seq<Guid>> Retired(SettingsNode records, Seq<(Guid Id, Option<Guid> Successor)> candidates)
        => from unedited in candidates.MapM(mode =>
               from live in Keys(mode.Id)
               from recorded in Recorded(Stored(records, mode.Id))
               from ensured in Stored(records.Child(nameof(Ensure)), mode.Id).Read
               from prior in recorded.Traverse(record => Prior(live, record)).As()
               select Conversions.Present(ensured.IsNone && prior.Exists(held => held.Owned == live.Owned),
                   (mode.Id, Successor: mode.Successor || live.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid))))
           let moves = toHashMap(unedited.Somes().Choose(static mode => mode.Successor.Filter(target => target != Guid.Empty && target != mode.Id).Map(target => (mode.Id, target))))
           from catalog in moves.IsEmpty ? IO.pure(Seq<DisplayModeInfo>()) : Catalog
           let modes = toHashMap(catalog.Map(static mode => (mode.Id, mode)))
           let retired = toSeq(moves.Keys).Choose(source =>
               from target in Destination(moves, [], source)
               from old in modes.Find(source)
               from replacement in modes.Find(target)
               where !old.AllowObjectAssignment || (Native.Available && replacement.AllowObjectAssignment)
               select (Id: source, Target: target)).Strict()
           from moved in Reassigned(toHashMap(retired))
           from deleted in retired.MapM(mode =>
               from removed in ModeStore.Delete(mode.Id)
               from forgotten in SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D"))
               from unrecorded in Stored(records, mode.Id).Write(None)
               select unit)
           select retired.Map(static mode => mode.Id).Strict();

    private static Option<Guid> Destination(HashMap<Guid, Guid> moves, HashSet<Guid> visited, Guid source)
        => visited.Contains(source) ? None : moves.Find(source).Match(
            Some: target => Destination(moves, visited.Add(source), target),
            None: () => Some(source));

    // --- [EDITS]

    public static IO<Unit> Edit(Seq<Guid> modes, Seq<Step<DisplayModeDescription>> steps, HashMap<ModeKey, ModeValue> keys = default)
        => Serialized(from patch in IO.lift(() => ModePatch.Of(keys))
                      from patched in modes.Distinct().MapM(id =>
                          from before in Keys(id)
                          from after in ModeStore.Edit(id, before, steps, patch)
                          select Conversions.Present(after != before, id)).Ensuring(IO.lift(DisplayModeDescription.SaveDisplayModes))
                      let changed = patched.Somes().Strict()
                      from redrawn in when(!changed.IsEmpty, Redrawn).As()
                      from raised in when(!Native.Available && !keys.IsEmpty, IO.lift(() => Raise(changed))).As()
                      select unit);

    public static IO<Unit> Restore(Guid mode)
        => Serialized(from restored in ModeStore.Restore(mode)
                      from saved in IO.lift(DisplayModeDescription.SaveDisplayModes)
                      from redrawn in Redrawn
                      select unit);

    public static IO<T> With<T>(Guid mode, Func<DisplayModeDescription, IO<T>> body) => use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(mode))).Bind(body).Bracket().OnMainThread;

    public static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body, Option<ModeTable> basis = default)
        => ModeStore.Preview(mode.Base, mode, basis, body);

    public static IO<T> Preview<T>(Guid owner, DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => (from package in Package(owner)
            from source in Keys(mode)
            from prepared in Prepared(mode, source, package)
            let id = Id(owner, mode)
            from present in Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(id))).Map(static found => found.IsSome).Bracket()
            from live in present ? Keys(id).Map(Some) : IO.pure(Option<ModeTable>.None)
            from recorded in Recorded(Stored(Records(owner).Child(nameof(Ensure)), id))
            from desired in Effective(live, recorded, prepared.Table)
            from result in ModeStore.Detached(mode, desired, body)
            select result).OnMainThread;

    public static IO<T> Temporary<T>(DisplayModeDefinition mode, Func<Guid, IO<T>> body)
        => (from patch in IO.lift(() => ModePatch.Of(mode.Appearance.AddOrUpdateRange((mode with { InMenu = false }).Registration.AsIterable())))
            from registered in mode.Pipeline.Traverse(static pipeline => pipeline.Register()).As()
            from added in Scopes.Acquired(ModeStore.Temporary(mode, patch), ModeStore.Delete)
            from used in body(added)
            select used).Bracket();

    public static Step<DisplayModeDescription> Attributes(Action<DisplayPipelineAttributes> edit)
        => Step.Write<DisplayModeDescription>(mode => IO.lift(() => edit(mode.DisplayAttributes)));

    /// <summary>Sets Rhino's custom camera-relative lighting, with one to eight directional lights.</summary>
    public static Step<DisplayModeDescription> Lighting(params Seq<(Vector3d Direction, Color Color)> lights)
        => Lighting(lights.Map(static light => new ViewportLight(light.Direction, light.Color, Color.White)));

    public static Step<DisplayModeDescription> Lighting(Seq<ViewportLight> lights) {
        Fin<Seq<ViewportLight>> rig = ViewportLight.Profile(lights);
        return Step.Write<DisplayModeDescription>(draft => IO.lift(rig).Bind(held => ModeStore.Lighting(draft, [.. held.Map(static light => light.NativeLight)])));
    }

    /// <summary>Composes a custom light rig as display-mode profile settings for registration and import.</summary>
    public static DisplayModeAppearance CustomLighting(Seq<ViewportLight> lights) {
        const string section = "Lighting";
        Fin<Seq<ViewportLight>> rig = ViewportLight.Profile(lights);
        Step<DisplayModeDescription> enabled = Step.Write<DisplayModeDescription>(mode => IO.lift(rig).Bind(_ => IO.lift(() => {
            DisplayPipelineAttributes attributes = mode.DisplayAttributes;
            attributes.LightingScheme = DisplayPipelineAttributes.LightingSchema.CustomLighting;
            attributes.UseLightColor = true;
            attributes.ShowLighting = true;
        })));
        return new([enabled], rig.Match(
            Succ: static held => HashMap<ModeKey, ModeValue>((new(section, "LightCount"), new ModeValue.Whole(held.Count)))
                .AddOrUpdateRange(held.Map(static (light, index) => {
                    string name = string.Create(CultureInfo.InvariantCulture, $"Light{index + 1}");
                    return Seq<(ModeKey, ModeValue)>((new(section, $"{name}Direction"), new ModeValue.Vector(light.Direction)),
                        (new(section, $"{name}Color"), new ModeValue.Colour(light.Diffuse)),
                        (new(section, $"{name}Specular"), new ModeValue.Colour(light.Specular)),
                        (new(section, $"{name}ID"), new ModeValue.Id(Guid.Empty)));
                }).Flatten()),
            Fail: static _ => HashMap<ModeKey, ModeValue>()));
    }

    public static Step<DisplayModeDescription> Faces(Option<Material> front, Option<Material> back)
        => Step.Write<DisplayModeDescription>(mode => Calls.Each(Seq(
            front.Traverse(material => Copied(mode.DisplayAttributes.FrontMaterial, material)).As().Map(unit),
            back.Traverse(material => Copied(mode.DisplayAttributes.BackMaterial, material)).As().Map(unit))).Map(unit));

    // --- [FILES]

    public static IO<Guid> Import(FilePath file, RunMode mode = RunMode.Scripted)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), mode is RunMode.Interactive))
               .ToFin(Fault.Of(RhinoReason.Declined, file))).OnMainThread
           from raised in IO.lift(() => Raise([imported]))
           select imported;

    public static IO<Unit> Export(Guid mode, FilePath file) => With(mode, description => Calls.Accepted(() => DisplayModeDescription.ExportToFile(description, file.To())));

    public static IO<ModeTable> Keys(Guid mode) => ModeStore.Keys(mode);

    public static IO<ModeTable> Keys(DisplayModeDefinition definition) => ModeStore.Basis(definition.Base, definition.Basis);

    // --- [RECORDS]

    private static SettingsNode Records(Guid owner) => new(new SettingsRoot.PlugInNode(owner), [nameof(DisplayModes)]);

    private static IO<FolderPath> Package(Guid owner)
        => Calls.Of(() => PlugIn.Find(owner)).Bind(plugIn => IO.lift(FilePath.From(plugIn.GetType().Assembly.Location).Map(static file => file.Folder)));

    private static Preference<Option<string>> Stored(SettingsNode records, Guid id)
        => Preference.Stored<string>(new PreferenceSource.Node(records, Hidden: true), new Key.Named(id.ToString("D")));

    private static IO<Option<ModeRecord>> Recorded(Preference<Option<string>> entry) => entry.Read.Bind(static text => IO.lift(text.Traverse(ModeRecord.Decode).As()));

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves)
        => moves.IsEmpty ? unitIO : IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()))
            .Bind(documents => documents.MapM(doc => Reassigned(doc, moves))).Map(unit).OnMainThread;

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) {
        HashMap<Guid, Guid> moved = moves.Filter(static (source, target) => source != target);
        return moved.IsEmpty ? unitIO :
            (from overrides in Native.Available ? ModeStore.Overrides(doc, moved) : IO.pure(HashMap<Guid, Seq<(Guid Slot, Guid Target)>>())
             from viewports in Viewports.Edit(doc, new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                 viewport => Shown(viewport).Bind(id => moved.Find(id)).Match(
                     Some: target => Select(viewport, target),
                     None: static () => unitIO),
                 new Redraw.AllViews(Deferred: true))
             from named in NamedViews.Reassigned(doc, moved)
             from objects in when(!overrides.IsEmpty, ObjectEdits.Attributes(doc, new ObjectTarget.Ids(toSeq(overrides.Keys)),
                 found => overrides[found.Id].Map(static held => AttributeSteps.DisplayMode(Some(held.Target), Conversions.Present(held.Slot)))).Map(unit)).As()
             from animation in AnimationSequence.Reassigned(doc, moved)
             select unit).OnMainThread;
    }

    private static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return Optional(mode).Map(static held => held.Id);
    }

    private static IO<Unit> Redrawn => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw())).OnMainThread;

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

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [MATERIALS]

    private static readonly Seq<TextureType> s_slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    private static IO<Unit> Copied(DisplayAttributeMaterial slot, Material material)
        => (from textures in Scopes.Acquired(IO.lift(() => Conversions.Rows(material.GetTextures())))
            from supported in IO.lift(Calls.Each(textures, static (texture, index) =>
                Fault.Unless(s_slotted.Exists(slotted => slotted == texture.TextureType), RhinoReason.Unsupported, texture.TextureType, index)))
            from unique in IO.lift(Conversions.Unique(textures, static texture => texture.TextureType))
            let source = toHashMap(unique.Map(static texture => (texture.TextureType, texture)))
            from colored in IO.lift(() =>
                (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
                (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting))
            from textured in IO.lift(() => Calls.Each(s_slotted, (type, index) => source.Find(type).Match(
                Some: texture => Fault.Unless(slot.SetTexture(texture, type), RhinoReason.Declined, type, index),
                None: () => {
                    using Texture? prior = slot.GetTexture(type);
                    return Fault.Unless(prior is null || slot.RemoveTexture(type), RhinoReason.Declined, type, index);
                })))
            select unit).Bracket();
}
