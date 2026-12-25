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

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeStore {
    private static readonly Atom<HashMap<Guid, NativeAppearance>> s_authored = Atom(HashMap<Guid, NativeAppearance>());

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

    internal static IO<T> WithBasis<T>(Guid id, Option<DisplayModeBasis> basis, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(id, draft =>
            Basis(id, basis, unitIO, Defaults(draft)) >> body(draft));

    internal static IO<ModeTable> Basis(Guid id, Option<DisplayModeBasis> basis)
        => WithBasis(id, basis, Rows);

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

    private static unsafe IO<Unit> Defaults(DisplayModeDescription draft)
        => IO.lift(() => Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_defaults((void*)Pointer(draft)), draft));

    private static IO<ModeTable> Rows(DisplayModeDescription draft)
        => Native.Available ? NativeKeys(draft.Id, draft: draft) : Exported(draft);

    private static IO<ModeNativeProfile> Runtime(DisplayModeDescription draft)
        => Native.Available ? ModeNativeProfile.Read(draft) : IO.pure(ModeNativeProfile.Empty);

    internal static IO<ModeNativeProfile> Runtime(Guid id)
        => DisplayModes.With(id, Runtime);

    internal static NativeAppearance Authored(Guid id)
        => s_authored.Value.Find(id).IfNone(NativeAppearance.None);

    // --- [STAGING]

    private static IO<Unit> Edited(DisplayModeDescription draft, Seq<Step<DisplayModeDescription>> steps)
        => steps.IsEmpty ? unitIO : EditStage.InPlace<DisplayModeDescription>().Apply(draft, steps).Map(unit);

    private static IO<Unit> Edited(DisplayModeDescription draft, DisplayModeDefinition mode, Option<ModeTable> seed = default)
        => mode.Appearance.NeedsBasisDraft
            ? WithBasis(mode.Base, mode.Basis, basis =>
                seed.Traverse(rows => Overlay(basis, rows)).As().Map(unit) >> Edited(draft, mode.Appearance.Steps(basis)))
            : Edited(draft, mode.Appearance.Steps(basis: null));

    private static IO<Unit> Overlay(DisplayModeDescription draft, ModeTable table)
        => table.Rows.IsEmpty ? unitIO : WriteRows(draft.Id, table, draft);

    private static IO<T> Configured<T>(DisplayModeDefinition mode, Option<ModeTable> basis, Option<FolderPath> package,
        Func<DisplayModeDescription, ModeTable, ModeNativeProfile, ModePatch, IO<T>> body)
        => WithBasis(mode.Base, mode.Basis, origin =>
            from required in mode.Pipeline.Traverse(pipeline => Native.Available
                ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => HostNative.rhino_display_pipeline_require(pipeline.Id)))
                : IO.fail<Unit>(Native.Unavailable)).As()
            from seeded in basis.Traverse(rows => Overlay(origin, rows)).As()
            from source in Rows(origin)
            from baseline in Runtime(origin)
            from updated in Edited(origin, mode, basis)
            from typed in mode.Appearance.HasSteps ? Rows(origin) : IO.pure(source)
            from patch in IO.lift(() => mode.Overrides(typed, source, package))
            from overlaid in Native.Available ? Overlay(origin, patch.Table) : unitIO
            from canonical in patch.Table.Rows.IsEmpty || !Native.Available ? IO.pure(typed.With(patch.Table)) : Rows(origin)
            from native in Runtime(origin)
            let appearance = native.ChangesFrom(baseline).With(native.Selected(mode.Appearance.Runtime))
            from result in body(origin, canonical, appearance, patch)
            select result);

    internal static IO<(ModeTable Rows, ModeNativeProfile Runtime, ModePatch Patch)> Prepared(DisplayModeDefinition mode, FolderPath package)
        => Configured(mode, None, Some(package), static (_, rows, native, patch) => IO.pure((rows, native, patch)));

    internal static IO<T> Preview<T>(Guid id, DisplayModeDefinition mode, Option<ModeTable> basis, Func<DisplayModeDescription, IO<T>> body)
        => Configured(mode, basis, None, (draft, rows, _, patch) => IO.lift(() => patch.Verify(id, rows)) >> body(draft));

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, ModeNativeProfile runtime, Func<DisplayModeDescription, IO<T>> body)
        => WithBasis(mode.Base, mode.Basis, draft =>
            Edited(draft, mode) >>
            Overlay(draft, new ModeTable(table.Rows.Filter(static (key, _) => !key.IsRegistration))) >>
            runtime.Write(draft) >> body(draft));

    internal static IO<ModeNativeProfile> Baseline(DisplayModeDefinition mode, ModeTable rows)
        => WithBasis(mode.Base, mode.Basis, draft =>
            Overlay(draft, new ModeTable(rows.Rows.Filter(static (key, _) => !key.IsRegistration))) >> Runtime(draft));

    // --- [UPDATES]

    internal static IO<Option<Guid>> Restore(Guid id)
        => WithBasis(id, Some(DisplayModeBasis.Factory), Publish);

    internal static IO<Option<Guid>> Edit(Guid id, Seq<Step<DisplayModeDescription>> steps, ModePatch patch, NativeAppearance fields)
        => (steps.IsEmpty, patch.Table.Rows.IsEmpty, Native.Available) switch {
            (true, true, _) => IO.pure(Option<Guid>.None),
            (_, _, true) => DisplayModes.With(id, draft =>
                from edited in Edited(draft, steps)
                from overlaid in Overlay(draft, patch.Table)
                from canonical in patch.Keys.IsEmpty ? IO.pure(ModeTable.Unconfigured) : Rows(draft)
                from accepted in IO.lift(() => patch.Verify(id, canonical))
                from published in Publish(draft)
                from marked in when(fields is not NativeAppearance.None, s_authored.SwapIO(prior =>
                    prior.AddOrUpdate(id, prior.Find(id).IfNone(NativeAppearance.None) | fields)).Map(unit)).As()
                select published),
            (_, true, _) => DisplayModes.With(id, draft => Edited(draft, steps) >>
                IO.lift(() => Conversions.Present(DisplayModeDescription.UpdateDisplayMode(draft, bSave: false), id))),
            _ => DisplayModes.With(id, draft => Edited(draft, steps) >> Exported(draft)).Bind(typed =>
                Keys(id).Bind(before => Imported(id, Some(before), patch with { Table = typed.With(patch.Table) }).Map(after => Conversions.Present(after != before, id)))),
        };

    internal static IO<Option<Guid>> Apply(Guid id, DisplayModeDefinition mode, Option<ModeTable> live, ModePatch patch, ModeNativeProfile runtime)
        => Native.Available
            ? Detached(mode, patch.Table, runtime, source => Installed(id, mode.Base, live.IsSome, persistent: true, target =>
                Adopt(target, source) >> Overlay(target, new ModeTable(patch.Table.Rows.Filter(static (key, _) => key.IsRegistration))) >>
                Rows(target).Bind(rows => IO.lift(() => patch.Verify(id, rows))) >> Publish(target)))
            : Imported(id, live, patch).Map(after => Conversions.Present(live != Some(after), id));

    internal static IO<Guid> Temporary(DisplayModeDefinition mode)
        => Configured(mode, None, None, (source, rows, _, patch) =>
            from id in IO.lift(Guid.NewGuid)
            from registration in IO.lift(ModePatch.Of((mode with { InMenu = false }).Registration))
            from written in Native.Available
                ? Installed(id, mode.Base, exists: false, persistent: false, target => Adopt(target, source) >> Overlay(target, registration.Table) >> Publish(target))
                : Imported(id, None, (patch with { Table = rows }).With(registration)).Map(_ => Some(id))
            select id).OnMainThread;

    private static IO<T> Installed<T>(Guid id, Guid basis, bool exists, bool persistent, Func<DisplayModeDescription, IO<T>> body)
        => exists ? DisplayModes.With(id, body) :
            (IO.lift(() => Native.Value<Unit>(id, _ => HostNative.rhino_display_mode_copy(basis, id, persistent)))
             >> DisplayModes.With(id, body).Catch(error =>
                 Delete(id).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))).OnMainThread.Uninterrupted;

    internal static IO<Unit> Delete(Guid id)
        => IO.lift(() => Fault.Unless(DisplayModeDescription.DeleteDisplayMode(id), RhinoReason.Declined, id)).OnMainThread
            >> s_authored.SwapIO(prior => prior.Remove(id)).Map(unit);

    private static unsafe IO<Unit> Adopt(DisplayModeDescription target, DisplayModeDescription source)
        => IO.lift(() => Native.Value<Unit>(target.Id, _ => HostNative.rhino_display_mode_draft_appearance(
            (void*)Pointer(target), (void*)Pointer(source)), target, source));

    private static unsafe IO<Option<Guid>> Publish(DisplayModeDescription draft)
        => (from prior in Pipeline(draft.Id)
            from published in IO.lift(() => Native.Value<rhino_mode_publication>(draft.Id,
                value => HostNative.rhino_display_mode_draft_publish((void*)Pointer(draft), value), draft))
            from active in Pipeline(draft.Id)
            let payload = published is rhino_mode_publication.payload
            from reset in when(published is not rhino_mode_publication.unchanged, IO.lift(() => {
                uint activeDocument = RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u;
                return Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(doc => payload || active != prior || doc.RuntimeSerialNumber != activeDocument);
            }).Bind(documents => documents.IterM(DisplayModes.RefreshPipelines))).As()
            from signaled in when(payload, IO.lift(() => DisplayModes.Raise([draft.Id]))).As()
            select Conversions.Present(published is not rhino_mode_publication.unchanged, draft.Id)).OnMainThread.Uninterrupted;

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

    private static IO<Unit> WriteRows(Guid mode, ModeTable table, DisplayModeDescription draft)
        => Native.Available ? IO.lift(() => Written(mode, table.Ordered, draft)).OnMainThread : IO.fail<Unit>(Native.Unavailable);

    private static unsafe Fin<Unit> Written(Guid mode, ModeRow[] rows, DisplayModeDescription draft) {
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
                return Native.Value<Unit>(mode, _ => HostNative.rhino_display_mode_draft_rows_write(
                    (void*)Pointer(draft), mode, (rhino_mode_row*)written, (nuint)values.Length), draft);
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
}
