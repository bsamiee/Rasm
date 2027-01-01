using System.Globalization;
using System.Text;
using Rasm.Editing;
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

internal sealed record ModeAppearance(Guid Id, Preference<Option<Seq<ModeRow>>> Entry, Preference<Option<ViewportStyle>> Edits, Option<Preference<Option<ViewportStyle>>> Definition) {
    private static readonly Ref<HashMap<Guid, Owned<ModeAppearance>>> s_modes = Ref(HashMap<Guid, Owned<ModeAppearance>>());
    private static readonly AsyncLocal<Guid> s_applying = new();

    internal static ModeAppearance Of(Guid id, SettingsNode records, bool standalone) {
        SettingsNode node = standalone ? records.Child(nameof(DisplayModes.Ensure)) : records;
        Key key = new Key.Named(id.ToString("D"));
        Preference<Option<ViewportStyle>> Style(string name) => Preference.Stored<ViewportStyle>(node.Child(name), key);
        return new(id, Preference.Stored<Seq<ModeRow>>(node, key), Style(nameof(Edits)), standalone ? Some(Style(nameof(Definition))) : None);
    }

    internal IO<Option<ModeTable>> Recorded => Entry.Read.Map(static rows => rows.Map(static held => ModeTable.Of(held)))
        | @catch(static error => error.Only(RhinoReason.Unreadable), IO.pure(Option<ModeTable>.None));

    internal IO<Unit> Forget => Clear >> Entry.Write(None);
    private IO<Unit> Clear => Scopes.Clear(s_modes, Id) >> Edits.Write(None) >> Definition.Traverse(static entry => entry.Write(None)).As().Map(unit);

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
        => from stored in Definition.Filter(_ => Native.Available && !s_modes.Value.ContainsKey(Id)).Traverse(static entry => entry.Read).As()
           from opened in stored.Flatten().Traverse(stated =>
               from style in Over(stated)
               from changed in ModeStore.Reapply(Id, style)
               from followed in Follow(stated)
               select changed).As()
           select opened.Flatten();

    internal static IO<Unit> Reset(Guid id) => s_modes.Value.Find(id).Match(Some: static held => held.Value.Clear, None: static () => unitIO);
    internal static IO<Option<Guid>> Apply(Guid id, IO<Option<Guid>> publish) => publish.Holding(s_applying, id);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeStore {

    // --- [READS]

    internal static IO<Option<ModeTable>> Existing(Guid id)
        => DisplayModes.With(id, Rows).Map(Some) | @catch(static error => error.Only(RhinoReason.Missing), IO.pure(Option<ModeTable>.None));

    internal static IO<T> With<T>(Guid id, bool builtIn, Func<DisplayModeDescription, IO<T>> body) => DisplayModes.With(id, draft => (builtIn ? LoadBuiltIn(draft) : unitIO) >> body(draft));
    private static IO<Unit> LoadBuiltIn(DisplayModeDescription draft) => IO.lift(() => Write(draft, builtIn: true));

    private static IO<T> Based<T>(Guid id, bool registered, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(id, draft => (registered || !Native.Available ? unitIO : LoadBuiltIn(draft) | @catch(static error => error.Only(RhinoReason.Missing), unitIO)) >> body(draft));

    internal static unsafe IO<ModeTable> Rows(DisplayModeDescription draft)
        => (Native.Available
            ? IO.lift(() => Native.Rows<rhino_mode_row, (ModeKey Key, string Value)>(draft.Id, Row,
                rows => NativeMethods.rhino_display_mode_read((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), settings: null, *rows, default), draft)
                .Map(static rows => new ModeTable(toHashMap(rows))))
            : Scoped(file => Exported(draft, file))).OnMainThread;

    private static (ModeKey Key, string Value) Row(rhino_mode_row row)
        => (new ModeKey(Conversions.Present(Native.Text(row.section)), Native.Text(row.key)), Native.Text(row.value));

    internal static unsafe IO<(ModeTable Rows, ViewportStyle Style, rhino_mode_settings Settings)> Shown(DisplayModeDescription draft, Option<ViewportStyle> edit = default) {
        bool native = Native.Available;
        bool includeLights = edit.ForAll(static style => style.Lighting.Lights.IsSome);
        return (from read in native
                    ? Scopes.Captured(IO.lift(Whole), static read => read.Lights.AsEnumerable())
                    : Rows(draft).Map(static rows => (Rows: rows, Settings: default(rhino_mode_settings), Lights: Seq<Light>()))
                let basis = native ? new ViewportStyle {
                    Background = new() { Renderer = Some((RendererBackground)read.Settings.background_style) },
                    Lighting = new() { Lights = includeLights ? ViewportLight.Read(read.Lights) : None },
                    Contours = read.Settings.has_iso ? ViewportContours.Read(read.Settings.iso) : new ViewportContours { Enabled = false },
                    Rendering = new() {
                        SsaoRadiusMultiplier = read.Settings.ssao_radius_multiplier,
                        CustomRenderMeshes = Some(read.Settings.custom_render_meshes),
                        PostGamma = Some(read.Settings.post_gamma),
                    },
                } : new ViewportStyle()
                from style in IO.lift(() => ModeSettings.Read(draft.DisplayAttributes, read.Rows, basis, constants: edit.IsSome))
                select (read.Rows, style, read.Settings)).Bracket().OnMainThread;

        Fin<(ModeTable Rows, rhino_mode_settings Settings, Seq<Light> Lights)> Whole() {
            using RowReceiver<Seq<Light>>? lights = includeLights ? RowReceiver.Geometry<Guid, Light>(draft.Id,
                static (id, geometry) => geometry.ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(value => Conversions.Cast<Light>(value, id))) : null;
            Fin<(rhino_mode_settings Value, Seq<(ModeKey Key, string Value)> Rows)> called = Native.Rows<rhino_mode_settings, rhino_mode_row, (ModeKey Key, string Value)>(
                draft.Id, Row, (settings, rows) => NativeMethods.rhino_display_mode_read((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), settings, rows, lights?.Rows ?? default), draft);
            return from read in lights?.Explained(called) ?? called
                   let table = new ModeTable(toHashMap(read.Rows))
                   from rig in lights?.Take(called) ?? Seq<Light>()
                   select (table, read.Value, rig);
        }
    }

    internal static IO<DisplayModeDefinition> Defined(Guid id, ModeTable rows, Option<ViewportStyle> read)
        => from catalog in DisplayModes.Catalog
           from basis in IO.lift(() => Seq(rows.Id(ModeKey.DerivedFrom), Some(id)).Somes()
               .Find(found => catalog.Exists(mode => mode.Id == found)).IfNone(static () => DisplayModeDescription.ShadedId))
           from whole in read.Match(Some: IO.pure, None: () => Based(basis, registered: false, draft => Overlay(draft, rows.Unregistered) >> ViewportStyle.Read(draft)))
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

    private static IO<HashMap<ModeKey, ModeValue>> Applied(DisplayModeDescription draft, ViewportStyle style, Seq<Step<DisplayModeDescription>> steps = default)
        => from stated in style.IsEmpty ? IO.pure(HashMap<ModeKey, ModeValue>()) :
            (from held in Shown(draft, style)
             let change = style - held.Style
             let settings = Settled(held.Settings, held.Style.Contours, change)
             from lights in change.Lighting.Lights.Traverse(static rig => rig.Map(static (light, index) => Scopes.Acquired(IO.lift(() => light.Geometry(LightId(index))))).Strict().MapM(identity)).As()
             from written in when(settings.IsSome || lights.IsSome, IO.lift(() => Write(draft, lights: lights, settings: settings))).As()
             from rows in IO.lift(() => ModeSettings.Write(draft.DisplayAttributes, change))
             select rows).Bracket()
           from stepped in steps.IsEmpty ? unitIO : EditStage.InPlace<DisplayModeDescription>().Apply(draft, steps).Map(unit)
           select stated;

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

    private static IO<(ModeTable Rows, ModePatch Patch)> Staged(DisplayModeDescription draft, ViewportStyle style, Seq<Step<DisplayModeDescription>> steps,
        Func<HashMap<ModeKey, ModeValue>, ModeTable, Fin<ModePatch>> patched)
        => from stated in Applied(draft, style, steps)
           from typed in Rows(draft)
           from patch in IO.lift(() => patched(stated, typed))
           select (typed, patch);

    private static IO<Unit> Overlay(DisplayModeDescription draft, ModeTable table)
        => table.Rows.IsEmpty ? unitIO : IO.lift(() => Write(draft, table)).OnMainThread;

    private static IO<T> Configured<T>(DisplayModeDefinition mode, Option<FolderPath> package, Func<DisplayModeDescription, ModePatch, IO<T>> body)
        => Based(mode.Base, mode.AsRegistered, draft =>
            from required in mode.Pipeline.Traverse(pipeline => Native.Available
                ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => NativeMethods.rhino_display_pipeline_find(pipeline.Id)))
                : IO.fail<Unit>(Native.Unavailable)).As()
            from staged in Staged(draft, mode.Style.Implied(), mode.Steps, (stated, typed) => mode.Overrides(stated, typed, package))
            from overlaid in Native.Available ? Overlay(draft, staged.Patch.Table) : unitIO
            from canonical in staged.Patch.Table.Rows.IsEmpty || !Native.Available ? IO.pure(staged.Rows.With(staged.Patch.Table)) : Rows(draft)
            from accepted in IO.lift(() => staged.Patch.Verify(mode.Base, canonical))
            from result in body(draft, staged.Patch with { Table = canonical })
            select result);

    internal static IO<(ModePatch Patch, ViewportStyle Unstored)> Prepared(DisplayModeDefinition mode, FolderPath package)
        => Configured(mode, Some(package), static (draft, patch) => ViewportStyle.Read(draft).Map(style => (patch, ModeSettings.Unstored(style))));

    internal static IO<T> Preview<T>(DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body) => Configured(mode, None, (draft, _) => body(draft));

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, ViewportStyle unstored, Func<DisplayModeDescription, IO<T>> body)
        => Based(mode.Base, mode.AsRegistered, draft =>
            from staged in Applied(draft, mode.Style.Implied(), mode.Steps)
            from overlaid in Overlay(draft, table.Unregistered)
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
            _ => DisplayModes.With(id, draft => Edited(draft).Bind(held => held.Patch.Table.Rows.IsEmpty
                     ? IO.lift(() => Fault.Unless(DisplayModeDescription.UpdateDisplayMode(draft, bSave: false), RhinoReason.Declined, id)).Map(_ => held)
                     : IO.pure(held)))
                 .Bind(staged => staged.Patch.Table.Rows.IsEmpty ? IO.pure(Some(id)) : Reimported(staged)),
        };

        IO<(ModeTable Rows, ModePatch Patch)> Edited(DisplayModeDescription draft)
            => Staged(draft, style.Implied(), steps, (stated, typed) => ModePatch.Of(stated.AddOrUpdateRange(ModeValue.Stated(rows).AsIterable()), typed));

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
        => Configured(mode, None, (source, patch) =>
            from id in IO.lift(Guid.NewGuid)
            from registration in IO.lift(ModePatch.Of((mode with { InMenu = false }).Registration))
            from written in Native.Available
                ? Installed(id, mode.Base, exists: false, persistent: false, target => IO.lift(() => Write(target, registration.Table, appearance: source)) >> Publish(target))
                : Imported(id, None, patch.With(registration)).Map(_ => Some(id))
            select id).OnMainThread;

    private static IO<T> Installed<T>(Guid id, Guid basis, bool exists, bool persistent, Func<DisplayModeDescription, IO<T>> body)
        => exists ? DisplayModes.With(id, body) :
            (IO.lift(() => Native.Value<Unit>(id, _ => NativeMethods.rhino_display_mode_copy(basis, id, persistent)))
             >> Scopes.Restoring(DisplayModes.With(id, body), Delete(id))).OnMainThread.Uninterrupted;

    internal static IO<Unit> Delete(Guid id)
        => IO.lift(() => Fault.Unless(DisplayModeDescription.DeleteDisplayMode(id), RhinoReason.Declined, id)).OnMainThread;

    private static unsafe IO<Option<Guid>> Publish(DisplayModeDescription draft)
        => (from published in IO.lift(() => Native.Value<rhino_mode_publication>(draft.Id,
                value => NativeMethods.rhino_display_mode_publish((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), value), draft))
            from signaled in when(published is rhino_mode_publication.payload, IO.lift(() => DisplayModes.Raise([draft.Id]))).As()
            select Conversions.Present(published is not rhino_mode_publication.unchanged, draft.Id)).OnMainThread.Uninterrupted;

    // --- [FILES]

    internal static IO<Unit> Export(DisplayModeDescription mode, FilePath file)
        => Exported(mode, file).Bind(rows => IO.lift(() => File.WriteAllText(file.To(), rows.Rendered(mode.Id), Encoding.UTF8)));

    private static IO<ModeTable> Exported(DisplayModeDescription mode, FilePath file)
        => Calls.Accepted(() => DisplayModeDescription.ExportToFile(mode, file.To())) >> IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())).Rows.Named(mode.EnglishName));

    private static IO<ModeTable> Imported(Guid id, Option<ModeTable> before, ModePatch patch)
        => Scoped(file => DisplayModes.Catalog.Bind(catalog => {
            HashSet<Guid> installed = toHashSet(catalog.Map(static mode => mode.Id));
            IO<Unit> Load(ModeTable rows)
                => from written in IO.lift(() => File.WriteAllText(file.To(), rows.Rendered(id), Encoding.UTF8))
                   from imported in IO.lift(() => Conversions.Present(DisplayModeDescription.ImportFromFile(file.To())).ToFin(Fault.Of(RhinoReason.Declined, id)))
                   from matched in Scopes.Restoring(IO.lift(Fault.Unless(imported == id, RhinoReason.Mismatched, (id, imported))), when(!installed.Contains(imported), Delete(imported)).As())
                   select matched;

            return Scopes.Restoring(
                from loaded in Load(patch.Table)
                from applied in DisplayModes.With(id, Rows)
                from accepted in IO.lift(patch.Verify(id, applied))
                select applied,
                Existing(id).Bind(current => current == before ? unitIO : before.Match(Some: Load, None: () => Delete(id)))).Uninterrupted;
        })).OnMainThread;

    private static IO<T> Scoped<T>(Func<FilePath, IO<T>> body)
        => IO.lift(static () => Directory.CreateTempSubdirectory(nameof(DisplayModes))).Bind(folder =>
            IO.lift(() => FilePath.From(Path.Join(folder.FullName, $"{nameof(DisplayModes)}.ini"))).Bind(body)
                .Ensuring(IO.lift(() => folder.Delete(recursive: true))));

    // --- [NATIVE]

    internal static unsafe IO<HashSet<Guid>> Pipelines
        => IO.lift(static () => Native.Rows<Guid, Guid>(nameof(Pipelines), static id => id, static rows => NativeMethods.rhino_display_mode_pipelines_read(*rows))
            .Map(static rows => toHashSet(rows))).OnMainThread;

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
                appearance = (DisplayAttrsMgrListDesc*)appearance.Map(static mode => mode.NonConstPointer()).IfNone(nint.Zero), built_in_appearance = builtIn,
                lights = (ON_Light**)lamps, light_count = (nuint)rig.Length, replaces_lights = lights.IsSome,
                rows = first, row_count = (nuint)rows.Length,
            };
            return Native.Sent(settings, held => Native.Sent<rhino_mode_edit, Fin<Unit>>(edit with { settings = held }, whole =>
                Native.Value<Unit>(draft.Id, _ => NativeMethods.rhino_display_mode_edit_apply((DisplayAttrsMgrListDesc*)draft.NonConstPointer(), whole), draft, appearance, lights)));
        }
    }
}
