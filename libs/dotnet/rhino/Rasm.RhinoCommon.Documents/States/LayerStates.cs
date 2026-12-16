using System.Globalization;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LayerStateMask(RestoreLayerProperties Properties, bool ModelProperties, bool ViewportProperties) {

    // --- [STATE]

    private const RestoreLayerProperties ViewportGroup =
        RestoreLayerProperties.ViewportVisible | RestoreLayerProperties.ViewportColor | RestoreLayerProperties.ViewportPrintColor | RestoreLayerProperties.ViewportPrintWidth;

    public static LayerStateMask Default { get; } = new(RestoreLayerProperties.All, ModelProperties: true, ViewportProperties: true);

    public RestoreLayerProperties Effective
        => Properties & ((ModelProperties ? ~ViewportGroup : RestoreLayerProperties.None) | (ViewportProperties ? ViewportGroup : RestoreLayerProperties.None));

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
        => Panel.Map(panel => {
            string section = panel.ToString();
            doc.Strings.SetString(section, nameof(RestoreLayerProperties), ((uint)Properties).ToString(CultureInfo.InvariantCulture));
            doc.Strings.SetString(section, Model, ModelProperties.ToString(CultureInfo.InvariantCulture));
            doc.Strings.SetString(section, Viewport, ViewportProperties.ToString(CultureInfo.InvariantCulture));
            return unit;
        }).OnMainThread;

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
        return Edits.IsEmpty ? save : NamedStates.Held(doc, [LayerStates.Table],
            Edits.MapM(edit => Layers.Table.Put(doc, Some(edit.Layer), edit.Edits)).Bind(_ => save), Viewport);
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

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => from name in IO.lift(static () => Guid.NewGuid().ToString())
           from stored in Stored(doc, name, viewport)
           select new NamedWrite(Restored(doc, name, RestoreLayerProperties.All, viewport), Deleted(doc, name));

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>> Import
        => Some<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<NamedWrite>>>(static (doc, path, names) => Whole(names, Imported(doc, path)));

    // --- [WRITES]

    internal static IO<NamedWrite> Saved(RhinoDoc doc, string name, Option<Guid> viewport)
        => from aside in IO.lift(() => Conversions.Present(doc.NamedLayerStates.FindName(name))).Bind(found => found.Traverse(_ => Aside(doc, name)).As())
           let held = NamedWrite.All(aside.ToSeq())
           from stored in held.OrUndo(Stored(doc, name, viewport))
           select NamedWrite.All([held, new NamedWrite(Deleted(doc, name))]);

    internal static IO<Unit> Restored(RhinoDoc doc, string name, RestoreLayerProperties properties, Option<Guid> viewport)
        => Calls.Accepted(() => doc.NamedLayerStates.Restore(name, properties, Conversions.Unset(viewport)));

    private static IO<NamedWrite> Imported(RhinoDoc doc, FilePath path)
        => from filed in new DocumentSource.Headless().Use(headless =>
               from imported in IO.lift(() => headless.NamedLayerStates.Import(path.To()))
               from names in IO.lift(() => Conversions.Rows(headless.NamedLayerStates.Names))
               from complete in IO.lift(Fault.Unless(imported == names.Count, RhinoReason.Unreadable, path))
               select names)
           from live in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedLayerStates.Names)))
           from held in NamedWrite.Sequence(filed.Filter(live.Contains), name => Aside(doc, name))
           let undo = NamedWrite.All([held, .. filed.Map(name => new NamedWrite(DeleteIfPresent(doc, name)))])
           from imported in undo.OrUndo(IO.lift(() => Fault.Unless(doc.NamedLayerStates.Import(path.To()) == filed.Count, RhinoReason.Declined, path)))
           select undo;

    private static IO<NamedWrite> Aside(RhinoDoc doc, string name)
        => from held in IO.lift(static () => Guid.NewGuid().ToString())
           from renamed in Renamed(doc, name, held)
           select new NamedWrite(Renamed(doc, held, name), DeleteIfPresent(doc, held));

    private static IO<Unit> DeleteIfPresent(RhinoDoc doc, string name) => when(IO.lift(() => doc.NamedLayerStates.FindName(name) >= 0), Deleted(doc, name)).As();

    private static IO<Unit> Stored(RhinoDoc doc, string name, Option<Guid> viewport) => Calls.Accepted(() => doc.NamedLayerStates.Save(name, Conversions.Unset(viewport)) >= 0);

    private static IO<Unit> Renamed(RhinoDoc doc, string name, string newName) => Calls.Accepted(() => doc.NamedLayerStates.Rename(name, newName));

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.NamedLayerStates.Delete(name));
}
