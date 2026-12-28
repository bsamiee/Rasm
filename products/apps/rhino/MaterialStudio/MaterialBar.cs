using MaterialStudio.Editing;
using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace MaterialStudio;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialBar {
    internal static Command<StudioState> Apply { get; } = Row.Run<StudioState>("Apply", static state => state.Applied)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Enter))) with {
        Shown = static state => state.Differs && !state.Selected.IsEmpty && state.Bench.Aimed.IsNone,
        Help = "Put this material on what is outlined, as one undo step.",
        Emphasis = Emphasis.Primary,
    };

    internal static Command<StudioState>.Choose<Reach> ApplyTo { get; } = Row.Choose<StudioState, Reach>("Apply To", Reach.Offered,
        static (state, reach) => state.With(bench => bench with { Reach = reach })) with {
        Face = static (state, reach) => new Item<Reach>(reach.Caption(state)),
        Shown = static state => Apply.Shown(state) && state.Bench.SettingOut.IsNone,
        Help = "How far the material goes. The model outlines it.",
    };

    internal static Field<StudioState, bool> Original { get; } = Row.Of(static (StudioState state) => state.Bench.Original)
        .Styled(control: ControlKind.Momentary, keys: Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None })) with {
        Help = "Hold to see the model as it is.",
        Shown = static state => state.IsPreviewed || state.Bench.Original,
    };

    internal static Group<StudioState> Material { get; } = new(
        Row.Run<StudioState>("Follow the Selection", static state => state.Take("Follow the Selection", None)) with {
            Shown = static state => state.Bench.Subject.IsSome,
            Help = "Work on whatever the selected surfaces share.",
        },
        Row.Run<StudioState>("Pick From the Model", static state => Placement.Sampled(state, "Pick a surface whose material you want",
            material => StudioState.Picked(state.Document, material))) with { Help = "Click a surface and work on its material." },
        Row.Run<StudioState>("Add to Model", static state => state.Keep) with { Shown = static state => state.IsDraft },
        Row.Run<StudioState>("Make This One Its Own", static state => state.Appearance.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialAppearance)))
            .Map(appearance => StudioState.Draft(state.Document, appearance, Some(state.Title)))) with {
            Shown = static state => state.Stored.Exists(static entry => entry.Editable),
            Help = "Edit a copy, leaving every other use as it is.",
        },
        Row.Run<StudioState>("Select Its Uses", static state => state.Stored.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialEntry)))
            .Map(entry => new MaterialTarget.Uses(entry.Id).Select(state.Document).Map(static _ => unit))) with {
            Shown = static state => state.Stored.IsSome,
        },
        Row.Choose<StudioState, MaterialEntry>("In This Model", static state => state.Materials,
            static (state, entry) => state.With(bench => bench.With(new Subject.Stored(entry.Id)))) with {
            Face = static (_, entry) => new Item<MaterialEntry>(entry.Name) { Note = Used(entry), Terms = [entry.Kind, entry.Tags] },
            Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
            Shown = static state => !state.Materials.IsEmpty,
        }) { Name = "Material", Key = new Key.Named(nameof(Material)), Folded = true };

    internal static Pane<StudioState> Overlay { get; } = new("Material Studio",
        new Place.Floating(UnitPoint.Bottom, UnitPoint.BottomTrailing, UnitPoint.BottomLeading) { Region = Region.Active, Movable = true }, Drawn) {
        Tier = Tier.Strip,
        Style = StyleRole.Flex,
        Focus = Material.Key,
        Keys = Some<Shortcut>(new Shortcut.Pressed('/') { Modifiers = KeyModifiers.Primary | KeyModifiers.Option }),
    };

    // --- [DRAWING]

    private static Option<View> Drawn(StudioState state, Snapshot<StudioState> snapshot, SessionView session, SolvedTheme theme) {
        bool open = session.Panel == PanelState.Docked || session.Panel == PanelState.Undocked;
        (string title, Option<string> standing) = Described(state);
        return Some<View>(new View.Flex(PhysicalAxis.Horizontal, [
            (Material with { Name = string.Join(", ", title.Cons(standing.ToSeq())) }).Button(snapshot, face: Faced(Swatch(state), title, standing)) with {
                Width = new Sizing.Grow(Factor.Clamped(1_000f)) { Max = new StyleLength { Controls = 7f } },
            },
            .. state.Finish.Map<View>(finish => StateEditor.States.Button(snapshot, face: Faced([], finish.Design.State.IfNone(StateEditor.Built), None)) with {
                Width = Sizing.Content with { Max = new StyleLength { Controls = 5f } },
            }).ToSeq(),
            View.Divider(PhysicalAxis.Horizontal),
            new Toolbar<StudioState>(StudioTools.All.Map<Row<StudioState>>(tool => Row.Run<StudioState>(tool.Name, held =>
                session.Panel == PanelState.Undocked && session.Tool == tool.Key ? StudioPanel.Close(held.Document) : StudioPanel.Open(held.Document, tool.Key)) with {
                Key = tool.Key,
                Help = tool.Help,
                Shown = tool.Shown,
            }), snapshot) {
                Axis = PhysicalAxis.Horizontal, Chosen = open ? [session.Tool] : [],
            }.Styled(new ToolbarStyle { Labels = LabelPresentation.Labeled, Gap = Some<StyleLength>(Gap.Inner), Align = UnitPoint.Leading }).Stretched(PhysicalAxis.Horizontal),
            .. Hint(state).Map<View>(static hint => new View.Text(hint) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq(),
            .. ApplyTo.Shown(state) ? Seq<View>(
                View.Divider(PhysicalAxis.Horizontal),
                ApplyTo.Button(snapshot, face: Faced([], state.Reach.Caption(state), Some(LocalText.Culture.Figure(state.Reach.Count(state))))) with {
                    Width = Sizing.Content with { Max = new StyleLength { Controls = 6f } },
                }) : [],
            .. Apply.Shown(state) ? Seq(Apply.Button(snapshot)) : [],
        ]) {
            Align = UnitPoint.Center,
            Gap = Gap.Inner,
            Width = new Sizing.Fixed(new StyleLength(Width(session, theme))),
            Style = StudioTheme.Bar,
            Accessibility = new() { Role = AccessibilityRole.Toolbar, Label = "Material Studio", Orientation = PhysicalAxis.Horizontal },
        });
    }

    private static View Faced(Seq<View> lead, string title, Option<string> note)
        => new View.Flex(PhysicalAxis.Horizontal, [
            .. lead,
            new View.Text(title) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }.Stretched(PhysicalAxis.Horizontal),
            .. note.Map<View>(static text => new View.Text(text) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq(),
            new View.Layers { Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = 90f }) },
        ]) { Align = UnitPoint.Center, Gap = Gap.Cell }.Stretched(PhysicalAxis.Horizontal);

    private static Seq<View> Swatch(StudioState state) {
        Sizing side = new Sizing.Fixed(new StyleLength { Controls = 0.8f });
        return (MaterialTile.Picture(state, state.Shown).Map<View>(static picture => new LivePicture(picture))
            || state.Shown.Physical.Map(static physical => ColorPicker.Patch(RhinoTheme.ToUnicolour(physical.BaseColor)))).Map(view => view with { Width = side, Height = side }).ToSeq();
    }

    private static float Width(SessionView session, SolvedTheme theme) {
        float margin = theme.Points(Gap.Float);
        return float.Max(theme.Control, float.Min(theme.Points(new StyleLength { Controls = 22f }), session.Stage.Active.Map(region => {
            Seq<SKRect> beside = toSeq(region.Occupied.Filter(box => box.Bottom > region.Frame.Bottom - 2f * (theme.Control + margin))
                .OrderBy(static box => box.Left)).Strict();
            return region.Frame.Left.Cons(beside.Map(static box => box.Right))
                .Zip(beside.Map(static box => box.Left).Add(region.Frame.Right), static (start, end) => end - start).Max(0f) - 2f * margin;
        }).IfNone(float.PositiveInfinity)));
    }

    // --- [WORDING]

    private static string Used(MaterialEntry entry) => LocalText.Write("{count, plural, =0 {Not used} one {{count, number} use} other {{count, number} uses}}", ("count", entry.Uses));

    private static (string Title, Option<string> Standing) Described(StudioState state) => (state.Shown, state.Wearing.Count) switch {
        ( { Entry.IsSome: true } shown, _) => (shown.Title, shown.Entry.Map(Used)),
        ( { Appearance.IsSome: true } shown, _) => (shown.Title, "Draft"),
        (_, > 1 and var mixed) => (LocalText.Write("{count, number} materials", ("count", mixed)), None),
        (var none, _) => (none.Title, None),
    };

    private static Option<string> Hint(StudioState state) => state switch {
        { Bench.Original: true } => "The model as it is",
        { Shown.Appearance.IsNone: true, Selected.IsEmpty: true, Stretched.IsEmpty: false } => "Place lays walls that were cut elsewhere",
        { Shown.Appearance.IsNone: true, Selected.IsEmpty: true } => "Click a surface to work on it",
        { Differs: true, IsPreviewed: false } => "Click a surface to see it there",
        { Differs: true, Selected.IsEmpty: false, Reached.IsEmpty: true } => "Nothing here would change",
        { Differs: true, Realtime: true } => "Shows here once applied",
        _ => None,
    };
}
