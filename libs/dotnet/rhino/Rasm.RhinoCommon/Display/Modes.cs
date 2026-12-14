using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Text;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Objects;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using UUIDNext;

namespace Rasm.RhinoCommon.Display;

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

internal sealed record ModePlan(Guid Id, Guid Base, ModeTable Table, ModeTable Owned, HashMap<ModeKey, ModeValue> Requested, ModeChange Change);

internal sealed record ModeStore(
    Func<Guid, IO<ModeTable>> Keys,
    Func<Guid, IO<ModeTable>> BaseKeys,
    Func<Guid, ModeTable, Seq<Action<DisplayModeDescription>>, IO<ModeTable>> Edited,
    Func<ModePlan, FolderPath, IO<Unit>> Apply,
    Func<Guid, Seq<Action<DisplayModeDescription>>, ModeTable, HashMap<ModeKey, ModeValue>, IO<bool>> Update,
    Func<RhinoDoc, HashMap<Guid, Guid>, IO<HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>>> Overrides,
    Func<Seq<Guid>, Unit> Imported);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DisplayModes {

    // --- [STORES]

    private static ModeStore Files { get; } = new(
        FileKeys, FileKeys, FileEdited,
        static (plan, package) => Imported(plan.Id, plan.Table, plan.Requested, package).Map(unit),
        FileUpdate,
        static (_, _) => IO.pure(HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>()),
        Raise);

    [SupportedOSPlatform("macos")]
    private static ModeStore Live { get; } = new(
        static id => With(id, static mode => NativeKeys(mode)), NativeBaseKeys, NativeEdited, NativeApplied, NativeUpdate, Overrides, static _ => unit);

    private static ModeStore Store { get; } = OperatingSystem.IsMacOSVersionAtLeast(27) ? Live : Files;

    // --- [IDENTITY]

    public static Guid Id(Guid owner, DisplayModeDefinition mode) => Uuid.NewNameBased(owner, mode.Name);

    // --- [REGISTRATION]

    public static IO<Unit> Declared(DisplayModeSpec spec)
        => from loaded in Reconcile(spec)
           from opened in when(!spec.Successors.IsEmpty, Subscriptions.Watched<DocumentOpenEventArgs>(static (watcher, h) => watcher.EndOpenDocument += h).Documents()
               .Attach(args => IO.lift(() => Conversions.Required(args.Document)).Bind(doc =>
                   Reassigned(doc, toHashMap(spec.Successors.AsIterable().Map(static pair => (Uuid.NewNameBased(Session.PlugIn.Id, pair.Key), Id(Session.PlugIn.Id, pair.Value)))))))).As()
           from refreshed in Subscriptions.Merged(spec.Refreshed).Attach(_ => Reconcile(spec).Map(unit))
           select unit;

    // --- [RECONCILIATION]

    public static IO<Seq<Guid>> Reconcile(DisplayModeSpec spec)
        => from owner in IO.lift(static () => Session.PlugIn.Id)
           from package in IO.lift(FolderPath.Installed(Session.Assembly))
           from modes in spec.Modes
           from present in Products.Acquired(Products.Many(static () => DisplayModeDescription.GetDisplayModes()).OnUiThread())
               .Map(static held => toHashMap(held.Map(static mode => (mode.Id, mode.EnglishName)))).Bracket()
           from bases in Products.Each(modes.Map(static mode => mode.Base).Distinct().Map(static id => Store.BaseKeys(id).Map(table => (id, table))))
           let sources = toHashMap(bases)
           from plans in Products.Each(modes.Map(mode => Planned(Id(owner, mode), mode, sources[mode.Base], package, present)))
           let declared = toHashSet(plans.Map(static plan => plan.Id))
           let importing = plans.Filter(static plan => plan.Change.Imports).Strict()
           let imported = importing.Map(static plan => plan.Id).Strict()
           let candidates = toSeq<(Guid Id, string Name)>(present).Filter(mode => mode.Id == Uuid.NewNameBased(owner, mode.Name) && !declared.Contains(mode.Id))
               .Map(mode => (mode.Id, Successor: spec.Successors.Find(mode.Name).Map(successor => Id(owner, successor)))).Strict()
           from retired in (from moved in Products.Each(importing.Map(plan => Store.Apply(plan, package)))
                            from recorded in Products.Each(plans.Filter(static plan => plan.Change.Records).Map(static plan => Record(plan.Id, plan.Owned)))
                            from gone in Retired(candidates)
                            select gone).Finally(IO.lift(DisplayModeDescription.SaveDisplayModes).OnUiThread())
           from redrawn in when(!imported.IsEmpty, Redrawn).As()
           from raised in IO.lift(() => (Store.Imported(imported), Raise(retired)))
           select imported;

    public static IO<Unit> Update(Seq<Guid> ids, Seq<Action<DisplayModeDescription>> edits, HashMap<ModeKey, ModeValue> keys)
        => (from formatted in IO.lift(() => ModeTable.Of(keys, None))
            from patched in Products.Each(ids.Distinct().Map(id => Store.Update(id, edits, formatted, keys).Map(changed => Conversions.Present(changed, id))))
            let changedIds = patched.Somes()
            from saved in IO.lift(DisplayModeDescription.SaveDisplayModes)
            from redrawn in when(!changedIds.IsEmpty, Redrawn).As()
            from raised in when(!formatted.Rows.IsEmpty, IO.lift(() => Store.Imported(changedIds))).As()
            select unit).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<bool> NativeUpdate(Guid id, Seq<Action<DisplayModeDescription>> edits, ModeTable formatted, HashMap<ModeKey, ModeValue> keys)
        => from patch in With(id, staged => Patched(staged, edits, formatted, keys, None))
           from recorded in Recorded(id)
           from stored in Record(id, recorded.IfNone(ModeTable.Unconfigured).With(patch.After.Since(patch.Before)).With(formatted))
           select patch.After != patch.Before;

    private static IO<bool> FileUpdate(Guid id, Seq<Action<DisplayModeDescription>> edits, ModeTable formatted, HashMap<ModeKey, ModeValue> keys)
        => from before in Keys(id)
           from after in formatted.Rows.IsEmpty
               ? edits.IsEmpty ? IO.pure(before) : Edited(id, edits)
               : (edits.IsEmpty ? IO.pure(before) : FileEdited(id, before, edits)).Bind(typed => Imported(id, typed.With(formatted), keys, None))
           from recorded in Recorded(id)
           from marked in Record(id, recorded.IfNone(ModeTable.Unconfigured).With(after.Since(before)).With(formatted))
           select after != before;

    private static IO<ModePlan> Planned(Guid id, DisplayModeDefinition mode, ModeTable source, FolderPath package, HashMap<Guid, string> present)
        => from wanted in IO.lift(() => HashMap<ModeKey, ModeValue>(
                (ModeKey.s_englishName, new ModeValue.Text(mode.Name)), (ModeKey.s_order, new ModeValue.Whole(0)), (ModeKey.s_addToMenu, new ModeValue.Flag(Value: true)))
            .AddOrUpdateRange(Conversions.Present(
                source.Rows.Find(ModeKey.s_order).Bind(ModeValue.Integral).Exists(static order => order < 0), (ModeKey.s_derivedFrom, (ModeValue)new ModeValue.Id(mode.Base))).ToSeq())
            .AddOrUpdateRange(mode.Keys.AsIterable()))
           from formatted in IO.lift(ModeTable.Of(wanted, package))
           from touched in mode.Edits.IsEmpty ? IO.pure(ModeTable.Unconfigured) : Store.Edited(mode.Base, source, mode.Edits).Map(edited => edited.Since(source))
           from live in present.ContainsKey(id) ? Keys(id).Map(static table => Some(table)) : IO.pure(Option<ModeTable>.None)
           from recorded in Recorded(id)
           let written = touched.With(formatted)
           select new ModePlan(id, mode.Base, source.With(written), written.Owned, wanted, live.Match(
               Some: held => held.Holds(written, wanted, package) ? ModeChange.Recorded : recorded.Exists(held.Covers) ? ModeChange.Imported : ModeChange.Kept,
               None: static () => ModeChange.Imported));

    [SupportedOSPlatform("macos")]
    private static IO<ModeTable> NativeEdited(Guid id, ModeTable before, Seq<Action<DisplayModeDescription>> edits)
        => With(id, staged =>
            from rows in WriteRows(staged, before)
            from changed in IO.lift(() => edits.Iter(edit => edit(staged))).OnUiThread()
            from edited in NativeKeys(staged)
            select edited);

    private static IO<ModeTable> Edited(Guid id, Seq<Action<DisplayModeDescription>> edits, Option<string> name = default)
        => With(id, staged => Products.Accepted(() => {
            name.Iter(held => staged.EnglishName = held);
            edits.Iter(edit => edit(staged));
            return DisplayModeDescription.UpdateDisplayMode(staged, bSave: false);
        })).OnUiThread().Bind(_ => Keys(id));

    private static IO<ModeTable> FileEdited(Guid id, ModeTable before, Seq<Action<DisplayModeDescription>> edits)
        => (from copy in Products.Acquired(IO.lift(() => Conversions.Present(DisplayModeDescription.CopyDisplayMode(id, Guid.NewGuid().ToString("D")))
                 .ToFin(Fault.Of(RhinoReason.Declined, id))), static copy => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(copy)))
            from original in FileKeys(copy)
            from edited in Edited(copy, edits, before.Rows.Find(ModeKey.s_englishName))
            let merged = before.With(edited.Since(original))
            select new ModeTable(merged.Rows.AddOrUpdateRange(edited.Rows.Find(ModeKey.s_englishName).Map(static name => (ModeKey.s_englishName, name)).ToSeq()))).Bracket().OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> NativeApplied(ModePlan plan, FolderPath package)
        => IO.lift(() => Optional(DisplayModeDescription.GetDisplayMode(plan.Id))).OnUiThread().Bind(live => live.Match(
            Some: staged => use(() => staged).Bind(mode => Patched(mode, [], plan.Table, plan.Requested, package)).Map(unit).Bracket(),
            None: () => With(plan.Base, staged => Added(plan.Id, staged, plan.Table, plan.Requested, package, persistent: true).Map(unit))));

    [SupportedOSPlatform("macos")]
    private static IO<(ModeTable Before, ModeTable After)> Patched(
        DisplayModeDescription staged, Seq<Action<DisplayModeDescription>> edits, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => from before in NativeKeys(staged)
           from pipeline in Pipeline(staged)
           from typed in edits.IsEmpty ? IO.pure(before)
               : IO.lift(() => edits.Iter(edit => edit(staged))).OnUiThread() >> NativeKeys(staged)
           from after in StagedRows(staged, typed, table, keys, package)
           from updated in when(after != before, CommitMode(staged, pipeline)).As()
           select (before, after);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Guid> Added(
        Guid id, DisplayModeDescription staged, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package, bool persistent)
        => (from before in NativeKeys(staged)
            from written in StagedRows(staged, before, table, keys, package)
            from identitySet in IO.lift(() => {
                rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_identity((void*)NonConstPointer(staged), id, persistent ? (byte)1 : (byte)0);
                GC.KeepAlive(staged);
                return status.ToFin(id, unit);
            })
            from registered in IO.lift(() => DisplayModeDescription.AddDisplayMode(staged))
            from added in IO.lift(Conversions.Required(Conversions.Present(registered), subject: id))
            from placed in (from matched in IO.lift(Fault.Unless(added == id, RhinoReason.Mismatched, (id, added)))
                            from updated in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false))
                            from live in Keys(added)
                            from verified in IO.lift(Fault.Unless(live == written, RhinoReason.Mismatched, id))
                            select added)
                .Catch(error => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(added))
                    .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<Guid>(error))
            select placed).OnUiThread().Uninterruptible();

    [SupportedOSPlatform("macos")]
    public static IO<Unit> Restore(Guid id)
        => With(id, static staged =>
            from defaults in NativeKeys(staged, factory: true)
            from restored in Patched(staged, [], defaults, HashMap<ModeKey, ModeValue>(), None)
            from saved in IO.lift(DisplayModeDescription.SaveDisplayModes).OnUiThread()
            from redrawn in Redrawn
            select unit);

    [SupportedOSPlatform("macos")]
    public static IO<T> Temporary<T>(Guid basis, string name, HashMap<ModeKey, ModeValue> keys, Func<Guid, IO<T>> body)
        => (from requested in IO.pure(keys.AddOrUpdate(ModeKey.s_englishName, new ModeValue.Text(name)))
            from rows in IO.lift(ModeTable.Of(requested, None))
            from mode in Products.Acquired(With(basis, staged => Added(Guid.NewGuid(), staged, rows, requested, None, persistent: false)),
                static id => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(id)).OnUiThread())
            from used in body(mode)
            select used).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> CommitMode(DisplayModeDescription staged, Guid priorPipeline)
        => from current in Pipeline(staged)
           from accepted in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false)).OnUiThread()
           from reset in when(current != priorPipeline, ResetPipelines).As()
           select unit;

    private static IO<Seq<Guid>> Retired(Seq<(Guid Id, Option<Guid> Successor)> candidates)
        => from unedited in Products.Each(candidates.Map(static mode =>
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

    private static Preference<Option<string>> Stored(Guid id)
        => Preference.Stored<string>(SettingsNode.Current.Child(nameof(DisplayModes)), id.ToString("D"), hidden: true);

    private static IO<Option<ModeTable>> Recorded(Guid id) => Stored(id).Read.Bind(static text => IO.lift(text.Traverse(ModeTable.Read).As()));

    private static IO<Unit> Record(Guid id, ModeTable owned) => Keys(id).Bind(live => Stored(id).Write(live.Restricted(owned).Owned.Serialized));

    // --- [FILES]

    public static IO<ModeTable> Keys(Guid id) => Store.Keys(id);

    private static IO<ModeTable> FileKeys(Guid id)
        => With(id, static mode => Scoped(file => FileExported(mode, file))).OnUiThread();

    private static IO<ModeTable> FileExported(DisplayModeDescription mode, OutputPath file)
        => Products.Accepted(() => DisplayModeDescription.ExportToFile(mode, file)).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file))));

    private static IO<ModeTable> Imported(Guid id, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package) {
        IO<ModeTable> Apply(OutputPath file, ModeTable staged)
            => from loaded in FileLoaded(file, id)
               from applied in FileKeys(id)
               from accepted in IO.lift(applied.Verify(id, keys, package))
               from matched in IO.lift(Fault.Unless(applied.Restricted(table) == staged.Restricted(table), RhinoReason.Mismatched, id))
               select applied;

        IO<ModeTable> Commit(OutputPath file, ModeTable staged) => Scoped(backup =>
            (from live in Products.Acquired(Products.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
             from saved in FileSaved(live, backup)
             from result in saved.Exists(prior => prior == staged) ? IO.pure(staged)
                 : Apply(file, staged).Catch(error =>
                     FileRestored(id, backup, saved).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<ModeTable>(error)).As().Uninterruptible()
             select result).Bracket());

        return Scoped(file =>
            from preview in IO.lift(Guid.NewGuid)
            from prepared in FilePrepared(file, preview, table)
            from staged in Products.Acquired(FileLoaded(file, preview), static temporary => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(temporary)))
                .Bind(FileKeys).Bracket()
            from verified in IO.lift(staged.Verify(id, keys, package))
            from rendered in FilePrepared(file, id, table)
            from committed in Commit(file, staged)
            select committed).OnUiThread();
    }

    private static IO<Unit> FilePrepared(OutputPath file, Guid id, ModeTable table)
        => from text in IO.lift(() => table.Rendered(id))
           from serializable in IO.lift(Fault.Unless(ModeTable.Parse(text) == table, RhinoReason.Invalid, id))
           from written in IO.lift(() => File.WriteAllText(file, text, Encoding.UTF8))
           select written;

    private static IO<Guid> FileLoaded(OutputPath file, Guid expected)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file, interactive: false)).ToFin(Fault.Of(RhinoReason.Declined, expected)))
           from matched in IO.lift(Fault.Unless(imported == expected, RhinoReason.Mismatched, (expected, imported)))
           select imported;

    private static IO<Option<ModeTable>> FileSaved(Option<DisplayModeDescription> live, OutputPath backup)
        => live.Traverse(mode => FileExported(mode, backup)).As();

    private static IO<Unit> FileRestored(Guid id, OutputPath backup, Option<ModeTable> saved)
        => saved.Match(
            Some: prior => FileKeys(id).Map(current => current == prior).Catch(static _ => IO.pure(value: false)).As()
                .Bind(unchanged => when(!unchanged,
                    from restored in FileLoaded(backup, id)
                    from rows in FileKeys(id)
                    from accepted in IO.lift(Fault.Unless(rows == prior, RhinoReason.Mismatched, id))
                    select accepted).As()),
            None: () => Products.Acquired(Products.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
                .Bind(found => when(found.IsSome, Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(id))).As()).Bracket());

    private static IO<T> Scoped<T>(Func<OutputPath, IO<T>> body)
        => IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => OutputPath.Of(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Finally(IO.lift(() => folder.Delete(recursive: true))));

    // --- [PROFILES]

    [SupportedOSPlatform("macos")]
    private static IO<ModeTable> NativeBaseKeys(Guid id)
        => With(id, static mode => NativeKeys(mode, factory: true)
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Missing,
                NativeKeys(mode)));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<ModeTable> NativeKeys(DisplayModeDescription mode, bool factory = false)
        => IO.lift(() => NativeRows.Read<rasm_rhino_mode_row, (ModeKey Key, string Value)>(
            mode.Id, static row => (new ModeKey(Conversions.Present(NativeRows.Text(row.section)), NativeRows.Text(row.key)), NativeRows.Text(row.value)), context => {
                rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_rows_read((void*)ConstPointer(mode), factory ? (byte)1 : (byte)0, (void*)context, &NativeRows.Delivered);
                GC.KeepAlive(mode);
                return status;
            }).Map(static rows => new ModeTable(toHashMap(rows)))).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<ModeTable> StagedRows(
        DisplayModeDescription mode, ModeTable current, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => from canonical in table.Rows.IsEmpty ? IO.pure(current) : WriteRows(mode, current.With(table)) >> NativeKeys(mode)
           from verified in IO.lift(canonical.Verify(mode.Id, keys, package))
           select canonical;

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Unit> WriteRows(DisplayModeDescription mode, ModeTable table)
        => IO.lift(() => {
            ModeRow[] rows = table.Ordered;
            string characters = string.Concat(rows.Select(static row => row.Section + row.Name + row.Value));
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
    private static unsafe IO<Guid> Pipeline(DisplayModeDescription mode)
        => IO.lift(() => {
            Guid id = default;
            rasm_rhino_status status = NativeMethods.rasm_rhino_document_display_mode_pipeline((void*)ConstPointer(mode), &id);
            GC.KeepAlive(mode);
            return status.ToFin(mode.Id, id);
        }).OnUiThread();

    [SupportedOSPlatform("macos")]
    private static IO<Unit> ResetPipelines
        => IO.lift(static () => Products.Each(Conversions.Rows(RhinoDoc.OpenDocuments()), static (doc, _) =>
            NativeMethods.rasm_rhino_document_display_mode_reset_pipelines(doc.RuntimeSerialNumber).ToFin(doc.RuntimeSerialNumber, unit)).Map(static _ => unit)).OnUiThread();

    private static IO<Unit> Redrawn
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments()).Iter(static doc => doc.Views.Redraw())).OnUiThread();

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(DisplayModeDescription mode);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint NonConstPointer(DisplayModeDescription mode);

    // --- [HOLDERS]

    private static IO<Unit> Reassigned(HashMap<Guid, Guid> moves)
        => IO.lift(static () => Conversions.Rows(RhinoDoc.OpenDocuments())).Bind(documents => Products.Each(documents.Map(doc => Reassigned(doc, moves)))).Map(unit);

    private static IO<Unit> Reassigned(RhinoDoc doc, HashMap<Guid, Guid> moves)
        => moves.Filter(static (source, target) => source != target) switch {
            var moved =>
                from overrides in moved.IsEmpty ? IO.pure(HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>()) : Store.Overrides(doc, moved)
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
                        AttributeEdits.Modify(doc, toSeq(overrides.Values).Map(static row => row.Found), found => [Step.Write<ObjectAttributes>(staged =>
                                Products.Each(overrides[found.Id].Rows.Map(held => DisplayModeRule.SetDisplayModeOverride(staged, held.Slot, held.Target))).Map(unit))],
                            quiet: true).Map(unit),
                        Animations.Reassigned(doc, moved))).Map(unit)).As()))
                select unit,
        };

    [SupportedOSPlatform("macos")]
    private static IO<HashMap<Guid, (RhinoObject Found, Seq<(Guid Slot, Guid Target)> Rows)>> Overrides(RhinoDoc doc, HashMap<Guid, Guid> moved)
        => from candidates in new ObjectTarget.Lookup(static table => table.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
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
        Subscriptions.On<DisplayModeChangedEventArgs>(static h => DisplayPipeline.DisplayModeChanged += h, static h => DisplayPipeline.DisplayModeChanged -= h);

    public static HostEvent<Guid> Changed { get; } = Subscriptions.Merged(
        Subscriptions.Changed(s_raised).Choose(identity),
        s_displayModeChanged.Choose(static args => Conversions.Present(!Switched(args), args.ChangedDisplayModeId)));

    public static DocumentEvent<DisplayModeChangedEventArgs> Switches { get; } =
        s_displayModeChanged.Choose(static args => Conversions.Present(Switched(args), args)).Documents(static args => args.RhinoDoc);

    private static bool Switched(DisplayModeChangedEventArgs args)
        => Optional(args.Viewport).Exists(viewport => args.OldDisplayModeId != args.ChangedDisplayModeId && Shown(viewport) == Some(args.ChangedDisplayModeId));

    private static Unit Raise(Seq<Guid> ids) => ids.Iter(static id => ignore(s_raised.Swap(_ => Some(id))));

    // --- [TABLES]

    public static IO<TValue> With<TValue>(Guid id, Func<DisplayModeDescription, IO<TValue>> body)
        => use(Products.Of(() => DisplayModeDescription.GetDisplayMode(id)).OnUiThread()).Bind(body).Bracket();

    // --- [MATERIALS]

    private static readonly Seq<TextureType> s_slotted = [TextureType.Bitmap, TextureType.Emap, TextureType.Transparency];

    public static Fin<Unit> CopyFrom(DisplayAttributeMaterial slot, Material material)
        => Conversions.Rows(material.GetTextures()) switch {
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
