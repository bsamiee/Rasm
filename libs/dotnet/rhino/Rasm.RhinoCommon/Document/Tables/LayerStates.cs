using System.Globalization;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Document.Tables;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LayerStateMask(RestoreLayerProperties Properties, bool ModelProperties, bool ViewportProperties) {

    // --- [STATE]

    private const RestoreLayerProperties ViewportGroup =
        RestoreLayerProperties.ViewportVisible | RestoreLayerProperties.ViewportColor | RestoreLayerProperties.ViewportPrintColor | RestoreLayerProperties.ViewportPrintWidth;

    public static LayerStateMask Default { get; } = new(RestoreLayerProperties.All, ModelProperties: true, ViewportProperties: true);

    public RestoreLayerProperties Effective
        => Properties & ((ModelProperties ? ~ViewportGroup : RestoreLayerProperties.None) | (ViewportProperties ? ViewportGroup : RestoreLayerProperties.None));

    // --- [PANELS]

    private static readonly Seq<MaskKey> s_keys = [
        MaskKey.Of(nameof(RestoreLayerProperties), static mask => (uint)mask.Properties, static (mask, held) => mask with { Properties = (RestoreLayerProperties)held },
            static (settings, key) => Conversions.Present(settings.TryGetUnsignedInteger(key, out uint held), held), static (settings, key, held) => settings.SetUnsignedInteger(key, held)),
        MaskKey.Flag("ModelPropertiesChecked", static mask => mask.ModelProperties, static (mask, held) => mask with { ModelProperties = held }),
        MaskKey.Flag("ViewportPropertiesChecked", static mask => mask.ViewportProperties, static (mask, held) => mask with { ViewportProperties = held }),
    ];

    private static IO<Guid> Panel => IO.lift(static () => Conversions.Required(Conversions.Present(PlugIn.IdFromName("Commands"))));

    private static SettingsNode Node(Guid panel) => new SettingsNode(new SettingsRoot.PlugInNode(panel)).Child(nameof(LayerStates));

    public static IO<LayerStateMask> Read(RhinoDoc doc)
        => from panel in Panel
           from settings in Node(panel).Existing
           from read in IO.lift(() => s_keys.Fold(Default, (mask, key) => key.Read(mask, Conversions.Present(doc.Strings.GetValue(panel.ToString(), key.Name)), settings)))
           select read;

    public IO<Unit> Write(Option<RhinoDoc> doc)
        => Panel.Bind(panel => doc.Match(
            Some: document => IO.lift(() => s_keys.Iter(key => document.Strings.SetString(panel.ToString(), key.Name, key.Text(this)))),
            None: () => Node(panel).Created.Map(settings => s_keys.Iter(key => key.Store(this, settings)))));
}

internal sealed record MaskKey(
    string Name,
    Func<LayerStateMask, Option<string>, Option<PersistentSettings>, LayerStateMask> Read,
    Func<LayerStateMask, string> Text,
    Action<LayerStateMask, PersistentSettings> Store) {
    public static MaskKey Flag(string name, Func<LayerStateMask, bool> get, Func<LayerStateMask, bool, LayerStateMask> put)
        => Of(name, get, put, static (settings, key) => Conversions.Present(settings.TryGetBool(key, out bool held), held), static (settings, key, held) => settings.SetBool(key, held));

    public static MaskKey Of<T>(
        string name, Func<LayerStateMask, T> get, Func<LayerStateMask, T, LayerStateMask> put, Func<PersistentSettings, string, Option<T>> load, Action<PersistentSettings, string, T> store)
        where T : IParsable<T>
        => new(name,
            (mask, text, settings) =>
                (text.Bind(static held => T.TryParse(held, CultureInfo.InvariantCulture, out T? parsed) ? Some(parsed) : Option<T>.None)
                    || settings.Bind(held => load(held, name)))
                .Map(held => put(mask, held)).IfNone(mask),
            mask => string.Create(CultureInfo.InvariantCulture, $"{get(mask)}"),
            (mask, settings) => store(settings, name, get(mask)));
}

public sealed record LayerState(StateName Name) : NamedState(LayerStates.Table, Name) {
    public Option<Guid> Viewport { get; init; }

    public Seq<(LayerRef Layer, Seq<RowEdit<Layer>> Edits)> Edits { get; init; }

    internal override IO<NamedWrite> Save(RhinoDoc doc)
        => Edits.IsEmpty
            ? LayerStates.Saved(doc, Name, Viewport)
            : NamedTable.Within(doc, [LayerStates.Table], Viewport,
                Edits.TraverseM(edit => Layers.Resolve(doc, edit.Layer).Bind(row => Rows.Edit(doc, Layers.Kind, row.Id, edit.Edits))).As().Bind(_ => LayerStates.Saved(doc, Name, Viewport)));
}

public sealed record LayerStateRestore(StateName Name) : NamedRestore(LayerStates.Table, Name) {
    public Option<LayerStateMask> Mask { get; init; }

    public Option<Seq<Guid>> Viewports { get; init; }

    internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from mask in Mask.Match(Some: IO.pure, None: () => LayerStateMask.Read(doc))
           from restored in Viewports.Map(static ids => ids.Map(static id => Some(id))).IfNone([None])
               .TraverseM(viewport => LayerStates.Restored(doc, Name, mask.Effective, viewport)).As()
           select NamedWrite.Undoable;
}

// --- [TABLES] --------------------------------------------------------------------------

public static class LayerStates {

    // --- [ROWS]

    public static NamedTable Table { get; } = new(nameof(LayerStates), StringComparer.Ordinal) {
        Entries = Entries,
        Rename = NamedTable.Renaming(Renamed),
        Delete = static (doc, entry) => Aside(doc, entry.Name),
        Hold = static (doc, viewport) =>
            from name in IO.lift(static () => Guid.NewGuid().ToString())
            from stored in Stored(doc, name, viewport)
            select new NamedWrite(Restored(doc, name, RestoreLayerProperties.All, viewport), Deleted(doc, name)),
        Import = Some(NamedTable.Whole(Imported)),
    };

    private static IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedLayerStates.Names).Map(static name => new NamedEntry(Table, name, None)).Strict());

    // --- [WRITES]

    internal static IO<NamedWrite> Saved(RhinoDoc doc, string name, Option<Guid> viewport)
        => from aside in IO.lift(() => Conversions.Present(doc.NamedLayerStates.FindName(name))).Bind(found => found.Traverse(_ => Aside(doc, name)).As())
           let held = NamedWrite.All(aside.ToSeq())
           from stored in held.OrUndo(Stored(doc, name, viewport))
           select NamedWrite.All([held, new NamedWrite(Deleted(doc, name))]);

    internal static IO<Unit> Restored(RhinoDoc doc, string name, RestoreLayerProperties properties, Option<Guid> viewport)
        => Products.Accepted(() => doc.NamedLayerStates.Restore(name, properties, Conversions.Unset(viewport)));

    private static IO<NamedWrite> Imported(RhinoDoc doc, InputPath path)
        => from filed in Documents.With(new DocumentSource.Headless(None), headless => IO.lift(() => {
            headless.NamedLayerStates.Import(path);
            return Conversions.Rows(headless.NamedLayerStates.Names);
        }))
           from live in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedLayerStates.Names)))
           from asides in filed.Filter(live.Contains).TraverseM(name => Aside(doc, name)).As()
           let held = NamedWrite.All(asides)
           from imported in held.OrUndo(Products.Accepted(() => doc.NamedLayerStates.Import(path) > 0 || filed.IsEmpty))
           select NamedWrite.All([held, .. filed.Map(name => new NamedWrite(Deleted(doc, name)))]);

    private static IO<NamedWrite> Aside(RhinoDoc doc, string name)
        => from held in IO.lift(static () => Guid.NewGuid().ToString())
           from renamed in Renamed(doc, name, held)
           select new NamedWrite(
               Renamed(doc, held, name),
               IO.lift(() => Conversions.Present(doc.NamedLayerStates.FindName(held))).Bind(found => found.Traverse(_ => Deleted(doc, held)).As()).Map(unit));

    private static IO<Unit> Stored(RhinoDoc doc, string name, Option<Guid> viewport)
        => Products.Accepted(() => doc.NamedLayerStates.Save(name, Conversions.Unset(viewport)) >= 0);

    private static IO<Unit> Renamed(RhinoDoc doc, string name, string newName)
        => Products.Accepted(() => doc.NamedLayerStates.Rename(name, newName));

    private static IO<Unit> Deleted(RhinoDoc doc, string name)
        => Products.Accepted(() => doc.NamedLayerStates.Delete(name));
}
