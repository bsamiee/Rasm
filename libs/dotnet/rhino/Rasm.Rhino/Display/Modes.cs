using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Files;
using Rasm.Rhino.Document.Tables;
using Rasm.Rhino.Objects;
using Rasm.Rhino.Persistence;
using Rasm.Rhino.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.Rhino.Display;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DisplayModeDefinition(string Name, Guid Base) {
    public Seq<Action<DisplayModeDescription>> Edits { get; init; }
    public HashMap<ModeKey, ModeValue> Keys { get; init; }
}

public sealed record DisplayModeSpec(IO<Seq<DisplayModeDefinition>> Modes) {
    public HashMap<string, DisplayModeDefinition> Successors { get; init; }
    public Seq<HostEvent<Unit>> Refreshed { get; init; }
}

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
internal sealed partial class ModeChange {
    public static readonly ModeChange Kept = new(imports: false, records: false);
    public static readonly ModeChange Recorded = new(imports: false, records: true);
    public static readonly ModeChange Imported = new(imports: true, records: true);

    public bool Imports { get; }

    public bool Records { get; }
}

internal sealed record ModePlan(Guid Id, Guid Base, ModeTable Table, ModeTable Owned, ModeChange Change);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

    // --- [REGISTRATION]

    public static IO<Unit> Declared(DisplayModeSpec spec) =>
        from loaded in Reconcile(spec)
        from opened in when(!spec.Successors.IsEmpty, Subscriptions.Watched<DocumentOpenEventArgs>(static (watcher, h) => watcher.EndOpenDocument += h).Documents()
            .Attach(args => IO.lift(() => Conversions.Required(args.Document)).Bind(doc =>
                Reassigned(doc, toHashMap(spec.Successors.AsIterable().Map(static pair => (Uuid.NewNameBased(Session.PlugIn.Id, pair.Key), Id(Session.PlugIn.Id, pair.Value)))))))).As()
        from refreshed in Subscriptions.Merged(spec.Refreshed).Attach(_ => Reconcile(spec).Map(unit))
        select unit;

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec) =>
        from owner in IO.lift(static () => Session.PlugIn.Id)
        from package in IO.lift(FolderPath.Installed(Session.Assembly))
        from modes in spec.Modes
        from present in Products.Acquired(Products.Many(static () => DisplayModeDescription.GetDisplayModes()).OnUiThread())
            .Map(static held => toHashMap(held.Map(static mode => (mode.Id, mode.EnglishName)))).Bracket()
        from bases in Products.Each(modes.Map(static mode => mode.Base).Distinct().Map(static id => BaseKeys(id).Map(table => (id, table))))
        let sources = toHashMap(bases)
        from plans in Products.Each(modes.Map(mode => Planned(Id(owner, mode), mode, sources[mode.Base], package, present)))
        let declared = plans.Map(static plan => plan.Id).Strict()
        let imported = plans.Filter(static plan => plan.Change.Imports).Map(static plan => plan.Id).Strict()
        let candidates = toSeq<(Guid Id, string Name)>(present).Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.Name) && !declared.Exists(id => id == mode.Id))
            .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.Name).Map(successor => Id(owner, successor)))).Strict()
        from retired in (from moved in Products.Each(plans.Filter(static plan => plan.Change.Imports).Map(static plan => Applied(plan.Id, plan.Base, plan.Table)))
                         from recorded in Products.Each(plans.Filter(static plan => plan.Change.Records).Map(static plan => Record(plan.Id, plan.Owned)))
                         from gone in Retired(candidates)
                         select gone).Finally(IO.lift(DisplayModeDescription.SaveDisplayModes).OnUiThread())
        from redrawn in when(!imported.IsEmpty, Redrawn).As()
        from raised in IO.lift(() => Raise((OperatingSystem.IsMacOSVersionAtLeast(27) ? Seq<Guid>() : imported) + retired))
        select imported;

    public static IO<Unit> Update(Seq<Guid> ids, Seq<Action<DisplayModeDescription>> edits, HashMap<ModeKey, ModeValue> keys) =>
        from formatted in IO.lift(() => ModeTable.Of(keys, None))
        from patched in Products.Each(ids.Map(id => OperatingSystem.IsMacOSVersionAtLeast(27)
            ? With(id, staged => NativeUpdate(id, staged, edits, formatted))
            : FileUpdate(id, edits, formatted)))
        from saved in IO.lift(DisplayModeDescription.SaveDisplayModes).OnUiThread()
        from redrawn in when(!ids.IsEmpty, Redrawn).As()
        from raised in when(!OperatingSystem.IsMacOSVersionAtLeast(27), IO.lift(() => Raise(ids))).As()
        select unit;

    [SupportedOSPlatform("macos")]
    private static IO<Unit> NativeUpdate(Guid id, DisplayModeDescription staged, Seq<Action<DisplayModeDescription>> edits, ModeTable formatted) =>
        from before in NativeKeys(staged)
        from pipeline in Pipeline(staged)
        from typed in IO.lift(() => edits.Iter(edit => edit(staged))).OnUiThread()
        from rows in when(!formatted.Rows.IsEmpty, WriteRows(staged, formatted)).As()
        from after in NativeKeys(staged)
        from updated in when(after != before, CommitMode(staged, pipeline)).As()
        from recorded in Recorded(id)
        from stored in Record(id, recorded.IfNone(ModeTable.Empty).With(after.Since(before)).With(formatted))
        select unit;

    private static IO<Unit> FileUpdate(Guid id, Seq<Action<DisplayModeDescription>> edits, ModeTable formatted) =>
        from before in Keys(id)
        from table in edits.IsEmpty ? IO.pure(before) : Edited(id, edits)
        from recorded in Recorded(id)
        let written = table.Since(before).With(formatted)
        from imported in unless(formatted.Rows.IsEmpty, Imported(id, table.With(formatted))).As()
        from marked in Record(id, recorded.IfNone(ModeTable.Empty).With(written))
        select unit;

    private static IO<ModePlan> Planned(Guid id, DisplayModeDefinition mode, ModeTable source, FolderPath package, HashMap<Guid, string> present) =>
        from wanted in IO.lift(() => HashMap<ModeKey, ModeValue>(
                (ModeKey.s_englishName, new ModeValue.Text(mode.Name)), (ModeKey.s_order, new ModeValue.Whole(0)), (ModeKey.s_addToMenu, new ModeValue.Flag(Value: true)))
            .AddOrUpdateRange(Conversions.Present(
                source.Rows.Find(ModeKey.s_order).Bind(ModeValue.Integral).Exists(static order => order < 0), (ModeKey.s_derivedFrom, (ModeValue)new ModeValue.Id(mode.Base))).ToSeq())
            .AddOrUpdateRange(mode.Keys.AsIterable()))
        from formatted in IO.lift(ModeTable.Of(wanted, package))
        from touched in Touched(mode, source)
        from live in present.ContainsKey(id) ? Keys(id).Map(static table => Some(table)) : IO.pure(Option<ModeTable>.None)
        from recorded in Recorded(id)
        let written = touched.With(formatted)
        select new ModePlan(id, mode.Base, source.With(written), written.Owned, live.Match(
            Some: held => held.Holds(written.Owned, wanted, package) ? ModeChange.Recorded : recorded.Exists(held.Covers) ? ModeChange.Imported : ModeChange.Kept,
            None: static () => ModeChange.Imported));

    private static IO<ModeTable> Touched(DisplayModeDefinition mode, ModeTable source) =>
        mode.Edits.IsEmpty ? IO.pure(ModeTable.Empty) : OperatingSystem.IsMacOSVersionAtLeast(27)
            ? With(mode.Base, staged =>
                from rows in WriteRows(staged, source)
                from changed in IO.lift(() => mode.Edits.Iter(edit => edit(staged))).OnUiThread()
                from edited in NativeKeys(staged)
                select edited.Since(source))
            : use(IO.lift(() => Conversions.Required(Conversions.Present(DisplayModeDescription.CopyDisplayMode(mode.Base, Guid.NewGuid().ToString())))),
                    static copy => IO.lift(() => ignore(DisplayModeDescription.DeleteDisplayMode(copy))))
                .Bind(copy => Edited(copy, mode.Edits)).Map(edited => edited.Since(source)).Bracket();

    private static IO<ModeTable> Edited(Guid id, Seq<Action<DisplayModeDescription>> edits) =>
        from updated in With(id, staged => IO.lift(() => {
            edits.Iter(edit => edit(staged));
            return DisplayModeDescription.UpdateDisplayMode(staged, bSave: false);
        })).OnUiThread()
        from edited in Keys(id)
        select edited;

    private static IO<Unit> Applied(Guid id, Guid basis, ModeTable table) =>
        OperatingSystem.IsMacOSVersionAtLeast(27)
            ? IO.lift(() => Optional(DisplayModeDescription.GetDisplayMode(id))).OnUiThread().Bind(live => live.Match(
                Some: staged => use(() => staged).Bind(mode => Patched(mode, table)).Bracket(),
                None: () => With(basis, staged => Added(id, staged, table, persistent: true).Map(unit))))
            : Imported(id, table);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Patched(DisplayModeDescription staged, ModeTable table) =>
        from before in NativeKeys(staged)
        from pipeline in Pipeline(staged)
        from written in WriteRows(staged, table)
        from after in NativeKeys(staged)
        from updated in when(after != before, CommitMode(staged, pipeline)).As()
        select unit;

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Guid> Added(Guid id, DisplayModeDescription staged, ModeTable table, bool persistent) =>
        from written in WriteRows(staged, table)
        from identitySet in IO.lift(() => NativeMethods.rasm_rhino_document_display_mode_identity((void*)NonConstPointer(staged), id, persistent ? (byte)1 : (byte)0).ToFin(id, unit)).OnUiThread()
        from added in IO.lift(() => Conversions.Required(Conversions.Present(DisplayModeDescription.AddDisplayMode(staged)))).OnUiThread()
        from placed in (IO.lift(() => Fault.Unless(added == id, RhinoReason.Mismatched, (id, added)))
            | @catch(error => IO.lift(() => { _ = DisplayModeDescription.DeleteDisplayMode(added); }) >> IO.fail<Unit>(error))).OnUiThread()
        from committed in IO.lift(() => { _ = DisplayModeDescription.UpdateDisplayMode(staged, bSave: false); }).OnUiThread()
        select added;

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Restore(Guid id) =>
        With(id, static staged =>
            from defaults in NativeKeys(staged, factory: true)
            from restored in Patched(staged, defaults)
            from saved in IO.lift(DisplayModeDescription.SaveDisplayModes).OnUiThread()
            from redrawn in Redrawn
            select unit);

    [SupportedOSPlatform("macos")]
    public static IO<T> Temporary<T>(Guid basis, string name, HashMap<ModeKey, ModeValue> keys, Func<Guid, IO<T>> body) =>
        (from rows in IO.lift(() => ModeTable.Of(keys.AddOrUpdate(ModeKey.s_englishName, new ModeValue.Text(name)), None))
         from mode in Products.Acquired(With(basis, staged => Added(Guid.NewGuid(), staged, rows, persistent: false)),
             static id => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(id)).OnUiThread())
         from used in body(mode)
         select used).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> CommitMode(DisplayModeDescription staged, Guid priorPipeline) =>
        from current in Pipeline(staged)
        from accepted in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false)).OnUiThread()
        from reset in when(current != priorPipeline, ResetPipelines).As()
        select unit;

    private static IO<Unit> Imported(Guid id, ModeTable table) =>
        from deleted in IO.lift(() => ignore(DisplayModeDescription.DeleteDisplayMode(id)))
        from imported in Scoped(file =>
            from written in IO.lift(() => File.WriteAllText(file, table.Rendered(id), Encoding.UTF8))
            from read in IO.lift(Conversions.Required(Conversions.Present(DisplayModeDescription.ImportFromFile(file, interactive: false))))
            select unit)
        select imported;

    private static IO<Seq<Guid>> Retired(Seq<(Guid Id, Option<Guid> Successor)> candidates) =>
        from unedited in Products.Each(candidates.Map(static mode =>
            from live in Keys(mode.Id)
            from recorded in Recorded(mode.Id)
            select Conversions.Present(recorded.Exists(live.Covers), (mode.Id, Successor: mode.Successor || live.Rows.Find(ModeKey.s_derivedFrom).Bind(parseGuid)))))
        let retired = unedited.Somes()
        from moves in IO.lift(retired.Traverse(static mode => Conversions.Required(mode.Successor).Map(target => (mode.Id, target))).As())
        from moved in Reassigned(toHashMap(moves))
        from deleted in Products.Each(retired.Map(static mode =>
            from removed in Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(mode.Id)).OnUiThread()
            from forgotten in SettingsNode.Options.Child("DisplayAttributesManager").Delete(mode.Id.ToString("D"))
            from unrecorded in Stored(mode.Id).Write(None)
            select unit))
        select retired.Map(static mode => mode.Id).Strict();

    // --- [RECORDS]

    private static Preference<Option<string>> Stored(Guid id) =>
        Preference.Setting(SettingsNode.Current.Child(nameof(DisplayModes)), id.ToString("D"), hidden: true);

    private static IO<Option<ModeTable>> Recorded(Guid id) => Stored(id).Read.Map(static text => text.Map(ModeTable.Read));

    private static IO<Unit> Record(Guid id, ModeTable owned) => Keys(id).Bind(live => Stored(id).Write(live.Restricted(owned).Owned.Serialized));

    // --- [FILES]

    public static IO<ModeTable> Keys(Guid id) =>
        OperatingSystem.IsMacOSVersionAtLeast(27) ? With(id, static mode => NativeKeys(mode)) : FileKeys(id);

    private static IO<ModeTable> BaseKeys(Guid id) =>
        OperatingSystem.IsMacOSVersionAtLeast(27)
            ? With(id, static mode => NativeKeys(mode, factory: true)
                | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Missing,
                    NativeKeys(mode)))
            : FileKeys(id);

    private static IO<ModeTable> FileKeys(Guid id) =>
        With(id, static mode => Scoped(file =>
            from exported in Products.Accepted(() => DisplayModeDescription.ExportToFile(mode, file))
            from table in IO.lift(() => ModeTable.Parse(File.ReadAllText(file)))
            select table));

    private static IO<T> Scoped<T>(Func<OutputPath, IO<T>> body) =>
        IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => OutputPath.Of(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Finally(IO.lift(() => folder.Delete(recursive: true))));

    // --- [PROFILES]

    [SupportedOSPlatform("macos")]
    private static unsafe IO<ModeTable> NativeKeys(DisplayModeDescription mode, bool factory = false) =>
        IO.lift(() => DocumentRows.Read<ModeTable>(mode.Id, context => {
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_rows_read((void*)ConstPointer(mode), factory ? (byte)1 : (byte)0, (void*)context, &ReceiveRows);
            GC.KeepAlive(mode);
            return status;
        })).OnUiThread();

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void ReceiveRows(void* context, rasm_rhino_mode_row* rows, nuint count) =>
        DocumentRows.Receive(context, () => new ModeTable(toHashMap(toSeq(new ReadOnlySpan<rasm_rhino_mode_row>(rows, checked((int)count)).ToArray())
            .Map(static row => (new ModeKey(Conversions.Present(DocumentRows.Text(row.section)), DocumentRows.Text(row.key)), DocumentRows.Text(row.value))))));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Unit> WriteRows(DisplayModeDescription mode, ModeTable table) =>
        IO.lift(() => {
            ModeRow[] rows = table.Ordered;
            string characters = string.Concat(rows.SelectMany(static row => new[] { row.Section, row.Name, row.Value }));
            fixed (char* start = characters) {
                nint units = (nint)start;
                rasm_rhino_mode_row[] values = [.. rows.Zip(toSeq(rows).Scan(0, static (offset, row) => offset + (row.Section?.Length ?? 0) + row.Name.Length + row.Value.Length),
                    (row, offset) => Encoded(row, (char*)units + offset))];
                fixed (rasm_rhino_mode_row* pinned = values) {
                    rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_rows_write((void*)NonConstPointer(mode), pinned, (nuint)values.Length);
                    GC.KeepAlive(mode);
                    return status.ToFin(mode.Id, unit);
                }
            }
        }).OnUiThread();

    private static unsafe rasm_rhino_mode_row Encoded(ModeRow row, char* units) {
        int section = row.Section?.Length ?? 0;
        int key = row.Name.Length;
        return new() {
            section = new() { units = (ushort*)units, count = (nuint)section },
            key = new() { units = (ushort*)(units + section), count = (nuint)key },
            value = new() { units = (ushort*)(units + section + key), count = (nuint)row.Value.Length },
        };
    }

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Guid> Pipeline(DisplayModeDescription mode) =>
        IO.lift(() => {
            Guid id = default;
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_pipeline((void*)ConstPointer(mode), &id);
            GC.KeepAlive(mode);
            return status.ToFin(mode.Id, id);
        }).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> ResetPipelines =>
        IO.lift(static () => Products.Each(Conversions.Rows(RhinoDoc.OpenDocuments()), static (doc, _) =>
            NativeMethods.rasm_rhino_document_display_mode_reset_pipelines(doc.RuntimeSerialNumber).ToFin(doc.RuntimeSerialNumber, unit)).Map(static _ => unit)).OnUiThread();

    private static IO<Unit> Redrawn =>
        IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw())).OnUiThread();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(DisplayModeDescription mode);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint NonConstPointer(DisplayModeDescription mode);

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves) =>
        IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())).Bind(documents => Products.Each(documents.Map(doc => Reassigned(doc, moves)))).Map(unit);

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves) =>
        moves.Filter(static (source, target) => source != target) switch {
            var moved =>
                from overrides in !moved.IsEmpty && OperatingSystem.IsMacOSVersionAtLeast(27)
                    ? Overrides(doc, moved)
                    : IO.pure(HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>())
                from written in Products.Each(Seq(
                    Viewports.Edit(
                        doc,
                        new ViewportSet.Every(ViewTypeFilter.All, Details: true),
                        viewport => Shown(viewport).Bind(id => moves.Find(id)).Match(
                            Some: target => With(target, mode => IO.lift(() => { viewport.DisplayMode = mode; })),
                            None: static () => IO.pure(unit)),
                        new RedrawPolicy.AllViews(Deferred: true)).Map(unit),
                    when(!moved.IsEmpty, Products.Each(Seq(
                        NamedViews.Reassigned(doc, moved),
                        AttributeEdits.Modify(doc, toSeq(overrides.Values).Map(static row => row.Found), found => [Rows.Write<ObjectAttributes>(staged =>
                                Products.Each(overrides[found.Id].Rows.Map(held => DisplayModeRule.SetDisplayModeOverride(staged, held.Slot, held.Target))).Map(unit)).Write],
                            quiet: true).Map(unit),
                        Animations.Reassigned(doc, moved))).Map(unit)).As()))
                select unit,
        };

    [SupportedOSPlatform("macos")]
    private static IO<HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>> Overrides(RhinoDoc doc, HashMap<Guid, Guid> moved) =>
        from candidates in new ObjectTarget.Lookup(static table => table.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
            .Objects(doc)
        from current in DisplayModeRule.DisplayMaterialRefs(doc, candidates.Map(static found => found.Id))
        let overridden = candidates.Map(found => (Found: found, Rows:
            toSeq<(Guid Slot, Guid Mode)>(current.Find(found.Id).IfNone(HashMap<Guid, Guid>()))
                .Choose(row => moved.Find(row.Mode).Map(target => (row.Slot, Target: target))).Strict()))
        select toHashMap(overridden.Filter(static row => !row.Rows.IsEmpty).Map(static row => (row.Found.Id, row)));

    private static Option<Guid> Shown(RhinoViewport viewport) {
        using DisplayModeDescription? mode = viewport.DisplayMode;
        return Optional(mode).Map(static held => held.Id);
    }

    // --- [SIGNALS]

    private static readonly Atom<Option<Guid>> s_raised = Atom(Option<Guid>.None);

    private static readonly HostEvent<DisplayModeChangedEventArgs> s_displayModeChanged =
        Subscriptions.Inline<DisplayModeChangedEventArgs>(static h => DisplayPipeline.DisplayModeChanged += h, static h => DisplayPipeline.DisplayModeChanged -= h);

    public static HostEvent<Guid> Changed { get; } = Subscriptions.Merged(
        Subscriptions.Changed(s_raised).Choose(identity),
        s_displayModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId)));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        s_displayModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documents(static args => args.RhinoDoc);

    private static bool Switched(DisplayModeChangedEventArgs args) =>
        Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [TABLES]

    public static IO<TValue> With<TValue>(Guid id, Func<DisplayModeDescription, IO<TValue>> body) =>
        use(Products.Of(() => DisplayModeDescription.GetDisplayMode(id)).OnUiThread()).Bind(body).Bracket();

    // --- [MATERIALS]

    private static readonly Seq<TextureType> s_slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    public static Fin<Unit> CopyFrom(DisplayAttributeMaterial slot, Material material) =>
        Conversions.Rows(material.GetTextures()) switch {
            var textures => Products.Each(textures, static (texture, index) => Fault.Unless(s_slotted.Exists(type => type == texture.TextureType), RhinoReason.Unsupported, texture.TextureType, index))
                .Bind(_ => Copied(slot, material, textures)),
        };

    private static Fin<Unit> Copied(DisplayAttributeMaterial slot, Material material, Seq<Texture> textures) {
        (slot.Diffuse, slot.Emission, slot.Shine, slot.Transparency, slot.IndexOfRefraction, slot.Reflectivity, slot.DisableLighting) =
            (material.DiffuseColor, material.EmissionColor, material.Shine, material.Transparency, material.IndexOfRefraction, material.Reflectivity, material.DisableLighting);
        return Products.Each(s_slotted, (type, index) => textures.Find(texture => texture.TextureType == type).Match(
            Some: texture => Fault.Unless(slot.SetTexture(texture, type), RhinoReason.Declined, type, index),
            None: () => ignore(slot.RemoveTexture(type)))).Map(static _ => unit);
    }
}
