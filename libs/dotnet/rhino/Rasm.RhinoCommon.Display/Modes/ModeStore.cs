using System.Globalization;
using System.Text;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ModeAppearance(Guid Id, Preference<Option<ViewportStyle>> Edits, Option<Preference<Option<ViewportStyle>>> Definition) {
    private static readonly Ref<HashMap<Guid, Owned<ModeAppearance>>> s_modes = Ref(HashMap<Guid, Owned<ModeAppearance>>());
    private static readonly System.Threading.AsyncLocal<Guid> s_applying = new();

    internal IO<ViewportStyle> Over(ViewportStyle stated)
        => Edits.Read.Map(edits => edits.Map(change => change.Rebased(new ViewportStyle(), stated)).IfNone(stated));

    internal IO<Unit> Follow(ViewportStyle stated)
        => (from written in Definition.Traverse(entry => entry.Write(Some(stated))).As()
            from subscribed in Scopes.Replace(s_modes, Id,
                from scope in IO.env
                from ended in Scopes.Released(s_modes.Exchange(modes => modes.Find(Id).Exists(held => ReferenceEquals(held.Scope, scope)) ? modes.Remove(Id) : modes).Map(unit))
                from changed in (DisplayModes.Changed + ApplicationEvents.DisplayModeSettingsChanged)
                    .Choose(id => Conversions.Present(id == Id && id != s_applying.Value, id))
                    .Within(id => DisplayModes.Style(id).Map(style => ModeSettings.Unstored(style) - stated)
                        .Bind(change => Edits.Write(Conversions.Present(!change.IsEmpty, change))))
                select this)
            select unit).Scoped();

    internal IO<Option<Guid>> Reopen()
        => Native.Available && !s_modes.Value.ContainsKey(Id)
            ? Definition.Match(
                Some: entry => entry.Read.Bind(held => held.Match(
                    Some: stated => from style in Over(stated)
                                    from changed in ModeStore.Reapply(Id, style)
                                    from followed in Follow(stated)
                                    select changed,
                    None: static () => IO.pure(Option<Guid>.None))),
                None: static () => IO.pure(Option<Guid>.None))
            : IO.pure(Option<Guid>.None);

    internal IO<Unit> Forget => Scopes.Clear(s_modes, Id) >> Edits.Write(None) >> Definition.Traverse(static entry => entry.Write(None)).As().Map(unit);

    internal static IO<Unit> Reset(Guid id) => s_modes.Value.Find(id).Match(Some: static held => held.Value.Forget, None: static () => unitIO);

    internal static IO<Option<Guid>> Apply(Guid id, IO<Option<Guid>> publish) => publish.Holding(s_applying, id);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeStore {
    // --- [READS]

    internal static unsafe IO<Guid> Concept
        => (Native.Available
            ? IO.lift(static () => Native.Value<Guid>(nameof(Concept), DisplayNative.rhino_display_mode_concept_read))
            : Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
                .Bind(static modes => IO.lift(() => modes.Filter(static mode => string.Equals(mode.EnglishName, nameof(Concept), StringComparison.Ordinal))
                    .Head.Map(static mode => mode.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(Concept))))).Bracket())
            .OnMainThread;

    internal static IO<Option<ModeTable>> Existing(Guid id)
        => DisplayModes.With(id, Rows).Map(Some) | @catch(static error => error.Only(RhinoReason.Missing), IO.pure(Option<ModeTable>.None));

    internal static IO<T> With<T>(Guid id, bool builtIn, Func<DisplayModeDescription, IO<T>> body) => DisplayModes.With(id, draft => (builtIn ? LoadBuiltIn(draft) : unitIO) >> body(draft));

    private static IO<Unit> LoadBuiltIn(DisplayModeDescription draft) => IO.lift(() => Write(draft, builtIn: true));

    private static IO<T> Based<T>(Guid id, bool registered, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(id, draft => (registered || !Native.Available ? unitIO : LoadBuiltIn(draft) | @catch(static error => error.Only(RhinoReason.Missing), unitIO)) >> body(draft));

    internal static IO<ModeTable> Rows(DisplayModeDescription draft)
        => (Native.Available
            ? Read(draft, static read => IO.pure(read.Rows))
            : Scoped(file => Export(draft, file).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())).Rows)))).OnMainThread;

    internal static IO<ViewportStyle> Style(DisplayModeDescription draft) => Shown(draft).Map(static shown => shown.Style);

    private static IO<(ViewportStyle Style, rhino_mode_settings Settings)> Shown(DisplayModeDescription draft)
        => (Native.Available
            ? Read(draft, read => IO.lift(() => (ModeSettings.Read(draft.DisplayAttributes, read.Rows, new ViewportStyle {
                Background = new() { Renderer = Some((RendererBackground)read.Settings.background_style) },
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
        => Conversions.Present(change.Contours != new ViewportContours() || change.Background.Renderer.IsSome
                || change.Rendering is { SsaoRadiusMultiplier.IsSome: true } or { CustomRenderMeshes.IsSome: true } or { PostGamma.IsSome: true }, change.Contours)
            .Map(contours => Contoured(held, contours)).Map(contours => settings with {
                ssao_radius_multiplier = change.Rendering.SsaoRadiusMultiplier.IfNone(settings.ssao_radius_multiplier),
                custom_render_meshes = change.Rendering.CustomRenderMeshes.IfNone(settings.custom_render_meshes),
                post_gamma = change.Rendering.PostGamma.IfNone(settings.post_gamma),
                background_style = change.Background.Renderer.Map(static style => (int)style).IfNone(settings.background_style),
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
                ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => DisplayNative.rhino_display_pipeline_find(pipeline.Id)))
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

    // --- [UPDATES]

    internal static IO<Option<Guid>> Restore(Guid id)
        => from changed in ModeAppearance.Apply(id, With(id, builtIn: true, Publish))
           from reset in ModeAppearance.Reset(id)
           select changed;

    internal static IO<Option<Guid>> Reapply(Guid id, ViewportStyle style)
        => DisplayModes.With(id, draft => Applied(draft, style).Bind(_ => Publish(draft)));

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
            ? ModeAppearance.Apply(id, Detached(mode, patch.Table, unstored, source => Installed(id, mode.Base, live.IsSome, persistent: true, target =>
                IO.lift(() => Write(target, patch.Table.Registered, appearance: source)) >>
                Rows(target).Bind(rows => IO.lift(() => patch.Verify(id, rows))) >> Publish(target))))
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
            (IO.lift(() => Native.Value<Unit>(id, _ => DisplayNative.rhino_display_mode_copy(basis, id, persistent)))
             >> DisplayModes.With(id, body).Catch(error =>
                 Delete(id).MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error))).OnMainThread.Uninterrupted;

    internal static IO<Unit> Delete(Guid id)
        => IO.lift(() => Fault.Unless(DisplayModeDescription.DeleteDisplayMode(id), RhinoReason.Declined, id)).OnMainThread;

    private static unsafe IO<Option<Guid>> Publish(DisplayModeDescription draft)
        => (from published in IO.lift(() => Native.Value<rhino_mode_publication>(draft.Id,
                value => DisplayNative.rhino_display_mode_publish((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), value), draft))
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

    internal static unsafe IO<HashSet<Guid>> Pipelines
        => IO.lift(static () => Native.Rows<Guid, Guid>(nameof(Pipelines), static id => id, static rows => DisplayNative.rhino_display_mode_pipelines_read(*rows))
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
                settings => DisplayNative.rhino_display_mode_read((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), settings, rows.Rows, lights.Rows), draft));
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
                Native.Value<Unit>(draft.Id, _ => DisplayNative.rhino_display_mode_edit_apply((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), whole), draft, appearance, lights)));
        }
    }
}
