using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ModeChange {
    public static readonly ModeChange Kept = new(imports: false, records: false);
    public static readonly ModeChange Recorded = new(imports: false, records: true);
    public static readonly ModeChange Imported = new(imports: true, records: true);

    public bool Imports { get; }

    public bool Records { get; }
}

internal sealed record ModePlan(Guid Id, Guid Base, ModeTable Table, ModeTable Owned, HashMap<ModeKey, ModeValue> Requested, ModeChange Change);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed record ModeStore(
    Func<Guid, IO<ModeTable>> Keys,
    Func<Guid, IO<ModeTable>> BaseKeys,
    Func<Guid, ModeTable, Seq<Step<DisplayModeDescription>>, IO<ModeTable>> Edited,
    Func<ModePlan, FolderPath, IO<Unit>> Apply,
    Func<Guid, Seq<Step<DisplayModeDescription>>, ModeTable, HashMap<ModeKey, ModeValue>, IO<bool>> Update,
    Func<RhinoDoc, HashMap<Guid, Guid>, IO<HashMap<Guid, Seq<(Guid Slot, Guid Target)>>>> Overrides,
    Func<Guid, IO<Unit>> Restore,
    Func<Guid, ModeTable, HashMap<ModeKey, ModeValue>, Seq<Step<DisplayModeDescription>>, IO<Guid>> Added,
    Func<Seq<Guid>, Unit> Imported) {

    // --- [STORES]

    internal static ModeStore Current => Native.Available ? Live : Files;

    private static ModeStore Files { get; } = new(
        FileKeys,
        FileKeys,
        FileEdited,
        static (plan, package) => FileImported(plan.Id, plan.Table, plan.Requested, package).Map(static _ => unit),
        FileUpdate,
        static (_, _) => IO.pure(HashMap<Guid, Seq<(Guid Slot, Guid Target)>>()),
        static id => IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, id)),
        static (basis, _, _, _) => IO.fail<Guid>(Fault.Of(RhinoReason.Unavailable, basis)),
        DisplayModes.Raise);

    private static ModeStore Live { get; } = new(
        static id => DisplayModes.With(id, static mode => NativeKeys(mode)),
        NativeBaseKeys,
        NativeEdited,
        NativeApplied,
        NativeUpdate,
        NativeOverrides,
        NativeRestore,
        static (basis, table, keys, steps) => DisplayModes.With(basis, staged =>
            EditStage.InPlace<DisplayModeDescription>().Apply(staged, steps).OnMainThread >> Added(Guid.NewGuid(), staged, table, keys, None, persistent: false)),
        static _ => unit);

    // --- [UPDATES]

    private static IO<bool> NativeUpdate(Guid id, Seq<Step<DisplayModeDescription>> steps, ModeTable formatted, HashMap<ModeKey, ModeValue> keys)
        => from patch in DisplayModes.With(id, staged => Patched(staged, steps, formatted, keys, None))
           from recorded in DisplayModes.Recorded(id)
           from stored in DisplayModes.Record(id, recorded.IfNone(ModeTable.Unconfigured).With(patch.After.Since(patch.Before)).With(formatted))
           select patch.After != patch.Before;

    private static IO<bool> FileUpdate(Guid id, Seq<Step<DisplayModeDescription>> steps, ModeTable formatted, HashMap<ModeKey, ModeValue> keys)
        => from before in FileKeys(id)
           from after in (formatted.Rows.IsEmpty, steps.IsEmpty) switch {
               (true, true) => IO.pure(before),
               (true, false) => Edited(id, steps),
               (false, true) => FileImported(id, before.With(formatted), keys, None),
               (false, false) => FileEdited(id, before, steps).Bind(typed => FileImported(id, typed.With(formatted), keys, None)),
           }
           from recorded in DisplayModes.Recorded(id)
           from marked in DisplayModes.Record(id, recorded.IfNone(ModeTable.Unconfigured).With(after.Since(before)).With(formatted))
           select after != before;

    private static IO<ModeTable> NativeEdited(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps)
        => DisplayModes.With(id, staged =>
            from rows in WriteRows(staged, before)
            from changed in EditStage.InPlace<DisplayModeDescription>().Apply(staged, steps).OnMainThread
            from edited in NativeKeys(staged)
            select edited);

    private static IO<ModeTable> Edited(Guid id, Seq<Step<DisplayModeDescription>> steps, Option<string> name = default)
        => DisplayModes.With(id, staged =>
                from named in IO.lift(() => name.Iter(held => staged.EnglishName = held))
                from edited in EditStage.InPlace<DisplayModeDescription>().Apply(staged, steps)
                from updated in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false))
                select unit)
            .OnMainThread
            .Bind(_ => FileKeys(id));

    private static IO<ModeTable> FileEdited(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps)
        => (from copy in Products.Acquired(
                IO.lift(() => Conversions.Present(DisplayModeDescription.CopyDisplayMode(id, Guid.NewGuid().ToString("D"))).ToFin(Fault.Of(RhinoReason.Declined, id))),
                static copy => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(copy)))
            from original in FileKeys(copy)
            from edited in Edited(copy, steps, before.Rows.Find(ModeKey.Name))
            let merged = before.With(edited.Since(original))
            select new ModeTable(merged.Rows.AddOrUpdateRange(edited.Rows.Find(ModeKey.Name).Map(static name => (ModeKey.Name, name)).ToSeq()))).Bracket().OnMainThread;

    // --- [PATCHES]

    private static IO<Unit> NativeApplied(ModePlan plan, FolderPath package)
        => IO.lift(() => Optional(DisplayModeDescription.GetDisplayMode(plan.Id))).OnMainThread.Bind(live => live.Match(
            Some: staged => use(() => staged).Bind(mode => Patched(mode, [], plan.Table, plan.Requested, package)).Map(static _ => unit).Bracket(),
            None: () => DisplayModes.With(plan.Base, staged => Added(plan.Id, staged, plan.Table, plan.Requested, package, persistent: true).Map(static _ => unit))));

    private static IO<(ModeTable Before, ModeTable After)> Patched(
        DisplayModeDescription staged, Seq<Step<DisplayModeDescription>> steps, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => from before in NativeKeys(staged)
           from pipeline in Pipeline(staged)
           from typed in steps.IsEmpty ? IO.pure(before) : EditStage.InPlace<DisplayModeDescription>().Apply(staged, steps).OnMainThread >> NativeKeys(staged)
           from after in StagedRows(staged, typed, table, keys, package)
           from updated in when(after != before, Committed(staged, pipeline)).As()
           select (before, after);

    private static unsafe IO<Guid> Added(
        Guid id, DisplayModeDescription staged, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package, bool persistent)
        => (from before in NativeKeys(staged)
            from written in StagedRows(staged, before, table, keys, package)
            from identified in IO.lift(() => Native.Value<Unit>(id, _ => HostNative.rasm_rhino_display_mode_identity_set(
                (void*)NonConstPointer(staged), id, persistent ? (byte)1 : (byte)0), staged))
            from registered in IO.lift(() => DisplayModeDescription.AddDisplayMode(staged))
            from added in IO.lift(Conversions.Required(Conversions.Present(registered), subject: id))
            from placed in (from matched in IO.lift(Fault.Unless(added == id, RhinoReason.Mismatched, (id, added)))
                            from updated in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false))
                            from live in DisplayModes.Keys(added)
                            from verified in IO.lift(Fault.Unless(live == written, RhinoReason.Mismatched, id))
                            select added)
                .Catch(error => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(added))
                    .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<Guid>(error))
            select placed).OnMainThread.Uninterruptible();

    private static IO<Unit> NativeRestore(Guid id)
        => DisplayModes.With(id, static staged =>
            from defaults in NativeKeys(staged, factory: true)
            from restored in Patched(staged, [], defaults, HashMap<ModeKey, ModeValue>(), None)
            select unit);

    private static IO<Unit> Committed(DisplayModeDescription staged, Guid prior)
        => from current in Pipeline(staged)
           from accepted in Products.Accepted(() => DisplayModeDescription.UpdateDisplayMode(staged, bSave: false)).OnMainThread
           from reset in when(current != prior, Reset).As()
           select unit;

    // --- [FILES]

    private static IO<ModeTable> FileKeys(Guid id) => DisplayModes.With(id, static mode => Scoped(file => Exported(mode, file))).OnMainThread;

    private static IO<ModeTable> Exported(DisplayModeDescription mode, FilePath file)
        => Products.Accepted(() => DisplayModeDescription.ExportToFile(mode, file.To())).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To()))));

    private static IO<ModeTable> FileImported(Guid id, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => Scoped(file =>
            from preview in IO.lift(Guid.NewGuid)
            from prepared in Prepared(file, preview, table)
            from staged in Products.Acquired(Loaded(file, preview), static temporary => Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(temporary)))
                .Bind(FileKeys)
                .Bracket()
            from verified in IO.lift(staged.Verify(id, keys, package))
            from rendered in Prepared(file, id, table)
            from committed in FileCommitted(id, file, staged, table, keys, package)
            select committed).OnMainThread;

    private static IO<ModeTable> FileCommitted(Guid id, FilePath file, ModeTable staged, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => Scoped(backup =>
            (from live in Products.Acquired(Products.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
             from saved in live.Traverse(mode => Exported(mode, backup)).As()
             from result in saved.Exists(prior => prior == staged)
                 ? IO.pure(staged)
                 : FileApplied(id, file, staged, table, keys, package).Catch(error =>
                     Restored(id, backup, saved).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<ModeTable>(error)).As().Uninterruptible()
             select result).Bracket());

    private static IO<ModeTable> FileApplied(Guid id, FilePath file, ModeTable staged, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => from loaded in Loaded(file, id)
           from applied in FileKeys(id)
           from accepted in IO.lift(applied.Verify(id, keys, package))
           from matched in IO.lift(Fault.Unless(applied.Restricted(table) == staged.Restricted(table), RhinoReason.Mismatched, id))
           select applied;

    private static IO<Unit> Prepared(FilePath file, Guid id, ModeTable table)
        => from text in IO.lift(() => table.Rendered(id))
           from serializable in IO.lift(Fault.Unless(ModeTable.Parse(text) == table, RhinoReason.Invalid, id))
           from written in IO.lift(() => File.WriteAllText(file.To(), text, Encoding.UTF8))
           select written;

    private static IO<Guid> Loaded(FilePath file, Guid expected)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To(), interactive: false)).ToFin(Fault.Of(RhinoReason.Declined, expected)))
           from matched in IO.lift(Fault.Unless(imported == expected, RhinoReason.Mismatched, (expected, imported)))
           select imported;

    private static IO<Unit> Restored(Guid id, FilePath backup, Option<ModeTable> saved)
        => saved.Match(
            Some: prior => FileKeys(id).Map(current => current == prior).Catch(static _ => IO.pure(false)).As()
                .Bind(unchanged => unless(unchanged,
                    from restored in Loaded(backup, id)
                    from rows in FileKeys(id)
                    from accepted in IO.lift(Fault.Unless(rows == prior, RhinoReason.Mismatched, id))
                    select accepted).As()),
            None: () => Products.Acquired(Products.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
                .Bind(found => when(found.IsSome, Products.Accepted(() => DisplayModeDescription.DeleteDisplayMode(id))).As())
                .Bracket());

    private static IO<T> Scoped<T>(Func<FilePath, IO<T>> body)
        => IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => FilePath.From(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Finally(IO.lift(() => folder.Delete(recursive: true))));

    // --- [ROWS]

    private static IO<ModeTable> NativeBaseKeys(Guid id)
        => DisplayModes.With(id, static mode => NativeKeys(mode, factory: true)
            | @catch(static error => error.Filter<Fault<RhinoReason>>().Head is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Missing, NativeKeys(mode)));

    private static unsafe IO<ModeTable> NativeKeys(DisplayModeDescription mode, bool factory = false)
        => IO.lift(() => Native.Rows<rasm_rhino_mode_row, (ModeKey Key, string Value)>(
                mode.Id,
                static row => (new ModeKey(Conversions.Present(Native.Text(row.section)), Native.Text(row.key)), Native.Text(row.value)),
                rows => HostNative.rasm_rhino_display_mode_rows_read((void*)ConstPointer(mode), factory ? (byte)1 : (byte)0, *rows),
                mode)
            .Map(static rows => new ModeTable(toHashMap(rows))))
            .OnMainThread;

    private static IO<ModeTable> StagedRows(
        DisplayModeDescription mode, ModeTable current, ModeTable table, HashMap<ModeKey, ModeValue> keys, Option<FolderPath> package)
        => from canonical in table.Rows.IsEmpty ? IO.pure(current) : WriteRows(mode, current.With(table)) >> NativeKeys(mode)
           from verified in IO.lift(canonical.Verify(mode.Id, keys, package))
           select canonical;

    private static unsafe IO<Unit> WriteRows(DisplayModeDescription mode, ModeTable table)
        => IO.lift(() => Written(mode, table.Ordered)).OnMainThread;

    private static unsafe Fin<Unit> Written(DisplayModeDescription mode, ModeRow[] rows) {
        string characters = string.Concat(rows.Select(static row => row.Section + row.Name + row.Value));
        fixed (char* start = characters) {
            nint units = (nint)start;
            rasm_rhino_mode_row[] values = [.. rows.Zip(
                toSeq(rows).Scan(0, static (offset, row) => offset + (row.Section?.Length ?? 0) + row.Name.Length + row.Value.Length),
                (row, offset) => Encoded(row, (ushort*)units + offset))];
            fixed (rasm_rhino_mode_row* pinned = values) {
                nint written = (nint)pinned;
                return Native.Value<Unit>(mode.Id, _ => HostNative.rasm_rhino_display_mode_rows_write((void*)NonConstPointer(mode), (rasm_rhino_mode_row*)written, (nuint)values.Length), mode);
            }
        }
    }

    private static unsafe rasm_rhino_mode_row Encoded(ModeRow row, ushort* units) {
        int section = row.Section?.Length ?? 0;
        int key = row.Name.Length;
        return new() {
            section = new() { units = units, count = (nuint)section },
            key = new() { units = units + section, count = (nuint)key },
            value = new() { units = units + section + key, count = (nuint)row.Value.Length },
        };
    }

    private static unsafe IO<Guid> Pipeline(DisplayModeDescription mode)
        => IO.lift(() => Native.Value<Guid>(mode.Id, id => HostNative.rasm_rhino_display_mode_pipeline_read((void*)ConstPointer(mode), id), mode)).OnMainThread;

    private static IO<Unit> Reset
        => IO.lift(static () => Products.Each(Conversions.Rows(RhinoDoc.OpenDocuments()), static (doc, _) =>
            Native.Value<Unit>(doc.RuntimeSerialNumber, _ => HostNative.rasm_rhino_display_pipelines_reset(doc.RuntimeSerialNumber))).Map(static _ => unit)).OnMainThread;

    // --- [HOLDERS]

    private static IO<HashMap<Guid, Seq<(Guid Slot, Guid Target)>>> NativeOverrides(RhinoDoc doc, HashMap<Guid, Guid> moved)
        => from candidates in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
               .Map(static found => found.Id)
               .Strict())
           from current in ModeRule.Overrides(doc, candidates)
           select toHashMap(toSeq<(Guid Id, HashMap<Guid, Guid> Slots)>(current)
               .Map(row => (row.Id, Rows: toSeq<(Guid Slot, Guid Mode)>(row.Slots).Choose(slot => moved.Find(slot.Mode).Map(target => (slot.Slot, Target: target))).Strict()))
               .Filter(static row => !row.Rows.IsEmpty));

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint ConstPointer(DisplayModeDescription mode);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    private static extern nint NonConstPointer(DisplayModeDescription mode);
}
