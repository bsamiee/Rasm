using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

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

    internal static IO<ModeTable> Keys(Guid id) => Native.Available ? NativeKeys(id) : DisplayModes.With(id, Exported).OnMainThread;

    internal static IO<Option<ModeTable>> Existing(Guid id)
        => Keys(id).Map(Some) | @catch(static error => error.Only(RhinoReason.Missing), IO.pure(Option<ModeTable>.None));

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
            ? Configured(mode, Some(source), patch, draft => Canonical(mode.Base, draft, patch))
            : RequirePipeline(mode) >> (mode.Appearance.Steps.IsEmpty ? IO.pure(source) : Drafted(mode.Base, mode.Appearance.Steps, Exported))
                .Map(table => table.With(patch.Table));

    private static IO<T> Configured<T>(DisplayModeDefinition mode, Option<ModeTable> basis, ModePatch patch, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(mode.Base, draft =>
            from seeded in RequirePipeline(mode) >> Basis(mode, draft) >> basis.Traverse(table => WriteRows(mode.Base, table, draft)).As().Map(unit)
            from edited in Edited(draft, mode.Appearance.Steps)
            from overlaid in when(!patch.Table.Rows.IsEmpty, WriteRows(mode.Base, patch.Table, edited)).As()
            from result in body(edited)
            select result);

    private static IO<ModeTable> Canonical(Guid id, DisplayModeDescription draft, ModePatch patch)
        => NativeKeys(id, draft: draft).Bind(rows => IO.lift(patch.Verify(id, rows).Map(_ => rows)));

    internal static IO<ModeTable> Apply(Guid id, DisplayModeDefinition mode, Option<ModeTable> live, ModePatch patch)
        => Native.Available
            ? live.Match(Some: before => Patched(id, before, [], patch, Some(mode)), None: () => Added(id, mode, temporary: false, patch))
            : Imported(id, live, patch);

    internal static IO<ModeTable> Edit(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps, ModePatch patch)
        => (Native.Available, steps.IsEmpty, patch.Table.Rows.IsEmpty) switch {
            (_, true, true) => IO.pure(before),
            (true, _, _) => Patched(id, before, steps, patch),
            (false, _, true) => Drafted(id, steps, draft =>
                from expected in Exported(draft)
                from updated in IO.lift(() => DisplayModeDescription.UpdateDisplayMode(draft, bSave: false))
                from applied in Keys(id)
                from accepted in IO.lift(Fault.Unless(updated || expected == applied, RhinoReason.Declined, id))
                select applied),
            (false, _, false) => (steps.IsEmpty ? IO.pure(before) : Drafted(id, steps, Exported))
                .Bind(typed => Imported(id, Some(before), patch with { Table = typed.With(patch.Table) })),
        };

    private static IO<ModeTable> Patched(Guid id, ModeTable before, Seq<Step<DisplayModeDescription>> steps, ModePatch patch, Option<DisplayModeDefinition> rebase = default)
        => Pipeline(id).Bind(pipeline =>
               (from written in Written(id, before, steps, patch, rebase)
                from reset in when(written != before, Reset(id, pipeline)).As()
                select written)
               .Catch(error => Pipeline(id).Bind(active => WriteRows(id, before) >> Reset(id, active)).MapFail(failed => Error.Many(Seq(error, failed)))
                   >> IO.fail<ModeTable>(error)).As().Uninterrupted);

    internal static IO<T> Preview<T>(Guid id, DisplayModeDefinition mode, Option<ModeTable> basis, Func<DisplayModeDescription, IO<T>> body)
        => IO.lift(() => ModePatch.Of(mode.Overrides)).Bind(patch => Configured(mode, basis, patch,
            draft => when(!patch.Keys.IsEmpty, Canonical(id, draft, patch).Map(unit)).As() >> body(draft)));

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(mode.Base, draft =>
            Basis(mode, draft) >> WriteRows(mode.Base, new ModeTable(table.Rows.Filter(static (key, _) => !key.IsRegistration)), draft).Bind(_ => body(draft)));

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
        => (from id in IO.lift(Guid.NewGuid)
            from source in Basis(mode.Base, mode.Basis)
            from written in Native.Available ? Added(id, mode, temporary: true, patch, Some(source))
                : Prepared(mode, source, patch).Bind(table => Imported(id, None, patch with { Table = table }))
            select id).OnMainThread;

    private static IO<ModeTable> Added(Guid id, DisplayModeDefinition mode, bool temporary, ModePatch patch, Option<ModeTable> source = default)
        => IO.lift(() => Copied(mode.Base, id, !temporary)).Bind(placed =>
            (from copied in NativeKeys(placed)
             let seeded = source.Map(table => copied.With(new ModeTable(table.Owned.Rows.Remove(ModeKey.AddToMenu)))).IfNone(copied)
             from before in seeded == copied ? IO.pure(copied) : WriteRows(placed, seeded) >> NativeKeys(placed)
             from written in Written(placed, before, temporary ? mode.Appearance.Steps : [], patch, Conversions.Present(!temporary, mode))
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

    private static IO<ModeTable> Exported(DisplayModeDescription mode)
        => Scoped(file => Calls.Accepted(() => DisplayModeDescription.ExportToFile(mode, file.To()))
            .Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())))));

    private static IO<ModeTable> Imported(Guid id, Option<ModeTable> before, ModePatch patch)
        => Scoped(file => DisplayModes.Catalog.Bind(catalog => {
            HashSet<Guid> installed = toHashSet(catalog.Map(static mode => mode.Id));
            IO<Unit> Load(ModeTable rows)
                => from written in IO.lift(() => File.WriteAllText(file.To(), rows.Rendered(id), Encoding.UTF8))
                   from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To())).ToFin(Fault.Of(RhinoReason.Declined, id)))
                   from matched in IO.lift(Fault.Unless(imported == id, RhinoReason.Mismatched, (id, imported)))
                       .Catch(error => when(!installed.Contains(imported), Delete(imported)).As()
                           .MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<Unit>(error))
                   select matched;

            IO<Unit> RestorePrior() => Existing(id).Bind(current => current == before ? unitIO : before.Match(Some: Load, None: () => Delete(id)));

            return (from loaded in Load(patch.Table)
                    from applied in Keys(id)
                    from accepted in IO.lift(patch.Verify(id, applied))
                    select applied)
                .Catch(error => RestorePrior().MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<ModeTable>(error)).As().Uninterrupted;
        })).OnMainThread;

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
        => Native.Available ? IO.lift(() => Written(mode, table.Ordered, draft, defaults)).OnMainThread : IO.fail<Unit>(Native.Unavailable);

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

    private static IO<Unit> RequirePipeline(DisplayModeDefinition mode)
        => mode.Pipeline.Traverse(pipeline => Native.Available
            ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => HostNative.rhino_display_pipeline_require(pipeline.Id)))
            : IO.fail<Unit>(Native.Unavailable)).As().Map(unit);

}
