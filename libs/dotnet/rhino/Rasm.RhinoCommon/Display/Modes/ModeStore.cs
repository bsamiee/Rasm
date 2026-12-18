using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class ModeStore {

    // --- [READS]

    internal static unsafe IO<Guid> Concept
        => (Native.Available
            ? IO.lift(static () => Native.Value<Guid>(nameof(Concept), HostNative.rhino_display_mode_concept_read))
            : Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
                .Bind(static modes => IO.lift(() => modes.Filter(static mode => string.Equals(mode.EnglishName, nameof(Concept), StringComparison.Ordinal))
                    .Head.Map(static mode => mode.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(Concept))))).Bracket())
            .OnMainThread;

    internal static IO<ModeTable> Keys(Guid id) => Native.Available ? NativeKeys(id) : DisplayModes.With(id, static mode => Scoped(file => Exported(mode, file))).OnMainThread;

    internal static IO<ModeTable> Basis(Guid id, Option<DisplayModeBasis> basis)
        => Basis(id, basis, Keys(id), NativeKeys(id, factory: true));

    private static IO<T> Basis<T>(Guid id, Option<DisplayModeBasis> basis, IO<T> registered, IO<T> factory)
        => basis.Match(
            Some: selected => (selected, Native.Available) switch {
                (DisplayModeBasis.Registered, _) => registered,
                (DisplayModeBasis.Factory, true) => factory,
                (DisplayModeBasis.Factory, false) => IO.fail<T>(Fault.Of(RhinoReason.Unavailable, id)),
                _ => IO.fail<T>(Fault.Of(RhinoReason.Invalid, selected)),
            },
            None: () => Native.Available
                ? factory | @catch(static error => error.Only(RhinoReason.Missing), registered)
                : registered);

    internal static IO<Unit> Restore(Guid id)
        => Native.Available
            ? (from defaults in NativeKeys(id, factory: true)
               from before in NativeKeys(id)
               from restored in Patched(id, before, [], new ModePatch(defaults, HashMap<ModeKey, ModeValue>()))
               select unit)
            : IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, id));

    // --- [STAGING]

    private static IO<DisplayModeDescription> Edited(DisplayModeDescription draft, Seq<Step<DisplayModeDescription>> steps)
        => steps.IsEmpty ? IO.pure(draft) : Scopes.Retained(draft, EditStage.InPlace<DisplayModeDescription>().Apply(draft, steps));

    private static IO<ModeTable> Drafted(Guid id, Seq<Step<DisplayModeDescription>> steps, Func<DisplayModeDescription, IO<ModeTable>> read)
        => DisplayModes.With(id, draft => Edited(draft, steps).Bind(read));

    private static Fin<Guid> Copied(Guid source, Guid id, bool persistent)
        => Native.Value<Unit>(id, _ => HostNative.rhino_display_mode_copy(source, id, persistent)).Map(_ => id);

    internal static IO<Unit> Delete(Guid id) => IO.lift(() => Fault.Unless(DisplayModeDescription.DeleteDisplayMode(id), RhinoReason.Declined, id)).OnMainThread;

    // --- [UPDATES]

    internal static IO<ModeTable> Prepared(DisplayModeDefinition mode, ModeTable source, ModePatch patch)
        => Native.Available
            ? DisplayModes.With(mode.Base, draft =>
                from seeded in RequirePipeline(mode) >> Basis(mode, draft) >> WriteRows(mode.Base, source, draft)
                from edited in Edited(draft, mode.Steps)
                from applied in WriteRows(mode.Base, patch.Table, edited)
                from canonical in NativeKeys(mode.Base, draft: edited)
                from verified in IO.lift(patch.Verify(mode.Base, canonical))
                select canonical)
            : RequirePipeline(mode) >> (mode.Steps.IsEmpty ? IO.pure(source) : Drafted(mode.Base, mode.Steps, static draft => Scoped(file => Exported(draft, file))))
                .Map(table => table.With(patch.Table));

    internal static IO<ModeTable> Apply(Guid id, DisplayModeDefinition mode, Option<ModeTable> live, ModePatch patch)
        => Native.Available
            ? live.Match(Some: before => Patched(id, before, [], patch, Some(mode)), None: () => Added(id, mode, temporary: false, patch))
            : Imported(id, patch);

    internal static IO<ModeTable> Edit(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps, ModePatch patch)
        => (Native.Available, steps.IsEmpty, patch.Table.Rows.IsEmpty) switch {
            (_, true, true) => IO.pure(before),
            (true, _, _) => Patched(id, before, steps, patch),
            (false, _, true) => Drafted(id, steps, draft =>
                from expected in Scoped(file => Exported(draft, file))
                from updated in IO.lift(() => DisplayModeDescription.UpdateDisplayMode(draft, bSave: false))
                from applied in Keys(id)
                from accepted in IO.lift(Fault.Unless(updated || expected == applied, RhinoReason.Declined, id))
                select applied),
            (false, _, false) => (steps.IsEmpty ? IO.pure(before) : Drafted(id, steps, static draft => Scoped(file => Exported(draft, file))))
                .Bind(typed => Imported(id, patch with { Table = typed.With(patch.Table) })),
        };

    private static IO<ModeTable> Patched(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps, ModePatch patch, Option<DisplayModeDefinition> rebase = default)
        => Pipeline(id).Bind(pipeline =>
               (from written in Written(id, before, steps, patch, rebase)
                from reset in when(written != before, Reset(id, pipeline)).As()
                select written)
               .Catch(error => Pipeline(id).Bind(active => WriteRows(id, before) >> Reset(id, active)).MapFail(failed => Error.Many(Seq(error, failed)))
                   >> IO.fail<ModeTable>(error)).As().Uninterrupted);

    internal static IO<T> Preview<T>(Guid id, DisplayModeDefinition mode, Option<ModeTable> basis, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(mode.Base, draft =>
            from patch in IO.lift(() => ModePatch.Of(mode.Appearance))
            from seeded in RequirePipeline(mode) >> Basis(mode, draft) >> basis.Traverse(table => WriteRows(mode.Base, table, draft)).As().Map(unit)
            from edited in Edited(draft, mode.Steps)
            from verified in when(!patch.Keys.IsEmpty,
                WriteRows(mode.Base, patch.Table, edited) >> NativeKeys(mode.Base, draft: edited).Bind(canonical => IO.lift(patch.Verify(id, canonical)))).As()
            from result in body(edited)
            select result);

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(mode.Base, draft =>
            from seeded in Basis(mode, draft) >> WriteRows(mode.Base, new ModeTable(table.Rows.Filter(static (key, _) => !key.IsRegistration)), draft)
            from read in body(draft)
            select read);

    private static unsafe IO<Unit> Basis(DisplayModeDefinition mode, DisplayModeDescription draft)
        => Basis(mode.Base, mode.Basis, unitIO,
            IO.lift(() => Native.Value<Unit>(mode.Base, _ => HostNative.rhino_display_mode_draft_defaults((void*)Pointer(draft)), draft)));

    internal static unsafe IO<Unit> Lighting(DisplayModeDescription draft, rhino_mode_light[] lights)
        => Native.Available
            ? IO.lift(() => Native.Pinned<rhino_mode_light, Fin<Unit>>(lights, entries =>
                Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_lights((void*)Pointer(draft), entries, (nuint)lights.Length), draft)))
                >> IO.lift(() => { draft.DisplayAttributes.ShowLighting = true; })
            : IO.fail<Unit>(Native.Unavailable);

    internal static IO<Guid> Temporary(DisplayModeDefinition mode, ModePatch patch)
        => Native.Available
            ? from id in IO.lift(Guid.NewGuid)
              from source in Basis(mode.Base, mode.Basis)
              from written in Added(id, mode, temporary: true, patch, Some(source))
              select id
            : IO.fail<Guid>(Fault.Of(RhinoReason.Unavailable, mode.Base));

    private static IO<ModeTable> Added(Guid id, DisplayModeDefinition mode, bool temporary, ModePatch patch, Option<ModeTable> source = default)
        => IO.lift(() => Copied(mode.Base, id, !temporary)).Bind(placed =>
            (from copied in NativeKeys(placed)
             let seeded = source.Map(table => copied.With(new ModeTable(table.Owned.Rows.Remove(ModeKey.AddToMenu)))).IfNone(copied)
             from before in seeded == copied ? IO.pure(copied) : WriteRows(placed, seeded) >> NativeKeys(placed)
             from written in Written(placed, before, temporary ? mode.Steps : [], patch, Conversions.Present(!temporary, mode))
             select written)
            .Catch(error => Delete(placed).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<ModeTable>(error))).OnMainThread.Uninterrupted;

    private static IO<ModeTable> Written(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps, ModePatch patch,
        Option<DisplayModeDefinition> rebase = default)
        => from typed in steps.IsEmpty ? IO.pure(before) : Drafted(id, steps, draft => NativeKeys(id, draft: draft))
           let table = rebase.IsSome ? patch.Table : typed.With(patch.Table)
           let defaults = rebase.Filter(_ => typed.Rows.Keys.Any(key => !table.Rows.ContainsKey(key)))
           from canonical in before == table ? IO.pure(before) : WriteRows(id, table, defaults: defaults) >> NativeKeys(id)
           from verified in IO.lift(patch.Verify(id, canonical))
           select canonical;

    private static IO<Unit> Reset(Guid id, Guid prior)
        => from current in Pipeline(id)
           from reset in when(current != prior, IO.lift(static () => Calls.Each(Conversions.Rows(RhinoDoc.OpenDocuments()), static (doc, _) =>
               Native.Value<Unit>(doc.RuntimeSerialNumber, _ => HostNative.rhino_display_pipelines_reset(doc.RuntimeSerialNumber))).Map(static _ => unit)).OnMainThread).As()
           select unit;

    // --- [FILES]

    private static IO<ModeTable> Exported(DisplayModeDescription mode, FilePath file)
        => Calls.Accepted(() => DisplayModeDescription.ExportToFile(mode, file.To())).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To()))));

    private static IO<ModeTable> Imported(Guid id, ModePatch patch)
        => Scoped(file =>
            from preview in IO.lift(Guid.NewGuid)
            from prepared in Prepared(file, preview, patch.Table)
            from prior in Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
                .Map(static modes => toHashSet(modes.Map(static mode => mode.Id))).Bracket()
            from staged in Scopes.Acquired(Loaded(file, preview, prior), Delete)
                .Bind(Keys)
                .Bracket()
            from verified in IO.lift(patch.Verify(id, staged))
            from rendered in Prepared(file, id, patch.Table)
            from committed in FileCommitted(id, file, staged, patch, prior)
            select committed).OnMainThread;

    private static IO<ModeTable> FileCommitted(Guid id, FilePath file, ModeTable staged, ModePatch patch, HashSet<Guid> prior)
        => Scoped(backup =>
            (from live in Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
             from saved in live.Traverse(mode => Exported(mode, backup)).As()
             from result in saved.Exists(before => before == staged)
                 ? IO.pure(staged)
                 : FileApplied(id, file, staged, patch, prior).Catch(error =>
                     Restored(id, backup, saved, prior).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<ModeTable>(error)).As().Uninterrupted
             select result).Bracket());

    private static IO<ModeTable> FileApplied(Guid id, FilePath file, ModeTable staged, ModePatch patch, HashSet<Guid> prior)
        => from loaded in Loaded(file, id, prior)
           from applied in Keys(id)
           from accepted in IO.lift(patch.Verify(id, applied))
           from matched in IO.lift(Fault.Unless(applied.Restricted(patch.Table) == staged.Restricted(patch.Table), RhinoReason.Mismatched, id))
           select applied;

    private static IO<Unit> Prepared(FilePath file, Guid id, ModeTable table)
        => from text in IO.lift(() => table.Rendered(id))
           from serializable in IO.lift(Fault.Unless(ModeTable.Parse(text) == table, RhinoReason.Invalid, id))
           from written in IO.lift(() => File.WriteAllText(file.To(), text, Encoding.UTF8))
           select written;

    private static IO<Guid> Loaded(FilePath file, Guid expected, HashSet<Guid> prior)
        => from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To())).ToFin(Fault.Of(RhinoReason.Declined, expected)))
           from matched in IO.lift(Fault.Unless(imported == expected, RhinoReason.Mismatched, (expected, imported)))
               .Catch(error => when(!prior.Contains(imported), Delete(imported)).As()
                   .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<Unit>(error))
           select imported;

    private static IO<Unit> Restored(Guid id, FilePath backup, Option<ModeTable> saved, HashSet<Guid> known)
        => saved.Match(
            Some: prior => Keys(id).Map(current => current == prior).Catch(static _ => IO.pure(value: false)).As()
                .Bind(unchanged => unless(unchanged,
                    from restored in Loaded(backup, id, known)
                    from rows in Keys(id)
                    from accepted in IO.lift(Fault.Unless(rows == prior, RhinoReason.Mismatched, id))
                    select accepted).As()),
            None: () => Scopes.Acquired(Calls.Maybe(() => DisplayModeDescription.GetDisplayMode(id)))
                .Bind(found => when(found.IsSome, Delete(id)).As())
                .Bracket());

    private static IO<T> Scoped<T>(Func<FilePath, IO<T>> body)
        => IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => FilePath.From(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Ensuring(IO.lift(() => folder.Delete(recursive: true))));

    // --- [ROWS]

    private static unsafe IO<ModeTable> NativeKeys(Guid mode, bool factory = false, DisplayModeDescription? draft = null)
        => IO.lift(() => Native.Rows<rhino_mode_row, (ModeKey Key, string Value)>(
                mode,
                static row => (new ModeKey(Conversions.Present(Native.Text(row.section)), Native.Text(row.key)), Native.Text(row.value)),
                rows => draft is null ? HostNative.rhino_display_mode_rows_read(mode, factory, *rows)
                    : HostNative.rhino_display_mode_draft_rows_read((void*)Pointer(draft), *rows), draft)
            .Map(static rows => new ModeTable(toHashMap(rows))))
            .OnMainThread;

    private static IO<Unit> WriteRows(Guid mode, ModeTable table, DisplayModeDescription? draft = null, Option<DisplayModeDefinition> defaults = default)
        => IO.lift(() => Written(mode, table.Ordered, draft, defaults)).OnMainThread;

    private static unsafe Fin<Unit> Written(Guid mode, ModeRow[] rows, DisplayModeDescription? draft, Option<DisplayModeDefinition> defaults) {
        char[] characters = GC.AllocateUninitializedArray<char>(rows.Sum(static row => row.Length));
        rhino_mode_row[] values = GC.AllocateUninitializedArray<rhino_mode_row>(rows.Length);
        fixed (char* start = characters) {
            ushort* cursor = (ushort*)start;
            foreach ((int index, ModeRow row) in rows.Index()) {
                values[index] = row.Encode(cursor);
                cursor += row.Length;
            }
            fixed (rhino_mode_row* pinned = values) {
                nint written = (nint)pinned;
                return Native.Value<Unit>(mode, _ => draft is null
                    ? defaults.Match(Some: source => HostNative.rhino_display_mode_rows_rebase(mode, source.Base, source.Basis != Some(DisplayModeBasis.Registered),
                        (rhino_mode_row*)written, (nuint)values.Length), None: () => HostNative.rhino_display_mode_rows_write(mode, (rhino_mode_row*)written, (nuint)values.Length))
                    : HostNative.rhino_display_mode_draft_rows_write((void*)Pointer(draft), mode, (rhino_mode_row*)written, (nuint)values.Length), draft);
            }
        }
    }

    internal static nint Pointer(DisplayModeDescription? draft) => draft is null ? 0 : NonConstPointer(draft);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(NonConstPointer))]
    private static extern nint NonConstPointer(DisplayModeDescription draft);

    private static unsafe IO<Guid> Pipeline(Guid mode) => IO.lift(() => Native.Value<Guid>(mode, pipeline => HostNative.rhino_display_mode_pipeline_read(mode, pipeline))).OnMainThread;

    internal static unsafe IO<HashSet<Guid>> Pipelines
        => IO.lift(static () => Native.Rows<Guid, Guid>(nameof(Pipelines), static id => id, static rows => HostNative.rhino_display_mode_pipelines_read(*rows))
            .Map(static rows => toHashSet(rows))).OnMainThread;

    private static unsafe IO<Unit> RequirePipeline(DisplayModeDefinition mode)
        => mode.Pipeline.Traverse(pipeline => Native.Available
            ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => HostNative.rhino_display_pipeline_require(pipeline.Id)))
            : IO.fail<Unit>(Native.Unavailable)).As().Map(unit);

    // --- [HOLDERS]

    internal static IO<HashMap<Guid, Seq<(Guid Slot, Guid Target)>>> Overrides(RhinoDoc doc, HashMap<Guid, Guid> moved)
        => from candidates in IO.lift(() => Conversions.Rows(doc.Objects.GetObjectList(
                   new ObjectEnumeratorSettings { HiddenObjects = true, LockedObjects = true, IncludeLights = true }))
               .Map(static found => found.Id)
               .Strict())
           from current in ModeRule.Overrides(doc, candidates)
           select toHashMap(toSeq<(Guid Id, HashMap<Guid, Guid> Slots)>(current)
               .Map(row => (row.Id, Rows: toSeq<(Guid Slot, Guid Mode)>(row.Slots).Choose(slot => moved.Find(slot.Mode).Map(target => (slot.Slot, Target: target))).Strict()))
               .Filter(static row => !row.Rows.IsEmpty));
}
