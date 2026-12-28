using System.ComponentModel;
using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.FileIO;
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LayerState(string Name) : NamedState(Table, Name) {
    private const RestoreLayerProperties InViewports =
        RestoreLayerProperties.ViewportVisible | RestoreLayerProperties.ViewportColor | RestoreLayerProperties.ViewportPrintColor
        | RestoreLayerProperties.ViewportPrintWidth | RestoreLayerProperties.NewDetailOn;

    private static readonly Seq<(string Key, RestoreLayerProperties Half)> s_halves = [("ModelPropertiesChecked", ~InViewports), ("ViewportPropertiesChecked", InViewports)];

    public static NamedTable Table { get; } = new(StringComparer.Ordinal, static doc => IO.lift(() => Names(doc).Map<NamedState>(static name => new LayerState(name)).Strict())) {
        Hold = Current,
        Importing = Some<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>>(Imported),
    };

    public Option<Guid> Viewport { get; init; }

    [Description("Saves the layers as they look under these changes and leaves the model as it is")]
    public Option<StyleOverride> Style { get; init; }

    [Description("Restores these properties, or those checked in Rhino's Layer State Manager when none are named")]
    public Option<RestoreLayerProperties> Properties { get; init; }

    // --- [STATES]

    protected override IO<Unit> SaveCore(RhinoDoc doc) {
        IO<Unit> save = Written(doc, Seq(Name), Calls.Accepted(() => doc.NamedLayerStates.Save(Name, Conversions.Unset(Viewport)) >= 0));
        return Style.Match(
            Some: style => style.Within(doc, save, new HoldScope(Viewport.Map(static id => Seq(id)), Some<HoldMode>(new HoldMode.Transient(PreserveModified: false)))),
            None: () => save);
    }

    protected override IO<Unit> RestoreCore(RhinoDoc doc)
        => Properties.Map(IO.pure).IfNone(() => Checked(doc))
            .Bind(properties => Calls.Accepted(() => doc.NamedLayerStates.Restore(Name, properties, Conversions.Unset(Viewport))));

    protected override IO<Unit> RenameCore(RhinoDoc doc, string from, string to) => Calls.Accepted(() => doc.NamedLayerStates.Rename(from, to));

    protected override IO<Unit> DeleteCore(RhinoDoc doc) => SetAside(doc, name => Stored(doc, name), name => Deleted(doc, name));

    protected override IO<DocumentHold> Hold(RhinoDoc doc) => Current(doc, Viewport.Map(static id => Seq(id)));

    private static IO<DocumentHold> Current(RhinoDoc doc, Option<Seq<Guid>> viewports)
        => from current in IO.lift(() => Optional(doc.Layers.FindIndex(doc.Layers.CurrentLayerIndex)).Map(static layer => layer.Id))
           from live in Layers.UnsortedLive(doc)
           from styles in new StyleOverride(Layers: toHashMap(live.Map(static layer => (layer.Id, Seq<Step<Layer>>())))).Hold(doc, viewports)
           select new DocumentHold(IO.lift(() => current.Bind(id => Optional(doc.Layers.FindId(id)))
               .Filter(layer => !layer.IsDeleted && doc.Layers.CurrentLayerIndex != layer.Index)
               .Traverse(layer => Fault.Unless(doc.Layers.SetCurrentLayerIndex(layer.Index, quiet: true), RhinoReason.Declined, layer.Id)).As().Map(static _ => unit)).OnMainThread)
               .Combine(styles);

    // --- [CHECKED]

    [Description("Reads which properties Rhino's Layer State Manager restores in this document")]
    public static IO<RestoreLayerProperties> Checked(RhinoDoc doc)
        => from panel in Panel
           from section in IO.lift(() => KeyName.Validated(panel.ToString()))
           from held in UserText.Read(doc, Some(section))
           from checkedNow in IO.lift(() => {
               Option<PersistentSettings> defaults = Conversions.Present(PersistentSettings.FromPlugInId(panel).TryGetChild("LayerStates", out PersistentSettings child), child);
               RestoreLayerProperties stated = (RestoreLayerProperties)Value(nameof(RestoreLayerProperties), (uint)RestoreLayerProperties.All,
                   static (settings, key) => Conversions.Present(settings.TryGetUnsignedInteger(key, out uint flags), flags));
               return s_halves
                   .Filter(half => Value(half.Key, fallback: true, static (settings, key) => Conversions.Present(settings.TryGetBool(key, out bool value), value)))
                   .Fold(RestoreLayerProperties.None, (properties, half) => properties | (stated & half.Half));

               T Value<T>(string key, T fallback, Func<PersistentSettings, string, Option<T>> read) where T : struct, IParsable<T>
                   => held.Find(key).Bind(static text => T.TryParse(text, CultureInfo.InvariantCulture, out T value) ? Some(value) : None)
                       .IfNone(() => defaults.Bind(settings => read(settings, key)).IfNone(fallback));
           })
           select checkedNow;

    [Description("Checks these properties in Rhino's Layer State Manager for this document")]
    public static IO<Unit> Check(RhinoDoc doc, RestoreLayerProperties properties)
        => from section in Panel.Bind(static panel => IO.lift(() => KeyName.Validated(panel.ToString())))
           let halves = s_halves.Map(half => (half.Key, half.Half, On: (properties & half.Half) is not RestoreLayerProperties.None))
           let flags = halves.Filter(static half => !half.On).Fold(properties, static (sum, half) => sum | half.Half)
           from written in Commits.Write(doc, UserText.Write(doc, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(
               halves.Map(static half => (half.Key, Some(half.On.ToString(CultureInfo.InvariantCulture))))
                   .Add((nameof(RestoreLayerProperties), Some(((uint)flags).ToString(CultureInfo.InvariantCulture))))), Some(section)))
           select written;

    private static IO<Guid> Panel => IO.lift(static () => Conversions.Required(Conversions.Present(PlugIn.IdFromName("Commands"))));

    // --- [IMPORT]

    private static IO<Unit> Imported(RhinoDoc doc, FilePath path, Option<Seq<string>> names) {
        return names.Match(
            Some: wanted => wanted.IsEmpty
                ? unitIO
                : IO.lift(static () => Path.Join(Path.GetTempPath(), $"{Guid.NewGuid():N}.3dm")).Bind(staged =>
                    new DocumentSource.Headless().Use(headless => Read(headless).Bind(filed => Stage(headless, filed, wanted, staged)))
                        .Bind(chosen => Filed(staged, chosen))
                        .Ensuring(IO.lift(() => File.Delete(staged)))),
            None: () => new DocumentSource.Headless().Use(Read).Bind(filed => Filed(path.To(), filed)));

        IO<Unit> Filed(string source, Seq<string> expected)
            => Written(doc, expected, IO.lift(() => Fault.Unless(doc.NamedLayerStates.Import(source) == expected.Count, RhinoReason.Declined, path)));

        IO<Seq<string>> Read(RhinoDoc headless)
            => IO.lift(() => {
                int imported = headless.NamedLayerStates.Import(path.To());
                Seq<string> filed = Names(headless);
                return Fault.Unless(imported == filed.Count, RhinoReason.Unreadable, path).Map(_ => filed);
            });

        static IO<Seq<string>> Stage(RhinoDoc headless, Seq<string> filed, Seq<string> wanted, string staged)
            => from chosen in IO.lift(() => toSeq(wanted.Distinct(Table.Names))
                   .Traverse(name => filed.Find(held => Table.Names.Equals(held, name)).ToFin(Fault.Of(RhinoReason.Missing, name))).As())
               from dropped in filed.Filter(name => !chosen.Exists(kept => kept == name)).IterM(name => Deleted(headless, name))
               from written in use(static () => new FileWriteOptions { SuppressDialogBoxes = true, UpdateDocumentPath = false })
                   .Bind(options => Calls.Accepted(() => headless.WriteFile(staged, options))).Bracket()
               select chosen;
    }

    // --- [ROWS]

    private static Seq<string> Names(RhinoDoc doc) => Conversions.Rows(doc.NamedLayerStates.Names);

    private static bool Stored(RhinoDoc doc, string name) => doc.NamedLayerStates.FindName(name) >= 0;

    private static IO<Unit> Deleted(RhinoDoc doc, string name) => Calls.Accepted(() => doc.NamedLayerStates.Delete(name));

    private static IO<Unit> Written(RhinoDoc doc, Seq<string> names, IO<Unit> write)
        => names.IterM(name => when(IO.lift(() => Stored(doc, name)), new LayerState(name).DeleteCore(doc)).As())
            >> EditTransaction.Held(IO.pure(new DocumentHold(names.IterM(name => when(IO.lift(() => Stored(doc, name)), Deleted(doc, name)).As()))), write);
}
