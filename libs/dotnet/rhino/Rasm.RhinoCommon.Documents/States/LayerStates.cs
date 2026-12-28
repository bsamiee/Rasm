using System.Globalization;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LayerStateMask(RestoreLayerProperties Properties, bool ModelProperties, bool ViewportProperties) {
    public const RestoreLayerProperties ViewportPropertiesMask =
        RestoreLayerProperties.ViewportVisible | RestoreLayerProperties.ViewportColor | RestoreLayerProperties.ViewportPrintColor
        | RestoreLayerProperties.ViewportPrintWidth | RestoreLayerProperties.NewDetailOn;

    public const RestoreLayerProperties ModelPropertiesMask =
        RestoreLayerProperties.Current | RestoreLayerProperties.Visible | RestoreLayerProperties.Locked | RestoreLayerProperties.Color
        | RestoreLayerProperties.Linetype | RestoreLayerProperties.PrintColor | RestoreLayerProperties.PrintWidth
        | RestoreLayerProperties.RenderMaterial | RestoreLayerProperties.SectionStyle | RestoreLayerProperties.Expanded;

    private const string Model = nameof(ModelProperties) + "Checked";
    private const string Viewport = nameof(ViewportProperties) + "Checked";

    public static LayerStateMask Default { get; } = new(RestoreLayerProperties.All, ModelProperties: true, ViewportProperties: true);

    public RestoreLayerProperties Effective
        => Properties & ((ModelProperties ? ~ViewportPropertiesMask : RestoreLayerProperties.None) | (ViewportProperties ? ViewportPropertiesMask : RestoreLayerProperties.None));

    public bool IncludesRenderMaterial => Effective.HasFlag(RestoreLayerProperties.RenderMaterial);

    public bool IncludesSectionStyle => Effective.HasFlag(RestoreLayerProperties.SectionStyle);

    public bool IncludesExpanded => Effective.HasFlag(RestoreLayerProperties.Expanded);

    public bool IncludesNewDetailOn => Effective.HasFlag(RestoreLayerProperties.NewDetailOn);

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

    public Option<LayerStateMask> Mask { get; init; }

    protected internal override IO<Unit> Save(RhinoDoc doc) {
        IO<Unit> save = LayerStates.Written(doc, Seq((string)Name), Calls.Accepted(() => doc.NamedLayerStates.Save(Name, Conversions.Unset(Viewport)) >= 0));
        return Edits.IsEmpty
            ? save
            : Edits.MapM(edit => Layers.Table.Find(doc, edit.Layer).Map(layer => (layer.Id, edit.Edits)))
                .Map(static resolved => resolved.Fold(HashMap<Guid, Seq<Step<Layer>>>(), static (grouped, item) =>
                    grouped.AddOrUpdate(item.Id, grouped.Find(item.Id).IfNone(Seq<Step<Layer>>()) + item.Edits)))
                .Bind(grouped => StyleHolds.Within(doc, new StyleOverride(Layers: grouped),
                    new HoldScope(Viewport.Map(static id => Seq(id)), Some<HoldMode>(new HoldMode.Transient(PreserveModified: false))), save))
                .OnMainThread;
    }

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc) => Table.Hold(doc, Viewport.Map(static id => Seq(id)));

    protected internal override IO<Unit> Restore(RhinoDoc doc)
        => Mask.Map(IO.pure).IfNone(() => LayerStateMask.Read(doc))
            .Bind(mask => Calls.Accepted(() => doc.NamedLayerStates.Restore(Name, mask.Effective, Conversions.Unset(Viewport))));
}

public sealed class LayerStates : NamedTable {
    private LayerStates() : base(StringComparer.Ordinal) { }

    public static LayerStates Table { get; } = new();

    // --- [ROWS]

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedLayerStates.Names).Filter(Shown).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    protected internal override IO<Unit> Rename(RhinoDoc doc, NamedEntry entry, StateName name) => Reversible(doc, entry, name, Renamed);

    protected internal override IO<Unit> Delete(RhinoDoc doc, NamedEntry entry) => Removed(doc, entry.Name);

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc, Option<Seq<Guid>> viewports)
        => (from serial in IO.lift(() => doc.RuntimeSerialNumber)
            from currentLayerId in IO.lift(() => Optional(doc.Layers.FindIndex(doc.Layers.CurrentLayerIndex)).Map(static layer => layer.Id))
            from live in Layers.UnsortedLive(doc)
            let overrides = new StyleOverride(Layers: toHashMap(live.Map(static layer => (layer.Id, Seq<Step<Layer>>()))))
            from styleHold in StyleHolds.Acquire(doc, overrides, viewports)
            let currentHold = new DocumentHold(currentLayerId.Match(
                Some: id => IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))
                    .Bind(open => Optional(open.Layers.FindId(id)).Filter(static layer => !layer.IsDeleted).Map(layer => (Open: open, layer.Index)))
                    .Match(
                        Some: found => found.Open.Layers.CurrentLayerIndex == found.Index
                            ? unit
                            : Fault.Unless(found.Open.Layers.SetCurrentLayerIndex(found.Index, quiet: true), RhinoReason.Declined, id),
                        None: static () => unit))
                    .OnMainThread,
                None: static () => unitIO))
            select currentHold.Combine(styleHold)).OnMainThread;

    protected internal override Option<Func<RhinoDoc, FilePath, Option<Seq<StateName>>, IO<Unit>>> Import
        => Some(Imported);

    // --- [WRITES]

    internal static IO<Unit> Written(RhinoDoc doc, Seq<string> names, IO<Unit> write)
        => names.IterM(name => when(IO.lift(() => Present(doc, name)), Removed(doc, name)).As())
            >> EditTransaction.Held(IO.pure(new DocumentHold(names.IterM(name => when(IO.lift(() => Present(doc, name)), Deleted(doc, name)).As()))), write);

    private static IO<Unit> Imported(RhinoDoc doc, FilePath path, Option<Seq<StateName>> names) {
        return names.Match(
            Some: wanted => wanted.IsEmpty
                ? unitIO
                : IO.lift(static () => Path.Join(Path.GetTempPath(), $"{Guid.NewGuid():N}.3dm")).Bind(staged =>
                    new DocumentSource.Headless().Use(headless => Read(headless).Bind(filed => Stage(headless, filed, wanted, staged)))
                        .Bind(chosen => ImportFile(doc, staged, chosen, path))
                        .Ensuring(IO.lift(() => File.Delete(staged)))),
            None: () => new DocumentSource.Headless().Use(Read).Bind(filed => ImportFile(doc, path.To(), filed, path)));

        IO<Seq<string>> Read(RhinoDoc headless)
            => IO.lift(() => {
                int imported = headless.NamedLayerStates.Import(path.To());
                Seq<string> filed = Conversions.Rows(headless.NamedLayerStates.Names);
                return Fault.Unless(imported == filed.Count, RhinoReason.Unreadable, path).Map(_ => filed);
            });

        static IO<Seq<string>> Stage(RhinoDoc headless, Seq<string> filed, Seq<StateName> wanted, string staged)
            => IO.lift(() => toSeq(wanted.Map(static name => (string)name).Distinct(Table.Comparer))
                    .Traverse(name => filed.Find(held => Table.Comparer.Equals(held, name)).ToFin(Table.Missing(name))).As())
                .Bind(chosen => {
                    HashSet<string> keep = toHashSet(chosen);
                    return filed.Filter(name => !keep.Contains(name)).MapM(name => Deleted(headless, name)).Map(unit)
                        >> use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false })
                            .Bind(options => Calls.Accepted(() => headless.WriteFile(staged, options)))
                            .Map(_ => chosen).Bracket();
                });
    }

    private static IO<Unit> ImportFile(RhinoDoc doc, string source, Seq<string> expected, FilePath origin)
        => Written(doc, expected, IO.lift(() => Fault.Unless(doc.NamedLayerStates.Import(source) == expected.Count, RhinoReason.Declined, origin)));

    private static IO<Unit> Removed(RhinoDoc doc, string name) => Removed(name, held => Present(doc, held), (from, to) => Renamed(doc, from, to), held => Deleted(doc, held));

    private static bool Present(RhinoDoc doc, string name) => doc.NamedLayerStates.FindName(name) >= 0;

    private static IO<Unit> Renamed(RhinoDoc doc, string name, string newName) => Calls.Accepted(() => doc.NamedLayerStates.Rename(name, newName));

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.NamedLayerStates.Delete(name));
}
