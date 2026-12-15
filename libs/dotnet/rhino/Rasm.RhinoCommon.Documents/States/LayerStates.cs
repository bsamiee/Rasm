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

    private static readonly Seq<MaskKey> s_keys = [
        MaskKey.Of(nameof(RestoreLayerProperties), static mask => (uint)mask.Properties, static (mask, held) => mask with { Properties = (RestoreLayerProperties)held },
            static (settings, key) => Conversions.Present(settings.TryGetUnsignedInteger(key, out uint held), held), static (settings, key, held) => settings.SetUnsignedInteger(key, held)),
        MaskKey.Flag("ModelPropertiesChecked", static mask => mask.ModelProperties, static (mask, held) => mask with { ModelProperties = held }),
        MaskKey.Flag("ViewportPropertiesChecked", static mask => mask.ViewportProperties, static (mask, held) => mask with { ViewportProperties = held }),
    ];

    private static IO<Guid> Panel => IO.lift(static () => Conversions.Required(Conversions.Present(PlugIn.IdFromName("Commands"))));

    private static IO<Option<PersistentSettings>> Settings(Guid panel)
        => IO.lift(() => Conversions.Present(PersistentSettings.FromPlugInId(panel).TryGetChild(nameof(LayerStates), out PersistentSettings held), held));

    public static IO<LayerStateMask> Read(RhinoDoc doc)
        => from panel in Panel
           from settings in Settings(panel)
           from read in IO.lift(() => s_keys.Fold(Default, (mask, key) => key.Read(mask, Conversions.Present(doc.Strings.GetValue(panel.ToString(), key.Name)), settings)))
           select read;

    public IO<Unit> Write(RhinoDoc doc) => Panel.Bind(panel => IO.lift(() => s_keys.Iter(key => doc.Strings.SetString(panel.ToString(), key.Name, key.Text(this))))).OnMainThread;

    public IO<Unit> WriteDefaults()
        => from panel in Panel
           from found in Settings(panel)
           from settings in IO.lift(() => found.IfNone(() => PersistentSettings.FromPlugInId(panel).AddChild(nameof(LayerStates))))
           from stored in IO.lift(() => s_keys.Iter(key => key.Store(this, settings)))
           select stored;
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

    public Seq<(ComponentRef<Layer> Layer, Seq<Step<Layer>> Edits)> Edits { get; init; }

    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => iff(
                Edits.IsEmpty,
                LayerStates.Saved(doc, Name, Viewport),
                NamedStates.Held(
                    doc, [LayerStates.Table],
                    Edits.MapM(edit => Layers.Table.Put(doc, Some(edit.Layer), edit.Edits)).Bind(_ => LayerStates.Saved(doc, Name, Viewport)),
                    Viewport))
            .As();
}

public sealed record LayerStateRestore(StateName Name, Option<LayerStateMask> Mask = default, Option<Seq<Guid>> Viewports = default) : NamedRestore(LayerStates.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from mask in Mask.Map(IO.pure).IfNone(() => LayerStateMask.Read(doc))
           from restored in Viewports.Map(static ids => ids.Map(static id => Some(id))).IfNone([None])
               .MapM(viewport => LayerStates.Restored(doc, Name, mask.Effective, viewport))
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
        => Products.Accepted(() => doc.NamedLayerStates.Restore(name, properties, Conversions.Unset(viewport)));

    private static IO<NamedWrite> Imported(RhinoDoc doc, FilePath path)
        => from filed in new DocumentSource.Headless().Use(headless =>
               IO.lift(() => headless.NamedLayerStates.Import(path.To())).Bind(_ => IO.lift(() => Conversions.Rows(headless.NamedLayerStates.Names))))
           from live in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedLayerStates.Names)))
           from asides in filed.Filter(live.Contains).MapM(name => Aside(doc, name))
           let held = NamedWrite.All(asides)
           from imported in held.OrUndo(Products.Accepted(() => doc.NamedLayerStates.Import(path.To()) > 0 || filed.IsEmpty))
           select NamedWrite.All([held, .. filed.Map(name => new NamedWrite(Deleted(doc, name)))]);

    private static IO<NamedWrite> Aside(RhinoDoc doc, string name)
        => from held in IO.lift(static () => Guid.NewGuid().ToString())
           from renamed in Renamed(doc, name, held)
           select new NamedWrite(
               Renamed(doc, held, name),
               IO.lift(() => Conversions.Present(doc.NamedLayerStates.FindName(held))).Bind(found => found.Traverse(_ => Deleted(doc, held)).As()).Map(unit));

    private static IO<Unit> Stored(RhinoDoc doc, string name, Option<Guid> viewport) => Products.Accepted(() => doc.NamedLayerStates.Save(name, Conversions.Unset(viewport)) >= 0);

    private static IO<Unit> Renamed(RhinoDoc doc, string name, string newName) => Products.Accepted(() => doc.NamedLayerStates.Rename(name, newName));

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Products.Accepted(() => doc.NamedLayerStates.Delete(name));
}
