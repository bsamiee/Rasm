using MaterialStudio.Library;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace MaterialStudio.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialBar {
    internal static Command<StudioState> Apply { get; } = Row.Run<StudioState>("Apply", static state => state.Applied)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Enter))) with {
        Shown = static state => state.Differs && !state.Selected.IsEmpty,
        Help = "Put this material on what is outlined, as one undo step.",
        Emphasis = Emphasis.Primary,
    };

    internal static Command<StudioState>.Choose<Reach> ApplyTo { get; } = Row.Choose<StudioState, Reach>("Apply To", Reach.Offered,
        static (state, reach) => state with { Bench = state.Bench with { Reach = reach } }) with {
        Face = static (state, reach) => new Item<Reach>(reach.Caption(state)),
        Shown = static state => Apply.Shown(state) && state.Bench.SettingOut.IsNone,
        Help = "How far the material goes. The model outlines it.",
    };

    internal static Field<StudioState, bool> Original { get; } = Row.Of(static (StudioState state) => state.Bench.Original)
        .Styled(control: ControlKind.Momentary, keys: Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None })) with {
        Help = "Hold to see the model as it is.",
        Shown = static state => !state.Previewed.IsEmpty || state.Bench.Original,
    };

    private static readonly Command<StudioState>.Choose<MaterialEntry> s_stored = Row.Choose<StudioState, MaterialEntry>("In This Model", static state => state.Materials,
        static (state, entry) => state with { Bench = state.Bench.With(new Subject.Stored(entry.Id)) }) with {
        Face = static (_, entry) => new Item<MaterialEntry>(entry.Name) { Section = "In this model", Note = Used(entry), Terms = [entry.Kind, entry.Tags] },
        Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
        Shown = static state => !state.Materials.IsEmpty,
    };

    private static readonly Seq<Row<StudioState>> s_actions = [
        Row.Run<StudioState>("Follow the Selection", static state => state.Follow) with {
            Shown = static state => state.Bench.Subject is not Subject.Selection,
            Help = "Work on whatever the selected surfaces share.",
        },
        Row.Run<StudioState>("Pick From the Model", static state => Placement.Sampled(state)) with { Help = "Click a surface and work on its material." },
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
    ];

    internal static Group<StudioState> Material { get; } = new([.. s_actions, s_stored]) { Name = "Material", Key = new Key.Named(nameof(Subject)) };

    internal static Pane<StudioState> Overlay { get; } = Pane.Overlay<StudioState>("Material Studio",
        new Place.Floating(UnitPoint.Bottom, UnitPoint.BottomTrailing, UnitPoint.BottomLeading) { Region = Region.Active, Movable = true }, Drawn) with {
        Tier = Tier.Strip,
        Style = StyleRole.Flex,
        Focus = Material.Key,
        Keys = Some<Shortcut>(new Shortcut.Pressed('/') { Modifiers = KeyModifiers.Primary | KeyModifiers.Option }),
    };

    // --- [DRAWING]

    private static readonly StyleLength s_width = new() { Controls = 22f };

    private static readonly Sizing s_material = new Sizing.Grow(Factor.Clamped(1_000f)) { Limits = new Limits(None, Some(new StyleLength { Controls = 7f })) };

    private static readonly Sizing s_extent = Sizing.Content with { Limits = new Limits(None, Some(new StyleLength { Controls = 6f })) };

    private static Option<View> Drawn(StudioState state, Snapshot<StudioState> snapshot, SessionView session, SolvedTheme theme) {
        bool open = session.Panel == PanelState.Docked || session.Panel == PanelState.Undocked;
        (string title, string standing) = Described(state);
        Toolbar<StudioState> tools = new(StudioTools.All.Filter(tool => tool.Shown(state)).Map<Row<StudioState>>(tool => {
            bool chosen = open && session.Tool == tool.Key;
            return Row.Run<StudioState>(tool.Name, held => chosen && session.Panel == PanelState.Undocked
                ? StudioPanel.Close(held.Document) : StudioPanel.Open(held.Document, tool.Key)) with {
                Key = tool.Key,
                Help = tool.Help,
                Emphasis = chosen ? Emphasis.Primary : Emphasis.Standard,
            };
        }), snapshot) {
            Axis = PhysicalAxis.Horizontal, Gap = Gap.Inner, Labels = LabelPresentation.Labeled, Align = UnitPoint.Leading, Pinned = open ? [session.Tool] : [],
        };
        return Some<View>(new View.Flex(PhysicalAxis.Horizontal, [
            Cell(Material, Swatch(state), title, standing, s_material, () => new Menu<StudioState>(s_actions + Offered(s_stored, snapshot), snapshot)),
            View.Divider(PhysicalAxis.Horizontal),
            tools.Stretched(PhysicalAxis.Horizontal),
            .. Hint(state).Map<View>(static hint => new View.Text(hint) { Role = TypeRole.Note, MaxLines = 1 }).ToSeq(),
            .. ApplyTo.Shown(state) ? Seq<View>(
                View.Divider(PhysicalAxis.Horizontal),
                Cell(ApplyTo, [], state.Reach.Caption(state), state.Reach.Count(state).ToString(LocalText.Culture), s_extent,
                    () => new Menu<StudioState>(Offered(ApplyTo, snapshot), snapshot))) : [],
            .. Apply.Shown(state) ? Seq(Form.Button(Apply, snapshot)) : [],
        ]) {
            Align = UnitPoint.Center,
            Gap = Gap.Inner,
            BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength(Width(session, theme))), Sizing.Content),
            Style = StudioTheme.Bar,
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Label = "Material Studio", Orientation = PhysicalAxis.Horizontal },
        });
    }

    private static View.Opening Cell(Row<StudioState> row, Seq<View> lead, string title, string note, Sizing width, Func<View> menu)
        => new(new View.Flex(PhysicalAxis.Horizontal, [
            .. lead,
            new View.Text(title) { Role = TypeRole.Body, MaxLines = 1, Truncation = Fraction.Half }.Stretched(PhysicalAxis.Horizontal),
            new View.Text(note) { Role = TypeRole.Note, MaxLines = 1 },
            new View.Layers { Style = ElementStyle.Styled(StyleRole.Chevron, new ViewStyle { Turn = 90f }) },
        ]) { Align = UnitPoint.Center, Gap = Gap.Cell }.Stretched(PhysicalAxis.Horizontal), menu) {
            Key = row.Key,
            Side = UnitPoint.Top,
            BoxSizing = new BoxSizing(width, Sizing.Content),
            Style = StyleRole.Button,
            Behavior = Behavior.None with { Help = Some<View>(new View.Text(title) { Role = TypeRole.Note }) },
            Spoken = Accessible.Derived with { Role = AccessRole.MenuButton, Label = string.Join(", ", Seq(title, note).Filter(static part => part.Length > 0)), Help = row.Help },
        };

    private static Seq<Row<StudioState>> Offered(Command<StudioState> offer, Snapshot<StudioState> snapshot)
        => CommandState.Resolve(offer, snapshot) is CommandState<StudioState>.Offered { Choices: var rows } ? rows : [];

    private static float Width(SessionView session, SolvedTheme theme) {
        float margin = theme.Points(Gap.Float);
        return float.Max(theme.Control, float.Min(theme.Points(s_width), session.Stage.Active.Map(region => {
            Seq<SKRect> beside = toSeq(region.Occupied.Filter(box => box.Bottom > region.Frame.Bottom - 2f * (theme.Control + margin))
                .OrderBy(static box => box.Left)).Strict();
            return region.Frame.Left.Cons(beside.Map(static box => box.Right))
                .Zip(beside.Map(static box => box.Left).Add(region.Frame.Right), static (start, end) => end - start).Max(0f) - 2f * margin;
        }).IfNone(float.PositiveInfinity)));
    }

    // --- [WORDING]

    private static string Used(MaterialEntry entry) => Messages.Of(typeof(MaterialBar).Assembly)
        .Write(LocalText.Culture, "{count, plural, =0 {Not used} one {# use} other {# uses}}", ("count", entry.Uses));

    private static (string Title, string Standing) Described(StudioState state) => (state.Shown, state.Wearing.Count) switch {
        ( { Entry.IsSome: true } shown, _) => (shown.Title, shown.Entry.Map(Used).IfNone("")),
        ( { Appearance.IsSome: true } shown, _) => (shown.Title, "Draft"),
        (_, > 1 and var mixed) => (string.Create(LocalText.Culture, $"{mixed} materials"), ""),
        (var none, _) => (none.Title, ""),
    };

    private static Option<string> Hint(StudioState state) => state switch {
        { Bench.Original: true } => "The model as it is",
        { Shown.Appearance.IsNone: true, Selected.IsEmpty: true } => "Click a surface to work on it",
        { Differs: true, Previewed.IsEmpty: true } => "Click a surface to see it there",
        { Differs: true, Selected.IsEmpty: false, Reached.IsEmpty: true } => "Nothing here would change",
        { Differs: true, Realtime: true } => "Shows here once applied",
        _ => None,
    };

    private static Seq<View> Swatch(StudioState state) {
        Sizing side = new Sizing.Fixed(new StyleLength { Controls = 0.8f });
        return (MaterialGallery.Picture(state, state.Shown).Map<View>(static picture => new LivePicture(picture))
            || state.Shown.Appearance.Bind(static held => Optional(held as PhysicalMaterial)).Map<View>(static physical => new View.Layers {
                Style = ElementStyle.Styled(StudioTheme.Swatch, new ViewStyle {
                    Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(ValueKind.Unicolour.Made(physical.BaseColor)))),
                }),
            })).Map(view => view with { BoxSizing = new BoxSizing(side, side) }).ToSeq();
    }
}
