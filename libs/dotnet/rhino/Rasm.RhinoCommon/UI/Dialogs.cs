using System.Runtime.CompilerServices;
using Eto.Drawing;
using Rasm.RhinoCommon.Document.Files;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Inputs;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Forms;
using UnitsNet;

namespace Rasm.RhinoCommon.UI;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record Answer<T> where T : notnull {
    public sealed record Given(T Value) : Answer<T>;

    public sealed record Suppressed : Answer<T>;
}

[SmartEnum]
public sealed partial class FileBrowse {
    public static readonly FileBrowse OpenFile = new(static (title, current, types, _) =>
        IO.lift(() => new OpenFileDialog { Title = title.Local, FileName = current, Filter = Filter(types) })
            .Bind(static dialog => Showing.Ask(() => (dialog.ShowOpenDialog(), dialog.FileName))));

    public static readonly FileBrowse SaveFile = new(static (title, current, types, _) =>
        IO.lift(() => new SaveFileDialog { Title = title.Local, FileName = current, Filter = Filter(types), DefaultExt = Conversions.Unset(types.Head.Bind(static row => row.Extensions.Head)) })
            .Bind(static dialog => Showing.Ask(() => (dialog.ShowSaveDialog(), dialog.FileName))));

    public static readonly FileBrowse SelectFolder = new(static (title, current, _, document) =>
        use(() => new Eto.Forms.SelectFolderDialog { Title = title.Local })
            .Bind(dialog => IO.lift(() => Conversions.Present(current).Iter(path => dialog.Directory = path))
                >> Showing.Ask(() => (dialog.ShowDialog(Showing.Parent(document)) is Eto.Forms.DialogResult.Ok, dialog.Directory))).Bracket());

    [UseDelegateFromConstructor]
    public partial IO<string> Asked(LocalizeStringPair title, string current, Seq<FileTypeRow> types, Option<RhinoDoc> document);

    private static string Filter(Seq<FileTypeRow> types) => Showing.Filter(types.Map(static row => (row.Description, row.Extensions)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class Showing {

    // --- [ASKS]

    internal static readonly IO<Unit> s_attended =
        IO.lift(static () => guard(!RhinoApp.IsRunningUnattended, Errors.Cancelled).ToFin());

    public static IO<T> Ask<T>(Func<Option<T>> show) => s_attended >> IO.lift(() => show().ToFin(Errors.Cancelled));

    public static IO<T> Ask<T>(Func<(bool Accepted, T Answer)> show) => Ask(() => Some(show())).Bind(static held => held.Accepted ? IO.pure(held.Answer) : IO.fail<T>(Errors.Cancelled));

    internal static Eto.Forms.Window Parent(Option<RhinoDoc> doc)
        => doc.Bind(static held => Optional(RhinoEtoApp.MainWindowForDocument(held))).IfNone(static () => RhinoEtoApp.MainWindow);

    // --- [MESSAGES]

    public static IO<ShowMessageResult> ShowMessage(
        Option<RhinoDoc> doc, LocalizeStringPair message, LocalizeStringPair title, ShowMessageButton buttons = ShowMessageButton.OK, ShowMessageIcon icon = ShowMessageIcon.None,
        ShowMessageDefaultButton defaultButton = ShowMessageDefaultButton.Button1, ShowMessageOptions options = ShowMessageOptions.None, ShowMessageMode mode = ShowMessageMode.ApplicationModal)
        => Ask(() => Some(Dialogs.ShowMessage(Parent(doc), message.Local, title.Local, buttons, icon, defaultButton, options, mode)));

    // --- [LISTS]

    public static IO<T> ShowListBox<T>(LocalizeStringPair title, LocalizeStringPair message, IterableNE<ChoiceItem<T>> items, Option<ChoiceItem<T>> selected) where T : notnull
        => Ask(() => Optional(Dialogs.ShowListBox(title.Local, message.Local, items.ToArray(), selected.ValueUnsafe()) as ChoiceItem<T>)).Map(static picked => picked.Value);

    public static IO<Seq<(T Item, bool Checked)>> ShowCheckListBox<T>(LocalizeStringPair title, LocalizeStringPair message, Seq<(ChoiceItem<T> Row, bool Checked)> rows) where T : notnull
        => Ask(() => Optional(Dialogs.ShowCheckListBox(title.Local, message.Local, rows.Map(static row => row.Row).ToArray(), [.. rows.Map(static row => row.Checked)])))
            .Map(states => rows.Zip(toSeq(states), static (row, state) => (Item: row.Row.Value, Checked: state)).Strict());

    public static IO<Seq<(LocalizeStringPair Name, string Value)>> ShowPropertyListBox(LocalizeStringPair title, LocalizeStringPair message, Seq<(LocalizeStringPair Name, string Value)> rows)
        => Ask(() => Optional(Dialogs.ShowPropertyListBox(title.Local, message.Local, rows.Map(static row => row.Name.Local).ToArray(), [.. rows.Map(static row => row.Value)])))
            .Map(values => rows.Zip(toSeq(values), static (row, value) => (row.Name, Value: value)).Strict());

    public static IO<T> ShowContextMenu<T>(Seq<Seq<(ChoiceItem<T> Item, bool Enabled, bool Checked)>> groups, System.Drawing.Point screen) where T : notnull
        => from rows in IO.lift(() => groups
               .Map(static choices => choices.Map(static choice => (
                   Text: choice.Item.ToString(),
                   Mode: (choice.Checked ? 2 : 0) + (choice.Enabled ? 0 : 1),
                   Value: Some(choice.Item.Value))))
               .Intersperse(Seq((Text: Conversions.Unset(Option<string>.None), Mode: 0, Value: Option<T>.None)))
               .Flatten()
               .Strict())
           from picked in Ask(() => Conversions.Present(Dialogs.ShowContextMenu(rows.Map(static row => row.Text), screen, rows.Map(static row => row.Mode))).Bind(index => rows[index].Value))
           select picked;

    // --- [VALUES]

    public static IO<(UnitsNet.Length Min, UnitsNet.Length Max)> ShowRangeDialog(RhinoDoc doc, LocalizeStringPair title, (UnitsNet.Length Min, UnitsNet.Length Max) range, (bool Min, bool Max) editable)
        => from units in IO.lift(() => Space.Model.Read(doc))
           from chosen in ShowRangeDialog(doc, title, (Quantities.As(range.Min, units.LengthUnit), Quantities.As(range.Max, units.LengthUnit)), editable, units.Precision)
           select (Quantities.From(chosen.Min, units.LengthUnit), Quantities.From(chosen.Max, units.LengthUnit));

    public static IO<(double Min, double Max)> ShowRangeDialog(RhinoDoc doc, LocalizeStringPair title, (double Min, double Max) range, (bool Min, bool Max) editable, int decimals)
        => use(() => new RangeDialog(range.Min, range.Max, decimals, decimals, editable.Min, editable.Max) { Title = title.Local })
            .Bind(dialog => Ask(() => (dialog.ShowSemiModal(doc, RhinoEtoApp.MainWindowForDocument(doc)), (dialog.Min, dialog.Max)))).Bracket();

    public static IO<string> ShowEditBox(LocalizeStringPair title, LocalizeStringPair message, string text, bool multiline)
        => Ask(() => (Dialogs.ShowEditBox(title.Local, message.Local, text, multiline, out string edited), edited));

    public static IO<PlotWeight> ShowPrintWidths(LocalizeStringPair title, LocalizeStringPair message, PlotWeight selected)
        => Ask(() => Conversions.Present(Dialogs.ShowPrintWidths(title.Local, message.Local, selected.ToHost())).Map(PlotWeight.FromHost));

    // --- [COLORS]

    public static IO<Color4f> ShowColorDialog(RhinoDoc doc, Color4f initial, bool allowAlpha, Option<NamedColorList> palette, Option<Func<Color4f, IO<Unit>>> preview)
        => IO.lift(() => new StrongBox<Color4f>(initial)).Bind(color => Ask(() => (
            Dialogs.ShowColorDialog(RhinoEtoApp.MainWindowForDocument(doc), ref color.Value, allowAlpha, palette.ValueUnsafe(), preview.Map(static deliver => (Dialogs.OnColorChangedEvent)(shown => Session.Start(deliver(shown)))).ValueUnsafe()),
            color.Value)));

    public static IO<ColorListEntry> ShowColorList(Option<RhinoDoc> doc, ColorList colors, Color initial, bool allowAlpha)
        => use(() => new ColorListDialog { ColorList = colors, Color = initial, AllowAlpha = allowAlpha })
            .Bind(dialog => Ask(() => dialog.ShowDialog(Parent(doc)) switch { Eto.Forms.DialogResult.Ok => Optional(dialog.SelectedEntry), _ => None })).Bracket();

    // --- [TABLES]

    public static IO<(ComponentRef<Layer> Layer, bool MadeCurrent)> ShowSelectLayerDialog(RhinoDoc doc, ComponentRef<Layer> initial, LocalizeStringPair title, bool showNewLayerButton, Option<bool> setCurrent)
        => from start in Document.Tables.Rows.Find(doc.Layers, initial)
           from layer in IO.lift(() => new StrongBox<int>(start.Index))
           from current in IO.lift(() => new StrongBox<bool>(setCurrent.IfNone(noneValue: false)))
           from chosen in Ask(() => (
               Dialogs.ShowSelectLayerDialog(ref layer.Value, title.Local, showNewLayerButton, setCurrent.IsSome, ref current.Value),
               (Layer: (ComponentRef<Layer>)layer.Value, MadeCurrent: current.Value)))
           select chosen;

    public static IO<Seq<ComponentRef<Layer>>> ShowSelectMultipleLayersDialog(RhinoDoc doc, Seq<ComponentRef<Layer>> defaults, LocalizeStringPair title, bool showNewLayerButton)
        => Indices(doc, defaults).Bind(indices => Ask(() => (
            Dialogs.ShowSelectMultipleLayersDialog(indices, title.Local, showNewLayerButton, out int[] layerIndices),
            toSeq(layerIndices).Map<ComponentRef<Layer>>(static index => index).Strict())));

    public static IO<Unit> ShowLayerMaterialDialog(RhinoDoc doc, Seq<ComponentRef<Layer>> layers)
        => Indices(doc, layers).Bind(indices => Ask(() => (Dialogs.ShowLayerMaterialDialog(doc, indices), unit)));

    public static IO<LinetypeRef> ShowSelectLinetypeDialog(RhinoDoc doc, LinetypeRef initial, bool displayByLayer)
        => initial.Resolve(doc)
            .Map(static start => new StrongBox<int>(start))
            .Bind(linetype => Ask(() => (Dialogs.ShowSelectLinetypeDialog(ref linetype.Value, displayByLayer), linetype.Value)))
            .Bind(static chosen => IO.lift(Conversions.Required(LinetypeRef.FromHost(chosen))));

    private static IO<Seq<int>> Indices(RhinoDoc doc, Seq<ComponentRef<Layer>> layers)
        => Products.Each(layers.Map(layer => Document.Tables.Rows.Find(doc.Layers, layer).Map(static found => found.Index)));

    // --- [FILES]

    public static IO<Seq<string>> ShowOpenFileDialog(Func<OpenFileDialog> make)
        => IO.lift(make).Bind(static dialog => Ask(() => (dialog.ShowOpenDialog(), toSeq(dialog.FileNames))));

    internal static string Filter(Seq<(string Description, Seq<string> Extensions)> rows)
        => string.Join('|', rows.Map(static row => $"{row.Description}|{string.Join(';', row.Extensions.Map(static extension => $"*{extension}"))}"));

    // --- [SUPPRESSION]

    public static IO<Answer<T>> Suppressing<T>(Preference<bool> shows, Func<Eto.Forms.CheckBox, IO<T>> show) where T : notnull
        => shows.Read.Bind(showing => showing
            ? (from box in use(static () => new Eto.Forms.CheckBox { Text = LocalText.Of("Do not show again").Local })
               from answer in show(box)
               from kept in when(box.Checked is true, shows.Write(value: false)).As()
               select (Answer<T>)new Answer<T>.Given(answer)).Bracket()
            : IO.pure<Answer<T>>(new Answer<T>.Suppressed()));

    public static IO<Unit> ResetMessageBoxes(ViewCatalog views)
        => Products.Each(views.Listed<View.Dialog>().Choose(static dialog => dialog.Suppression).Map(static shows => shows.Write(value: true))).Map(unit);
}
