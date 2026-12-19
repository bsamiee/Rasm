using System.Globalization;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Styling;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LayerStateMask(RestoreLayerProperties Properties, bool ModelProperties, bool ViewportProperties) {

    // --- [STATE]

    public const RestoreLayerProperties ViewportPropertiesMask =
        RestoreLayerProperties.ViewportVisible | RestoreLayerProperties.ViewportColor | RestoreLayerProperties.ViewportPrintColor
        | RestoreLayerProperties.ViewportPrintWidth | RestoreLayerProperties.NewDetailOn;

    public const RestoreLayerProperties ModelPropertiesMask =
        RestoreLayerProperties.Current | RestoreLayerProperties.Visible | RestoreLayerProperties.Locked | RestoreLayerProperties.Color
        | RestoreLayerProperties.Linetype | RestoreLayerProperties.PrintColor | RestoreLayerProperties.PrintWidth
        | RestoreLayerProperties.RenderMaterial | RestoreLayerProperties.SectionStyle | RestoreLayerProperties.Expanded;

    public static LayerStateMask Default { get; } = new(RestoreLayerProperties.All, ModelProperties: true, ViewportProperties: true);

    public RestoreLayerProperties Effective
        => Properties & ((ModelProperties ? ~ViewportPropertiesMask : RestoreLayerProperties.None) | (ViewportProperties ? ViewportPropertiesMask : RestoreLayerProperties.None));

    public bool IncludesRenderMaterial => Effective.HasFlag(RestoreLayerProperties.RenderMaterial);

    public bool IncludesSectionStyle => Effective.HasFlag(RestoreLayerProperties.SectionStyle);

    public bool IncludesExpanded => Effective.HasFlag(RestoreLayerProperties.Expanded);

    public bool IncludesNewDetailOn => Effective.HasFlag(RestoreLayerProperties.NewDetailOn);

    // --- [PANELS]

    private const string Model = nameof(ModelProperties) + "Checked";
    private const string Viewport = nameof(ViewportProperties) + "Checked";

    private static IO<Guid> Panel => IO.lift(static () => Conversions.Required(Conversions.Present(PlugIn.IdFromName("Commands"))));

    public static IO<LayerStateMask> Read(RhinoDoc doc)
        => Panel.Map(panel => {
            string section = panel.ToString();
            Option<PersistentSettings> local = Session.Settings.ToOption().Bind(Defaults);
            Option<PersistentSettings> shared = Defaults(PersistentSettings.FromPlugInId(panel));

            return new LayerStateMask(
                (RestoreLayerProperties)Value(nameof(RestoreLayerProperties), (uint)Default.Properties,
                    static (held, key) => Conversions.Present(held.TryGetUnsignedInteger(key, out uint flags), flags)),
                Value(Model, Default.ModelProperties, Toggle),
                Value(Viewport, Default.ViewportProperties, Toggle));

            T Value<T>(string key, T fallback, Func<PersistentSettings, string, Option<T>> read) where T : struct, IParsable<T>
                => T.TryParse(doc.Strings.GetValue(section, key), CultureInfo.InvariantCulture, out T value)
                    ? value
                    : (local.Bind(held => read(held, key)) || shared.Bind(held => read(held, key))).IfNone(fallback);

            static Option<bool> Toggle(PersistentSettings held, string key) => Conversions.Present(held.TryGetBool(key, out bool value), value);

            static Option<PersistentSettings> Defaults(PersistentSettings root) => Conversions.Present(root.TryGetChild(nameof(LayerStates), out PersistentSettings child), child);
        }).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => Panel.Bind(panel => {
                string section = panel.ToString();
                return UndoRecords.Write(
                    doc,
                    nameof(LayerStateMask),
                    IO.lift(() => (
                        Properties: Conversions.Present(doc.Strings.GetValue(section, nameof(RestoreLayerProperties))),
                        Model: Conversions.Present(doc.Strings.GetValue(section, Model)),
                        Viewport: Conversions.Present(doc.Strings.GetValue(section, Viewport)))),
                    values => IO.lift(() => {
                        Assign(doc, section, nameof(RestoreLayerProperties), values.Properties);
                        Assign(doc, section, Model, values.Model);
                        Assign(doc, section, Viewport, values.Viewport);
                    }),
                    (Properties: Some(((uint)Properties).ToString(CultureInfo.InvariantCulture)),
                        Model: Some(ModelProperties.ToString(CultureInfo.InvariantCulture)),
                        Viewport: Some(ViewportProperties.ToString(CultureInfo.InvariantCulture))));
            })
            .OnMainThread;

    private static void Assign(RhinoDoc doc, string section, string key, Option<string> value)
        => _ = value.Match(
            Some: text => ignore(doc.Strings.SetString(section, key, text)),
            None: () => {
                doc.Strings.Delete(section, key);
                return unit;
            });

    public IO<Unit> WriteDefaults()
        => IO.lift(static () => Session.Settings.Bind(static root => Conversions.Required(root.AddChild(nameof(LayerStates)))))
            .Bind(settings => IO.lift(() => {
                settings.SetUnsignedInteger(nameof(RestoreLayerProperties), (uint)Properties);
                settings.SetBool(Model, ModelProperties);
                settings.SetBool(Viewport, ViewportProperties);
            })).OnMainThread;
}

public sealed record LayerState(StateName Name) : NamedState(LayerStates.Table, Name) {
    public Option<Guid> Viewport { get; init; }

    public Seq<(ComponentRef<Layer> Layer, Seq<Step<Layer>> Edits)> Edits { get; init; }

    protected internal override IO<NamedWrite> Save(RhinoDoc doc) {
        IO<NamedWrite> save = LayerStates.Saved(doc, Name, Viewport);
        if (Edits.IsEmpty) return save;
        HoldScope scope = new(Viewport.Map(static id => Seq(id)), Some<HoldMode>(new HoldMode.Transient(PreserveModified: false)));
        return Edits.MapM(edit => Layers.Table.Find(doc, edit.Layer).Map(layer => (layer.Id, edit.Edits)))
            .Map(static resolved => resolved.Fold(HashMap<Guid, Seq<Step<Layer>>>(), static (grouped, item) =>
                grouped.AddOrUpdate(item.Id, grouped.Find(item.Id).IfNone(Seq<Step<Layer>>()) + item.Edits)))
            .Bind(grouped => DocumentHold.Run(doc, scope, StyleHolds.Acquire(doc, new StyleOverride(Layers: grouped), scope.Viewports), save))
            .OnMainThread;
    }
}

public sealed record LayerStateRestore(StateName Name, Option<LayerStateMask> Mask = default, Option<Seq<Guid>> Viewports = default) : NamedRestore(LayerStates.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from mask in Mask.Map(IO.pure).IfNone(() => LayerStateMask.Read(doc))
           let effective = mask.Effective
           from restored in Viewports.Map(static ids => ids.Distinct().Map(static id => Some(id))).IfNone([None])
               .MapM(viewport => LayerStates.Restored(doc, Name, effective, viewport))
           select NamedWrite.Undoable;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class LayerStates : NamedTable {

    // --- [ROWS]

    private LayerStates() : base(StringComparer.Ordinal) { }

    public static LayerStates Table { get; } = new();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedLayerStates.Names).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name) => Reversible(doc, entry, name, Renamed);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Aside(doc, entry.Name);

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc, HoldScope scope)
        => (from serial in IO.lift(() => doc.RuntimeSerialNumber)
            from currentLayerId in IO.lift(() => Optional(doc.Layers.FindIndex(doc.Layers.CurrentLayerIndex)).Map(static layer => layer.Id))
            from live in Layers.UnsortedLive(doc)
            let overrides = new StyleOverride(Layers: toHashMap(live.Map(static layer => (layer.Id, Seq<Step<Layer>>()))))
            from styleHold in StyleHolds.Acquire(doc, overrides, scope.Viewports)
            let currentHold = new DocumentHold(
                currentLayerId.Match(
                    None: static () => unitIO,
                    Some: id => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
                        .Bind(open => Optional(open.Layers.FindId(id)).Filter(static layer => !layer.IsDeleted).Map(layer => (Open: open, layer.Index)))
                        .Match<Fin<Unit>>(
                            None: static () => unit,
                            Some: found => found.Open.Layers.CurrentLayerIndex == found.Index
                                ? unit
                                : Fault.Unless(found.Open.Layers.SetCurrentLayerIndex(found.Index, quiet: true), RhinoReason.Declined, id)))
                        .OnMainThread),
                unitIO)
            select currentHold.Combine(styleHold)).OnMainThread;

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => Hold(doc, new HoldScope(viewport.Map(static id => Seq(id)))).Map(static hold => new NamedWrite(hold.Revert, hold.Release));

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>>(Imported);

    // --- [WRITES]

    internal static IO<NamedWrite> Saved(RhinoDoc doc, string name, Option<Guid> viewport)
        => from aside in IO.lift(() => Conversions.Present(doc.NamedLayerStates.FindName(name))).Bind(found => found.Traverse(_ => Aside(doc, name)).As())
           let held = NamedWrite.All(aside.ToSeq())
           from stored in held.OrUndo(Calls.Accepted(() => doc.NamedLayerStates.Save(name, Conversions.Unset(viewport)) >= 0))
           select NamedWrite.All([held, new NamedWrite(Deleted(doc, name))]);

    internal static IO<Unit> Restored(RhinoDoc doc, string name, RestoreLayerProperties properties, Option<Guid> viewport)
        => Calls.Accepted(() => doc.NamedLayerStates.Restore(name, properties, Conversions.Unset(viewport)));

    private static IO<NamedWrite> Imported(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names)
        => names.Match(
            None: () => new DocumentSource.Headless().Use(headless =>
                    from imported in IO.lift(() => headless.NamedLayerStates.Import(path.To()))
                    from filed in IO.lift(() => Conversions.Rows(headless.NamedLayerStates.Names))
                    from complete in IO.lift(Fault.Unless(imported == filed.Count, RhinoReason.Unreadable, path))
                    select filed)
                .Bind(filed => ImportFile(doc, path.To(), filed, path)),
            Some: wanted => wanted.IsEmpty
                ? IO.pure(NamedWrite.Undoable)
                : IO.lift(static () => Path.Join(Path.GetTempPath(), $"{Guid.NewGuid():N}.3dm")).Bind(staged =>
                    new DocumentSource.Headless().Use(headless =>
                            from imported in IO.lift(() => headless.NamedLayerStates.Import(path.To()))
                            from filed in IO.lift(() => Conversions.Rows(headless.NamedLayerStates.Names))
                            from complete in IO.lift(Fault.Unless(imported == filed.Count, RhinoReason.Unreadable, path))
                            from chosen in IO.lift(() => toSeq(wanted.Map(static name => (string)name).Distinct(Table.Comparer))
                                .Traverse(name => filed.Find(held => Table.Comparer.Equals(held, name)).ToFin(Table.Missing(name))).As())
                            let keep = toHashSet(chosen)
                            from trimmed in filed.Filter(name => !keep.Contains(name)).MapM(name => Deleted(headless, name))
                            from written in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, SuppressAllInput = true, UpdateDocumentPath = false })
                                .Bind(options => Calls.Accepted(() => headless.WriteFile(staged, options)))
                                .Bracket()
                            select chosen)
                        .Bind(chosen => ImportFile(doc, staged, chosen, path))
                        .Ensuring(IO.lift(() => File.Delete(staged)))));

    private static IO<NamedWrite> ImportFile(RhinoDoc doc, string source, Seq<string> expected, FilePath origin)
        => from live in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedLayerStates.Names)))
           from held in NamedWrite.Sequence(expected.Filter(live.Contains), name => Aside(doc, name))
           let undo = NamedWrite.All([held, .. expected.Map(name => new NamedWrite(DeleteIfPresent(doc, name)))])
           from imported in undo.OrUndo(IO.lift(() => Fault.Unless(doc.NamedLayerStates.Import(source) == expected.Count, RhinoReason.Declined, origin)))
           select undo;

    private static IO<NamedWrite> Aside(RhinoDoc doc, string name)
        => from held in IO.lift(static () => Guid.NewGuid().ToString())
           from renamed in Renamed(doc, name, held)
           select new NamedWrite(Renamed(doc, held, name), DeleteIfPresent(doc, held));

    private static IO<Unit> DeleteIfPresent(RhinoDoc doc, string name) => when(IO.lift(() => doc.NamedLayerStates.FindName(name) >= 0), Deleted(doc, name)).As();

    private static IO<Unit> Renamed(RhinoDoc doc, string name, string newName) => Calls.Accepted(() => doc.NamedLayerStates.Rename(name, newName));

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.NamedLayerStates.Delete(name));
}
