using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeStore {
    private static readonly Atom<HashMap<Guid, Option<ViewportStyle>>> s_published = Atom(HashMap<Guid, Option<ViewportStyle>>());

    // --- [READS]

    internal static unsafe IO<Guid> Concept
        => (Native.Available
            ? IO.lift(static () => Native.Value<Guid>(nameof(Concept), HostNative.rhino_display_mode_concept_read))
            : Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
                .Bind(static modes => IO.lift(() => modes.Filter(static mode => string.Equals(mode.EnglishName, nameof(Concept), StringComparison.Ordinal))
                    .Head.Map(static mode => mode.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(Concept))))).Bracket())
            .OnMainThread;

    internal static IO<Option<ModeTable>> Existing(Guid id)
        => DisplayModes.With(id, Rows).Map(Some) | @catch(static error => error.Only(RhinoReason.Missing), IO.pure(Option<ModeTable>.None));

    internal static IO<T> With<T>(Guid id, bool shipped, Func<DisplayModeDescription, IO<T>> body) => DisplayModes.With(id, draft => (shipped ? Shipped(draft) : unitIO) >> body(draft));

    private static IO<Unit> Shipped(DisplayModeDescription draft) => IO.lift(() => Write(draft, builtIn: true));

    private static IO<T> Based<T>(Guid id, bool registered, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(id, draft => (registered || !Native.Available ? unitIO : Shipped(draft) | @catch(static error => error.Only(RhinoReason.Missing), unitIO)) >> body(draft));

    internal static IO<ModeTable> Rows(DisplayModeDescription draft)
        => (Native.Available
            ? Read(draft, static read => IO.pure(read.Rows))
            : Scoped(file => Export(draft, file).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())).Rows)))).OnMainThread;

    internal static IO<ViewportStyle> Style(DisplayModeDescription draft) => Shown(draft).Map(static shown => shown.Style);

    private static IO<(ViewportStyle Style, rhino_mode_settings Settings)> Shown(DisplayModeDescription draft)
        => (Native.Available
            ? Read(draft, read => IO.lift(() => (ModeSettings.Read(draft.DisplayAttributes, read.Rows, new ViewportStyle {
                Lighting = new() { Lights = ViewportLight.Read(read.Lights) },
                Contours = read.Settings.has_iso ? ViewportContours.Read(read.Settings.iso) : new ViewportContours { Enabled = false },
                Rendering = new() {
                    SsaoRadiusMultiplier = read.Settings.ssao_radius_multiplier,
                    CustomRenderMeshes = Some<bool>(read.Settings.custom_render_meshes),
                    PostGamma = Some<bool>(read.Settings.post_gamma),
                },
            }), read.Settings)))
            : Rows(draft).Bind(rows => IO.lift(() => (ModeSettings.Read(draft.DisplayAttributes, rows, new ViewportStyle()), default(rhino_mode_settings))))).OnMainThread;

    internal static IO<DisplayModeDefinition> Defined(Guid id, ModeTable rows, Option<ViewportStyle> read)
        => from catalog in DisplayModes.Catalog
           from basis in IO.lift(() => Seq(rows.Id(ModeKey.DerivedFrom), Some(id)).Somes()
               .Find(found => catalog.Exists(mode => mode.Id == found)).IfNone(static () => DisplayModeDescription.ShadedId))
           from whole in read.Match(Some: IO.pure, None: () => Based(basis, registered: false, draft => Overlay(draft, rows.Unregistered) >> Style(draft)))
           let style = whole with { Background = whole.Background with { Picture = whole.Background.Picture.Filter(File.Exists) } }
           from styled in Based(basis, registered: false, draft => Staged(draft, style, [], static (stated, typed) => ModePatch.Of(stated, typed))
               .Bind(staged => Overlay(draft, staged.Patch.Table)) >> Rows(draft))
           select new DisplayModeDefinition(rows.Rows.Find(ModeKey.Name).IfNone(id.ToString("D")), basis) {
               Identity = id,
               InMenu = rows.Rows.Find(ModeKey.AddToMenu).Bind(ModeValue.ReadFlag).IfNone(noneValue: true),
               Style = style,
               Rows = rows.Unregistered.Rows.Filter((key, text) => styled.Rows.Find(key) != Some(text)),
           };

    // --- [STAGING]

    private static IO<HashMap<ModeKey, ModeValue>> Applied(DisplayModeDescription draft, ViewportStyle style)
        => style.IsEmpty ? IO.pure(HashMap<ModeKey, ModeValue>()) :
            (from held in Shown(draft)
             let change = style - ModeSettings.Read(draft.DisplayAttributes, ModeTable.Unconfigured, held.Style, constants: true)
             let settings = Settled(held.Settings, held.Style.Contours, change)
             from lights in change.Lighting.Lights.Traverse(static rig => rig.Map(static (light, index) => Scopes.Acquired(IO.lift(() => light.Geometry(LightId(index))))).Strict().MapM(identity)).As()
             from written in when(settings.IsSome || lights.IsSome, IO.lift(() => Write(draft, lights: lights, settings: settings))).As()
             from rows in IO.lift(() => ModeSettings.Write(draft.DisplayAttributes, change))
             select rows).Bracket();

    private static Option<rhino_mode_settings> Settled(rhino_mode_settings settings, ViewportContours held, ViewportStyle change)
        => Conversions.Present(change.Contours != new ViewportContours()
                || change.Rendering is { SsaoRadiusMultiplier.IsSome: true } or { CustomRenderMeshes.IsSome: true } or { PostGamma.IsSome: true }, change.Contours)
            .Map(contours => Contoured(held, contours)).Map(contours => settings with {
                ssao_radius_multiplier = change.Rendering.SsaoRadiusMultiplier.IfNone(settings.ssao_radius_multiplier),
                custom_render_meshes = change.Rendering.CustomRenderMeshes.IfNone(settings.custom_render_meshes),
                post_gamma = change.Rendering.PostGamma.IfNone(settings.post_gamma),
                has_iso = contours.IsSome,
                iso = contours.Map(static whole => whole.Lowered()).IfNone(settings.iso),
            });

    private static Option<ViewportContours> Contoured(ViewportContours held, ViewportContours change) {
        ViewportContours basis = held.Enabled == Some(value: true) ? held : ViewportContours.Read(new IsoDrawEffect()) with { Enabled = held.Enabled };
        return Some(new ViewportStyle { Contours = change }.Rebased(new ViewportStyle(), new ViewportStyle { Contours = basis }).Contours)
            .Filter(static whole => whole.Enabled == Some(value: true));
    }

    internal static Guid LightId(int index) => Uuid.NewNameBased(Guid.Empty, index.ToString(CultureInfo.InvariantCulture));

    private static IO<Unit> Relit(DisplayModeDescription draft, Seq<(Guid Id, Light Light)> before)
        => Read(draft, loaded => loaded.Lights.MapM(row => before.Find(held => held.Id == row.Id && held.Id != Guid.Empty).Match(
                Some: held => Scopes.Acquired(Calls.Copied(held.Light, copy =>
                    (copy.Direction, copy.Diffuse, copy.Specular) = (row.Light.Direction, row.Light.Diffuse, row.Light.Specular))),
                None: () => IO.pure(row.Light)))
            .Bind(rig => IO.lift(() => Write(draft, lights: rig))).Bracket());

    private static IO<(ModeTable Rows, ModePatch Patch)> Staged(DisplayModeDescription draft, ViewportStyle style, Seq<Step<DisplayModeDescription>> steps,
        Func<HashMap<ModeKey, ModeValue>, ModeTable, Fin<ModePatch>> patched)
        => from stated in Applied(draft, style)
           from stepped in steps.IsEmpty ? unitIO : EditStage.InPlace<DisplayModeDescription>().Apply(draft, steps).Map(unit)
           from typed in Rows(draft)
           from patch in IO.lift(() => patched(stated, typed))
           select (typed, patch);

    private static IO<Unit> Overlay(DisplayModeDescription draft, ModeTable table)
        => table.Rows.IsEmpty ? unitIO : IO.lift(() => Write(draft, table)).OnMainThread;

    private static IO<T> Configured<T>(DisplayModeDefinition mode, Option<FolderPath> package, Func<DisplayModeDescription, ModeTable, ModePatch, IO<T>> body)
        => Based(mode.Base, mode.AsRegistered, draft =>
            from required in mode.Pipeline.Traverse(pipeline => Native.Available
                ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => HostNative.rhino_display_pipeline_find(pipeline.Id)))
                : IO.fail<Unit>(Native.Unavailable)).As()
            from staged in Staged(draft, mode.Style.Implied(), mode.Steps, (stated, typed) => mode.Overrides(stated, typed, package))
            from overlaid in Native.Available ? Overlay(draft, staged.Patch.Table) : unitIO
            from canonical in staged.Patch.Table.Rows.IsEmpty || !Native.Available ? IO.pure(staged.Rows.With(staged.Patch.Table)) : Rows(draft)
            from accepted in IO.lift(() => staged.Patch.Verify(mode.Base, canonical))
            from result in body(draft, canonical, staged.Patch)
            select result);

    internal static IO<(ModeTable Rows, ViewportStyle Unstored, ModePatch Patch)> Prepared(DisplayModeDefinition mode, FolderPath package)
        => Configured(mode, Some(package), static (draft, rows, patch) => Style(draft).Map(style => (rows, ModeSettings.Unstored(style), patch)));

    internal static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body) => Configured(mode, None, (draft, _, _) => body(draft));

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, ViewportStyle unstored, Func<DisplayModeDescription, IO<T>> body)
        => Based(mode.Base, mode.AsRegistered, draft =>
            from staged in Staged(draft, mode.Style.Implied(), mode.Steps, static (_, _) => ModePatch.Empty)
            from overlaid in Read(draft, before => Overlay(draft, table.Unregistered) >> Relit(draft, before.Lights))
            from restored in Applied(draft, unstored)
            from result in body(draft)
            select result);

    // --- [PUBLISHED]

    internal static IO<ViewportStyle> Unstored(Guid id, ViewportStyle stated, bool live)
        => s_published.Value.Find(id).Filter(_ => live).Match(
            Some: published => DisplayModes.With(id, draft => Style(draft).Map(ModeSettings.Unstored)).Map(shown => shown.Rebased(published.IfNone(stated), stated)),
            None: () => IO.pure(stated with { Lighting = new ViewportLighting() }));

    internal static IO<Unit> Stated(Guid id, ViewportStyle unstored)
        => when(Native.Available, s_published.SwapIO(held => held.AddOrUpdate(id, Some(unstored))).Map(unit)).As();

    // --- [UPDATES]

    internal static IO<Option<Guid>> Restore(Guid id) => With(id, shipped: true, Publish);

    internal static IO<Option<Guid>> Edit(Guid id, ViewportStyle style, HashMap<ModeKey, string> rows, Seq<Step<DisplayModeDescription>> steps) {
        return (style.IsEmpty && rows.IsEmpty && steps.IsEmpty, Native.Available) switch {
            (true, _) => IO.pure(Option<Guid>.None),
            (_, true) => DisplayModes.With(id, draft =>
                from staged in Edited(draft)
                from overlaid in Overlay(draft, staged.Patch.Table)
                from canonical in staged.Patch.Keys.IsEmpty ? IO.pure(ModeTable.Unconfigured) : Rows(draft)
                from accepted in IO.lift(() => staged.Patch.Verify(id, canonical))
                from published in Publish(draft)
                select published),
            _ => from staged in DisplayModes.With(id, draft => Edited(draft).Bind(held => held.Patch.Table.Rows.IsEmpty
                     ? IO.lift(() => Fault.Unless(DisplayModeDescription.UpdateDisplayMode(draft, bSave: false), RhinoReason.Declined, id)).Map(_ => held)
                     : IO.pure(held)))
                 from changed in staged.Patch.Table.Rows.IsEmpty ? IO.pure(Some(id)) : Reimported(staged)
                 select changed,
        };

        IO<(ModeTable Rows, ModePatch Patch)> Edited(DisplayModeDescription draft)
            => Staged(draft, style.Implied(), steps, (stated, typed) => ModePatch.Of(ModeValue.Overlaid(stated, ModeValue.Stated(rows)), typed));

        IO<Option<Guid>> Reimported((ModeTable Rows, ModePatch Patch) staged)
            => from before in DisplayModes.With(id, Rows)
               from after in Imported(id, Some(before), staged.Patch with { Table = staged.Rows.With(staged.Patch.Table) })
               select Conversions.Present(after != before, id);
    }

    internal static IO<Option<Guid>> Apply(Guid id, DisplayModeDefinition mode, Option<ModeTable> live, ModePatch patch, ViewportStyle unstored)
        => Native.Available
            ? Detached(mode, patch.Table, unstored, source => Installed(id, mode.Base, live.IsSome, persistent: true, target =>
                IO.lift(() => Write(target, patch.Table.Registered, appearance: source)) >>
                Rows(target).Bind(rows => IO.lift(() => patch.Verify(id, rows))) >> Publish(target)))
            : Imported(id, live, patch).Map(after => Conversions.Present(live != Some(after), id));

    internal static IO<Guid> Temporary(DisplayModeDefinition mode)
        => Configured(mode, None, (source, rows, patch) =>
            from id in IO.lift(Guid.NewGuid)
            from registration in IO.lift(ModePatch.Of((mode with { InMenu = false }).Registration))
            from written in Native.Available
                ? Installed(id, mode.Base, exists: false, persistent: false, target => IO.lift(() => Write(target, registration.Table, appearance: source)) >> Publish(target))
                : Imported(id, None, (patch with { Table = rows }).With(registration)).Map(_ => Some(id))
            select id).OnMainThread;

    private static IO<T> Installed<T>(Guid id, Guid basis, bool exists, bool persistent, Func<DisplayModeDescription, IO<T>> body)
        => exists ? DisplayModes.With(id, body) :
            (IO.lift(() => Native.Value<Unit>(id, _ => HostNative.rhino_display_mode_copy(basis, id, persistent)))
             >> DisplayModes.With(id, body).Catch(error =>
                 Delete(id).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))).OnMainThread.Uninterrupted;

    internal static IO<Unit> Delete(Guid id)
        => IO.lift(() => Fault.Unless(DisplayModeDescription.DeleteDisplayMode(id), RhinoReason.Declined, id)).OnMainThread
            >> s_published.SwapIO(held => held.Remove(id)).Map(unit);

    private static unsafe IO<Option<Guid>> Publish(DisplayModeDescription draft)
        => (from published in IO.lift(() => Native.Value<rhino_mode_publication>(draft.Id,
                value => HostNative.rhino_display_mode_publish((DisplayAttrsMgrListDesc*)Pointer(draft), value), draft))
            from noted in s_published.SwapIO(held => held.TryAdd(draft.Id, Option<ViewportStyle>.None))
            from signaled in when(published is rhino_mode_publication.payload, IO.lift(() => DisplayModes.Raise([draft.Id]))).As()
            select Conversions.Present(published is not rhino_mode_publication.unchanged, draft.Id)).OnMainThread.Uninterrupted;

    // --- [FILES]

    internal static IO<Unit> Export(DisplayModeDescription mode, FilePath file)
        => Calls.Accepted(() => DisplayModeDescription.ExportToFile(mode, file.To())) >> IO.lift(() =>
            File.WriteAllText(file.To(), ModeTable.Parse(File.ReadAllText(file.To())).Rows.Named(mode.EnglishName).Rendered(mode.Id), Encoding.UTF8));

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

    // --- [NATIVE]

    internal static nint Pointer(DisplayModeDescription draft) => NonConstPointer(draft);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(NonConstPointer))]
    private static extern nint NonConstPointer(DisplayModeDescription draft);

    internal static unsafe IO<HashSet<Guid>> Pipelines
        => IO.lift(static () => Native.Rows<Guid, Guid>(nameof(Pipelines), static id => id, static rows => HostNative.rhino_display_mode_pipelines_read(*rows))
            .Map(static rows => toHashSet(rows))).OnMainThread;

    internal static unsafe IO<T> Read<T>(
        DisplayModeDescription draft, Func<(ModeTable Rows, rhino_mode_settings Settings, Seq<(Guid Id, Light Light)> Lights), IO<T>> body) {
        return Scopes.Captured(IO.lift(Whole), static read => read.Lights.Select(static row => row.Light)).Bind(body).Bracket().OnMainThread;

        Fin<(ModeTable Rows, rhino_mode_settings Settings, Seq<(Guid Id, Light Light)> Lights)> Whole() {
            using RowReceiver<Seq<(ModeKey Key, string Value)>> rows = RowReceiver.Of<rhino_mode_row, (ModeKey Key, string Value)>(
                draft.Id, static row => (new ModeKey(Conversions.Present(Native.Text(row.section)), Native.Text(row.key)), Native.Text(row.value)));
            using RowReceiver<Seq<(Guid Id, Light Light)>> lights = RowReceiver.Geometry<Guid, (Guid Id, Light Light)>(draft.Id,
                static (id, geometry) => geometry.ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(value => Conversions.Cast<Light>(value, id)).Map(light => (id, light)));
            Fin<rhino_mode_settings> called = lights.Explained(Native.Value<rhino_mode_settings>(draft.Id,
                settings => HostNative.rhino_display_mode_read((DisplayAttrsMgrListDesc*)Pointer(draft), settings, rows.Rows, lights.Rows), draft));
            return from table in rows.Take(called)
                   from rig in lights.Take(called)
                   from settings in called
                   select (new ModeTable(toHashMap(table)), settings, rig);
        }
    }

    internal static unsafe Fin<Unit> Write(DisplayModeDescription draft, Option<ModeTable> table = default, Option<Seq<Light>> lights = default,
        Option<rhino_mode_settings> settings = default, Option<DisplayModeDescription> appearance = default, bool builtIn = false) {
        ModeRow[] stated = table.Map(static held => held.Ordered).IfNone([]);
        char[] characters = GC.AllocateUninitializedArray<char>(stated.Sum(static row => row.Length));
        rhino_mode_row[] rows = GC.AllocateUninitializedArray<rhino_mode_row>(stated.Length);
        nint[] rig = [.. lights.IfNone([]).Map(static light => Interop.NativeGeometryConstPointer(light))];
        fixed (char* start = characters)
        fixed (rhino_mode_row* first = rows)
        fixed (nint* lamps = rig) {
            ushort* cursor = (ushort*)start;
            foreach ((int index, ModeRow row) in stated.Index()) {
                rows[index] = row.Encode(cursor);
                cursor += row.Length;
            }

            rhino_mode_edit edit = new() {
                appearance = (DisplayAttrsMgrListDesc*)appearance.Map(Pointer).IfNone(nint.Zero), built_in_appearance = builtIn,
                lights = (ON_Light**)lamps, light_count = (nuint)rig.Length, replaces_lights = lights.IsSome,
                rows = first, row_count = (nuint)rows.Length,
            };
            return Native.Sent(settings, held => Native.Sent<rhino_mode_edit, Fin<Unit>>(edit with { settings = held }, whole =>
                Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_edit_apply((DisplayAttrsMgrListDesc*)Pointer(draft), whole), draft, appearance, lights)));
        }
    }
}
