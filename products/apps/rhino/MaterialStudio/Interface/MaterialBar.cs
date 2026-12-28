using System.Globalization;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.StockDialogs;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Mounting;
using Rasm.Skia.Panels;
using Rasm.Skia.Styling;

namespace MaterialStudio.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class MaterialBar {
    internal static Rasm.Editing.Fields.Operation<StudioState> Apply { get; } = Row.Run<StudioState>("Apply", static state => state.Applied) with {
        Shown = static state => state.Differs && !state.Selected.IsEmpty,
        Help = "Put this material on what is outlined, as one undo step.",
        Emphasis = Emphasis.Primary,
    };

    internal static Field<StudioState, bool> Original { get; } = Row.Of(static (StudioState state) => state.Bench.Original)
        .Styled(control: ControlKind.Momentary, keys: Some<Shortcut>(new Shortcut.Held('\\') { Modifiers = KeyModifiers.None })) with {
        Help = "Hold to see the model as it is.",
        Shown = static state => !state.Previewed.IsEmpty || state.Bench.Original,
    };

    private static readonly Offer<StudioState, Reach> s_reach = Row.Choose<StudioState, Reach>("Reach", Reach.Offered,
        static (state, reach) => state with { Bench = state.Bench with { Reach = reach } }) with {
        Face = static (state, reach) => new Item<Reach>(reach.Caption(state)),
        Shown = Apply.Shown,
    };

    private static readonly Group<StudioState> s_material = new(
        Row.Run<StudioState>("Follow the Selection", static state => state.Follow) with {
            Shown = static state => state.Bench.Subject is not Subject.Selection,
            Help = "Work on whatever the selected surfaces share.",
        },
        Row.Run<StudioState>("Pick From the Model", Placement.Sampled) with { Help = "Click a surface and work on its material." },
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
            static (state, entry) => state with { Bench = state.Bench.With(new Subject.Stored(entry.Id)) }) with {
            Face = static (_, entry) => new Item<MaterialEntry>(entry.Name) { Section = entry.Kind },
            Identity = Some<Func<MaterialEntry, Key>>(static entry => entry.Key),
            Shown = static state => !state.Materials.IsEmpty,
        }) { Key = new Key.Named(nameof(Subject)) };

    internal static Pane<StudioState> Pane { get; } = Rasm.Skia.Panels.Pane.Overlay<StudioState>("Material Studio",
        new Place.Floating(UnitPoint.Bottom) { Region = Region.Active, Movable = true }, Drawn) with {
        Tier = Tier.Strip,
        Style = StyleRole.Flex,
    };

    // --- [DRAWING]

    private static Option<View> Drawn(StudioState state, Snapshot<StudioState> snapshot, SessionView session, SolvedTheme theme) {
        bool open = session.Panel != PanelState.Closed && session.Panel != PanelState.Collapsed;
        Toolbar<StudioState> Listed(params Seq<Row<StudioState>> rows) => new(rows, snapshot) {
            Axis = PhysicalAxis.Horizontal, Gap = Gap.Inner, Labels = LabelPresentation.Labeled, Align = UnitPoint.Center, Grouping = GroupPresentation.Dropdown,
        };
        Toolbar<StudioState> tools = Listed([
            .. StudioTools.All.Filter(tool => tool.Shown(state)).Map<Row<StudioState>>(tool =>
                Row.Run<StudioState>(tool.Name, held => StudioPanel.Toggle(held.Document, tool.Key)) with {
                    Key = tool.Key, Help = tool.Help, Emphasis = open && session.Tool == tool.Key ? Emphasis.Primary : Emphasis.Standard,
                }),
            s_reach with { Name = state.Reach.Caption(state) }, Apply,
        ]) with { CollapseFrom = CollapseEnd.Start, Pinned = toHashSet(Apply.Key.ToSeq()) };
        View bar = new View.Flex(PhysicalAxis.Horizontal, [
            .. Swatch(state).ToSeq(), Listed(s_material with { Name = state.Title }),
            new View.Text(Note(state)) { Role = TypeRole.Note, MaxLines = 1 },
            View.Divider(PhysicalAxis.Horizontal), tools,
        ]) { Align = UnitPoint.Center, Gap = Gap.Inset };
        return Some<View>(new View.Fitted(bar, tools) {
            Style = new(Appearance.Bar),
            Along = PhysicalAxis.Horizontal,
            Spoken = Accessible.Derived with { Role = AccessRole.Toolbar, Label = state.Title, Orientation = PhysicalAxis.Horizontal },
        });
    }

    private static string Note(StudioState state) => (state.Bench.Original, state.Bench.Subject, state.Stored.IsSome, state.Selected.Count) switch {
        (true, _, _, _) => "The model as it is",
        (_, Subject.Draft, _, _) => "Draft",
        (_, _, true, _) => "In the model",
        (_, _, false, 0) => "Click a surface to work on it",
        (_, _, false, var count) => string.Create(CultureInfo.CurrentCulture, $"{state.Wearing.Count} materials on {count} surfaces"),
    };

    private static Option<View> Swatch(StudioState state)
        => state.Physical.Map<View>(static physical => new View.Layers {
            BoxSizing = new BoxSizing(new Sizing.Fixed(new StyleLength { Controls = 0.8f }), new Sizing.Fixed(new StyleLength { Controls = 0.8f })),
            Style = ElementStyle.Styled(Appearance.Swatch, new ViewStyle {
                Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(ValueKind.Unicolour.Made(physical.BaseColor)))),
            }),
            Spoken = Accessible.Derived with { Label = "Base color" },
        });
}
