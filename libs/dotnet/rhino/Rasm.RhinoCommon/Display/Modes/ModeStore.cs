using System.Drawing;
using System.Runtime.CompilerServices;
using System.Text;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Runtime;
using UUIDNext;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ModeStore {
    private static readonly Atom<HashSet<Guid>> s_published = Atom(HashSet<Guid>());

    // --- [READS]

    internal static unsafe IO<Guid> Concept
        => (Native.Available
            ? IO.lift(static () => Native.Value<Guid>(nameof(Concept), HostNative.rhino_display_mode_concept_read))
            : Scopes.Acquired(Calls.Many(static () => DisplayModeDescription.GetDisplayModes()))
                .Bind(static modes => IO.lift(() => modes.Filter(static mode => string.Equals(mode.EnglishName, nameof(Concept), StringComparison.Ordinal))
                    .Head.Map(static mode => mode.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(Concept))))).Bracket())
            .OnMainThread;

    internal static IO<ModeTable> Keys(Guid id) => DisplayModes.With(id, Rows);

    internal static IO<Option<ModeTable>> Existing(Guid id)
        => Keys(id).Map(Some) | @catch(static error => error.Only(RhinoReason.Missing), IO.pure(Option<ModeTable>.None));

    internal static IO<T> WithBasis<T>(Guid id, Option<DisplayModeBasis> basis, Func<DisplayModeDescription, IO<T>> body)
        => DisplayModes.With(id, draft => Basis(id, basis, unitIO, Defaults(draft)) >> body(draft));

    internal static IO<ModeTable> Basis(Guid id, Option<DisplayModeBasis> basis) => WithBasis(id, basis, Rows);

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

    internal static unsafe IO<ModeTable> Rows(DisplayModeDescription draft)
        => (Native.Available
            ? IO.lift(() => Native.Rows<rhino_mode_row, (ModeKey Key, string Value)>(
                    draft.Id,
                    static row => (new ModeKey(Conversions.Present(Native.Text(row.section)), Native.Text(row.key)), Native.Text(row.value)),
                    rows => HostNative.rhino_display_mode_draft_rows_read((void*)Pointer(draft), *rows), draft)
                .Map(static rows => new ModeTable(toHashMap(rows))))
            : Scoped(file => Export(draft, file).Bind(_ => IO.lift(() => ModeTable.Parse(File.ReadAllText(file.To())).Rows)))).OnMainThread;

    internal static IO<ViewportStyle> Style(DisplayModeDescription draft)
        => (from rows in Rows(draft)
            from native in Native.Available ? NativeStyle(draft) : IO.pure(new ViewportStyle())
            from style in IO.lift(() => ModeSettings.Read(draft.DisplayAttributes, rows, native))
            select style).OnMainThread;

    private static IO<ViewportStyle> NativeStyle(DisplayModeDescription draft)
        => from rendering in IO.lift(() => ReadRendering(draft))
           from contours in IO.lift(() => ReadIso(draft))
           from lights in DisplayModes.LightRig(draft, static held => IO.pure(ViewportLight.Read(held)))
           select new ViewportStyle {
               Lighting = new() { Lights = lights },
               Contours = contours.IfNone(static () => new ViewportContours { Enabled = false }),
               Rendering = new() {
                   SsaoRadiusMultiplier = rendering.ssao_radius_multiplier,
                   CustomRenderMeshes = Some<bool>(rendering.custom_render_meshes),
                   PostGamma = Some<bool>(rendering.post_gamma),
               },
           };

    internal static IO<ViewportStyle> Unstored(Guid id) => DisplayModes.With(id, draft => Style(draft).Map(ModeSettings.Unstored));

    internal static bool IsPublished(Guid id) => s_published.Value.Contains(id);

    internal static IO<DisplayModeDefinition> Defined(Guid id, ModeTable rows, Option<ViewportStyle> read)
        => from catalog in DisplayModes.Catalog
           from basis in IO.lift(() => Seq(rows.Rows.Find(ModeKey.DerivedFrom).Bind(parseGuid), Some(id)).Somes()
               .Find(found => catalog.Exists(mode => mode.Id == found)).IfNone(static () => DisplayModeDescription.ShadedId))
           from whole in read.Match(Some: IO.pure, None: () => WithBasis(basis, None, draft => Overlay(draft, rows.Unregistered) >> Style(draft)))
           let style = whole with { Background = whole.Background with { Picture = whole.Background.Picture.Filter(File.Exists) } }
           from styled in WithBasis(basis, None, draft => Staged(draft, style, [], static (stated, typed) => ModePatch.Of(stated, typed))
               .Bind(staged => Overlay(draft, staged.Patch.Table)) >> Rows(draft))
           select new DisplayModeDefinition(rows.Rows.Find(ModeKey.Name).IfNone(id.ToString("D")), basis) {
               Identity = id,
               InMenu = rows.Rows.Find(ModeKey.AddToMenu).Bind(ModeValue.ReadFlag).IfNone(noneValue: true),
               Style = style,
               Rows = rows.Unregistered.Rows.Filter((key, text) => styled.Rows.Find(key) != Some(text)).Map(static text => (ModeValue)text),
           };

    // --- [STAGING]

    private static IO<HashMap<ModeKey, ModeValue>> Applied(DisplayModeDescription draft, ViewportStyle style)
        => style.IsEmpty ? IO.pure(HashMap<ModeKey, ModeValue>()) :
            from held in Style(draft)
            let change = style - ModeSettings.Read(draft.DisplayAttributes, ModeTable.Unconfigured, held, constants: true)
            from rendered in when(change.Rendering is { SsaoRadiusMultiplier.IsSome: true } or { CustomRenderMeshes.IsSome: true } or { PostGamma.IsSome: true },
                IO.lift(() => ReadRendering(draft).Bind(settings => WriteRendering(draft, settings with {
                    ssao_radius_multiplier = change.Rendering.SsaoRadiusMultiplier.IfNone(settings.ssao_radius_multiplier),
                    custom_render_meshes = change.Rendering.CustomRenderMeshes.IfNone(settings.custom_render_meshes),
                    post_gamma = change.Rendering.PostGamma.IfNone(settings.post_gamma),
                })))).As()
            from contoured in when(change.Contours != new ViewportContours(), IO.lift(() => WriteIso(draft, Contoured(held.Contours, change.Contours)))).As()
            from lit in change.Lighting.Lights.Traverse(lights => Lit(draft, lights)).As()
            from rows in IO.lift(() => ModeSettings.Write(draft.DisplayAttributes, change))
            select rows;

    private static Option<ViewportContours> Contoured(ViewportContours held, ViewportContours change) {
        ViewportContours basis = held.Enabled == Some(value: true) ? held : ViewportContours.Read(new IsoDrawEffect()) with { Enabled = held.Enabled };
        return Some(new ViewportStyle { Contours = change }.Rebased(new ViewportStyle(), new ViewportStyle { Contours = basis }).Contours)
            .Filter(static whole => whole.Enabled == Some(value: true));
    }

    private static IO<Unit> Lit(DisplayModeDescription draft, Seq<ViewportLight> lights)
        => lights.Map((light, index) => light.Id == Guid.Empty ? light with { Id = LightId(draft, index) } : light).Strict()
            .MapM(static light => Scopes.Acquired(IO.lift(light.Geometry))).Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket();

    internal static Guid LightId(DisplayModeDescription draft, int index)
        => Uuid.NewNameBased(draft.Id, index.ToString(System.Globalization.CultureInfo.InvariantCulture));

    private static IO<Unit> Relit(DisplayModeDescription draft, Seq<(Guid Id, Light Light)> before)
        => DisplayModes.LightRig(draft, loaded => loaded.MapM(row => before.Find(held => held.Id == row.Id && held.Id != Guid.Empty).Match(
                Some: held => Scopes.Acquired(Calls.Copied(held.Light, copy =>
                    (copy.Direction, copy.Diffuse, copy.Specular) = (row.Light.Direction, row.Light.Diffuse, row.Light.Specular))),
                None: () => IO.pure(row.Light)))
            .Bind(rig => IO.lift(() => WriteLights(draft, rig))).Bracket());

    private static IO<(ModeTable Rows, ModePatch Patch)> Staged(DisplayModeDescription draft, ViewportStyle style, Seq<Step<DisplayModeDescription>> steps,
        Func<HashMap<ModeKey, ModeValue>, ModeTable, Fin<ModePatch>> patched)
        => from stated in Applied(draft, style)
           from stepped in steps.IsEmpty ? unitIO : EditStage.InPlace<DisplayModeDescription>().Apply(draft, steps).Map(unit)
           from typed in Rows(draft)
           from patch in IO.lift(() => patched(stated, typed))
           select (typed, patch);

    private static IO<Unit> Overlay(DisplayModeDescription draft, ModeTable table)
        => table.Rows.IsEmpty ? unitIO
            : !Native.Available ? IO.fail<Unit>(Native.Unavailable)
            : IO.lift(() => Written(table.Ordered, draft)).OnMainThread;

    private static IO<T> Configured<T>(DisplayModeDefinition mode, Option<FolderPath> package, Func<DisplayModeDescription, ModeTable, ModePatch, IO<T>> body)
        => WithBasis(mode.Base, mode.Basis, draft =>
            from required in mode.Pipeline.Traverse(pipeline => Native.Available
                ? IO.lift(() => Native.Value<Unit>(pipeline.Id, _ => HostNative.rhino_display_pipeline_require(pipeline.Id)))
                : IO.fail<Unit>(Native.Unavailable)).As()
            from staged in Staged(draft, mode.Style.Implied(), mode.Steps, (stated, typed) => mode.Overrides(stated, typed, package))
            from overlaid in Native.Available ? Overlay(draft, staged.Patch.Table) : unitIO
            from canonical in staged.Patch.Table.Rows.IsEmpty || !Native.Available ? IO.pure(staged.Rows.With(staged.Patch.Table)) : Rows(draft)
            from result in body(draft, canonical, staged.Patch)
            select result);

    internal static IO<(ModeTable Rows, ViewportStyle Native, ModePatch Patch)> Prepared(DisplayModeDefinition mode, FolderPath package)
        => Configured(mode, Some(package), static (draft, rows, patch) => Style(draft).Map(style => (rows, ModeSettings.Unstored(style), patch)));

    internal static IO<T> Preview<T>(Guid id, DisplayModeDefinition mode, Func<DisplayModeDescription, IO<T>> body)
        => Configured(mode, None, (draft, rows, patch) => IO.lift(() => patch.Verify(id, rows)) >> body(draft));

    internal static IO<T> Detached<T>(DisplayModeDefinition mode, ModeTable table, ViewportStyle native, Func<DisplayModeDescription, IO<T>> body)
        => WithBasis(mode.Base, mode.Basis, draft =>
            from staged in Staged(draft, mode.Style.Implied(), mode.Steps, static (_, _) => ModePatch.Empty)
            from overlaid in DisplayModes.LightRig(draft, before => Overlay(draft, table.Unregistered) >> Relit(draft, before))
            from restored in Applied(draft, native)
            from result in body(draft)
            select result);

    // --- [UPDATES]

    internal static IO<Option<Guid>> Restore(Guid id)
        => WithBasis(id, Some(DisplayModeBasis.Factory), Publish);

    internal static IO<Option<Guid>> Edit(Guid id, ViewportStyle style, HashMap<ModeKey, ModeValue> rows, Seq<Step<DisplayModeDescription>> steps) {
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
            => Staged(draft, style.Implied(), steps, (stated, typed) => ModePatch.Of(ModeValue.Overlaid(stated, rows), typed));

        IO<Option<Guid>> Reimported((ModeTable Rows, ModePatch Patch) staged)
            => from before in Keys(id)
               from after in Imported(id, Some(before), staged.Patch with { Table = staged.Rows.With(staged.Patch.Table) })
               select Conversions.Present(after != before, id);
    }

    internal static IO<Option<Guid>> Apply(Guid id, DisplayModeDefinition mode, Option<ModeTable> live, ModePatch patch, ViewportStyle native)
        => Native.Available
            ? Detached(mode, patch.Table, native, source => Installed(id, mode.Base, live.IsSome, persistent: true, target =>
                Adopt(target, source) >> Overlay(target, patch.Table.Registered) >>
                Rows(target).Bind(rows => IO.lift(() => patch.Verify(id, rows))) >> Publish(target)))
            : Imported(id, live, patch).Map(after => Conversions.Present(live != Some(after), id));

    internal static IO<Guid> Temporary(DisplayModeDefinition mode)
        => Configured(mode, None, (source, rows, patch) =>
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
            >> s_published.SwapIO(ids => ids.Remove(id)).Map(unit);

    private static unsafe IO<Unit> Adopt(DisplayModeDescription target, DisplayModeDescription source)
        => IO.lift(() => Native.Value<Unit>(target.Id, _ => HostNative.rhino_display_mode_draft_appearance(
            (void*)Pointer(target), (void*)Pointer(source)), target, source));

    private static unsafe IO<Option<Guid>> Publish(DisplayModeDescription draft)
        => (from prior in Pipeline(draft.Id)
            from published in IO.lift(() => Native.Value<rhino_mode_publication>(draft.Id,
                value => HostNative.rhino_display_mode_draft_publish((void*)Pointer(draft), value), draft))
            from held in s_published.SwapIO(ids => ids.TryAdd(draft.Id))
            from active in Pipeline(draft.Id)
            let payload = published is rhino_mode_publication.payload
            from reset in when(published is not rhino_mode_publication.unchanged, IO.lift(() => {
                uint activeDocument = RhinoDoc.ActiveDoc?.RuntimeSerialNumber ?? 0u;
                return Conversions.Rows(RhinoDoc.OpenDocuments()).Filter(doc => payload || active != prior || doc.RuntimeSerialNumber != activeDocument);
            }).Bind(documents => documents.IterM(DisplayModes.RefreshPipelines))).As()
            from signaled in when(payload, IO.lift(() => DisplayModes.Raise([draft.Id]))).As()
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

    // --- [ROWS]

    private static unsafe Fin<Unit> Written(ModeRow[] rows, DisplayModeDescription draft) {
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
                return Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_rows_write(
                    (void*)Pointer(draft), draft.Id, (rhino_mode_row*)written, (nuint)values.Length), draft);
            }
        }
    }

    // --- [NATIVE]

    private static nint Pointer(DisplayModeDescription draft) => NonConstPointer(draft);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(NonConstPointer))]
    private static extern nint NonConstPointer(DisplayModeDescription draft);

    private static unsafe IO<Guid> Pipeline(Guid mode) => IO.lift(() => Native.Value<Guid>(mode, pipeline => HostNative.rhino_display_mode_pipeline_read(mode, pipeline))).OnMainThread;

    internal static unsafe IO<HashSet<Guid>> Pipelines
        => IO.lift(static () => Native.Rows<Guid, Guid>(nameof(Pipelines), static id => id, static rows => HostNative.rhino_display_mode_pipelines_read(*rows))
            .Map(static rows => toHashSet(rows))).OnMainThread;

    private static unsafe Fin<rhino_mode_rendering> ReadRendering(DisplayModeDescription draft)
        => Native.Value<rhino_mode_rendering>(draft.Id, found => HostNative.rhino_display_mode_draft_rendering_read((void*)Pointer(draft), found), draft);

    private static unsafe Fin<Unit> WriteRendering(DisplayModeDescription draft, rhino_mode_rendering rendering)
        => Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_rendering_write((void*)Pointer(draft), rendering), draft);

    private static unsafe Fin<Option<ViewportContours>> ReadIso(DisplayModeDescription draft)
        => Native.Rows<rhino_mode_iso, rhino_color, Color>(draft.Id, Native.Argb,
            (settings, bands) => HostNative.rhino_display_mode_draft_iso_read((void*)Pointer(draft), settings, bands), draft)
            .Map(static held => Some(ViewportContours.Read(held.Value, held.Rows)))
            .BindFail(static error => error.Only(RhinoReason.Missing) ? Option<ViewportContours>.None : error);

    private static unsafe Fin<Unit> WriteIso(DisplayModeDescription draft, Option<ViewportContours> effect)
        => Native.Value<Unit>(draft.Id, _ => effect.Match(
            Some: held => SentIso(draft, held),
            None: () => HostNative.rhino_display_mode_draft_iso_write((void*)Pointer(draft), iso: null, bands: null, count: 0)), draft);

    private static unsafe rhino_status SentIso(DisplayModeDescription draft, ViewportContours effect) {
        rhino_color[] colors = [.. effect.Bands.IfNone([]).Map(Native.Argb)];
        rhino_mode_iso settings = new() {
            mode = (int)effect.Mode.IfNone(default(IsoDrawMode)),
            frequency = effect.Frequency.IfNone(0),
            used_band_count = colors.Length,
            gap_color = Native.Argb(effect.GapColor.IfNone(Color.Empty)),
            gap_size = effect.GapSize.IfNone(0d),
            falloff = effect.Falloff.IfNone(0d),
            rotation_radians = effect.RotationRadians.IfNone(0d),
            discard_gap = effect.DiscardGap.IfNone(noneValue: false),
            point = effect.Point.IfNone(Point3d.Origin),
            direction = effect.Direction.IfNone(Vector3d.ZAxis),
        };
        fixed (rhino_color* bands = colors)
            return HostNative.rhino_display_mode_draft_iso_write((void*)Pointer(draft), &settings, bands, (nuint)colors.Length);
    }

    internal static unsafe Fin<Seq<(Guid Id, Light Light)>> ReadLights(DisplayModeDescription draft)
        => Native.GeometryRows<Guid, (Guid, Light)>(draft.Id,
            static (id, geometry) => geometry.ToFin(Fault.Of(RhinoReason.Missing, id)).Bind(value => Conversions.Cast<Light>(value, id)).Map(light => (id, light)),
            rows => HostNative.rhino_display_mode_draft_lights_read((void*)Pointer(draft), *rows), draft);

    internal static unsafe Fin<Unit> WriteLights(DisplayModeDescription draft, Seq<Light> lights) {
        nint[] pointers = [.. lights.Map(static light => Interop.NativeGeometryConstPointer(light))];
        return Native.Pinned<nint, Fin<Unit>>(pointers, held => {
            nint rows = (nint)held;
            return Native.Value<Unit>(draft.Id, _ => HostNative.rhino_display_mode_draft_light_geometry_write(
                (void*)Pointer(draft), (void**)rows, (nuint)pointers.Length), draft, lights);
        });
    }
}
