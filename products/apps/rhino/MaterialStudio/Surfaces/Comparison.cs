using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Styling;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DesignChange(string Section, string Name, Differences<MaterialDesign> Change) {
    private static readonly Func<(MaterialDesign Mine, MaterialDesign Theirs), Fin<Seq<DesignChange>>> s_between
        = memo<(MaterialDesign Mine, MaterialDesign Theirs), Fin<Seq<DesignChange>>>(static pair => pair.Mine.Differences(pair.Theirs).Map(all =>
            toSeq(all.Rows.GroupBy(Sectioned, StringComparer.Ordinal)).Bind(part => Listed(pair.Mine, pair.Theirs, part.Key, all with { Rows = toSeq(part).Strict() })).Strict()));

    public Option<Unicolour> Color { get; init; }

    internal Key Key => Key.Composed(Change.Rows.Map(static row => row.Key));

    internal static Fin<Seq<DesignChange>> Between(MaterialFinish mine, MaterialFinish theirs) => s_between((mine.Design, theirs.Design));

    private static string Sectioned(Difference<MaterialDesign> row) => row.Place.Count > 1 ? string.Join(" · ", row.Place.Init) : "Steps";

    private static Seq<DesignChange> Listed(MaterialDesign mine, MaterialDesign theirs, string section, Differences<MaterialDesign> part) {
        Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> rows = part.Rows.Map(row => (Row: row, Color: Colored(theirs, row))).Strict();
        Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> colors = rows.Filter(static row => row.Color.IsSome).Strict();
        return Together(colors, "All {count, number} colors") + (colors.Count < rows.Count ? Together(rows, "All {count, number} settings") : [])
            + rows.Map(row => new DesignChange(section, Named(row.Row), part with { Rows = [row.Row] }) { Color = row.Color });

        Seq<DesignChange> Together(Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> held, string all)
            => held.Count > 1 ? [new DesignChange(section, LocalText.Write(all, ("count", held.Count)), part with { Rows = held.Map(static row => row.Row).Strict() }) {
                Color = held.ForAll(static row => row.Color.IsSome) ? held[0].Color : None,
            }] : [];

        string Named(Difference<MaterialDesign> row)
            => row.Place is [var only] ? (theirs.Step(only) || mine.Step(only)).Map(static step => step.Title).IfNone(only) : row.Place.Last.IfNone(section);
    }

    private static Option<Unicolour> Colored(MaterialDesign theirs, Difference<MaterialDesign> row)
        => from place in Optional(row as MaterialDifference).Map(static held => held.There)
           from property in theirs.Field(place).Bind(static field => Optional(field.Property as Property<MaterialDesign, Driven<Unicolour>>))
           from color in property.Read(theirs)
           select color.Value;

    internal Option<string> Worded(StudioState state)
        => Change.Rows is [var only] ? only.Values(RhinoQuantities.Of(state.Document)) switch {
            var (from, to) when from == to => "Set another way",
            var (from, to) => $"{from.IfNone("Not there")}  →  {to.IfNone("Not there")}",
        } : None;
}

internal readonly union Division(ViewLine, MaterialTarget);

internal sealed record Comparison(Subject Other) {
    private const double Level = 1e-3;

    public bool OtherLeads { get; init; }
    public Option<Division> Division { get; init; }

    internal Option<ViewLine> Split => Division.Bind(static held => held is ViewLine line ? Some(line) : None);
    internal Option<MaterialTarget> Beside => Division.Bind(static held => held is MaterialTarget wall ? Some(wall) : None);

    internal static Field<StudioState, bool> Flick { get; } = Row.Of(static (StudioState state) => state.Bench.Compared, static (Comparison held) => held.OtherLeads)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed('\\'))) with {
        Name = "Show the other",
        Shown = static state => state.Rival.IsSome && state.Beside.IsNone,
        Help = "Switch the wall between the two candidates in place. In a split view they change sides.",
    };

    // --- [SPLIT]

    private static readonly Property<StudioState, ViewLine> s_line
        = Row.Of<StudioState, ViewLine>("Line between the two", static state => state.Split, static (state, line) => state.With(bench => bench.Divided(Some<Division>(line)))).Member;

    private static readonly Seq<Row<StudioState>> s_lines = [
        Lined("Line across the view", static line => line.Through.X, static (line, share) => line with { Through = new Point2d(share, line.Through.Y) },
            Scale.Percent with { Detents = [new Detent(0.5, "Middle")] }, static line => double.Abs(double.Cos(line.Turn.Radians.ToDouble())) > Level),
        Lined("Line up the view", static line => line.Through.Y, static (line, share) => line with { Through = new Point2d(line.Through.X, share) },
            Scale.Percent with { Detents = [new Detent(0.5, "Middle")] }, static line => double.Abs(double.Sin(line.Turn.Radians.ToDouble())) > Level),
        Lined("Turn of the line", static line => line.Turn.Radians.ToDouble(), static (line, radians) => line with { Turn = UnitsNet.Angle.FromRadians(Quantities.Exact(radians)) },
            Scale.Angle.Above(-double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau), Detents = [new Detent(0d, "Upright"), new Detent(double.Pi / 2d, "Level")] }, static _ => true),
    ];

    private static Field<StudioState, double> Lined(string name, Func<ViewLine, double> read, Func<ViewLine, double, ViewLine> write, Scale scale, Func<ViewLine, bool> moves)
        => Row.Of<StudioState, double>(name, state => state.Split.Map(read), (state, value) => state.Split.Map(line => s_line.Written(state, write(line, value))).IfNone(state),
            _ => new Domain<double>.Measured(scale)) with { Shown = state => state.Split.Exists(moves) };

    internal static Widget Divider(WidgetState<StudioState> state, ViewportRef port)
        => (from line in state.Value.Split
            where line.Viewport == Some(port.Id) && !state.Value.Bench.Original && !state.Value.Realtime
            from rival in state.Value.Rival
            from camera in CameraView.Of(port.Viewport, state.Document).ToOption()
            select camera.Sheet.Divider(state, state.Of(s_line), state.Value.Bench.Compared.Exists(static held => held.OtherLeads)
                ? (state.Value.Title, rival.Title) : (rival.Title, state.Value.Title))).IfNone(Widget.Empty);

    private static IO<Unit> Halved(StudioState state)
        => IO.lift(() => Optional(state.Document.Views.ActiveView).Map(static view => view.ActiveViewport.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(RhinoView)))).OnMainThread
            .Bind(viewport => state.Bring(bench => bench.Divided(Some<Division>(ViewLine.Middle with { Viewport = viewport }))));

    // --- [TWO_WALLS]

    private static IO<Unit> Neighbored(StudioState state) {
        bool faces = state.Selected.Head.Exists(static row => row.Target.Face.IsSet);
        SurfaceTarget Wall(FaceHit hit) => new(hit.Object.Id, faces ? hit.Face : ComponentIndex.Unset);

        return Placement.Asked(state, "Pick the wall for the other candidate", hit => Placement.Takes(hit, faces) && !state.Targets.Exists(target => target == Wall(hit)), hit =>
            from first in state.Bench.SettingOut.Match(Some: static held => IO.pure(Some(held)), None: () => Placement.Existing(state))
            from both in first.Traverse(held => held.With(state.Document, state.Units, [Wall(hit)])).As()
            let wall = (MaterialTarget)new MaterialTarget.Surfaces(Wall(hit))
            from shown in state.Bring(bench => bench.Divided(Some<Division>(wall)) with { SettingOut = both.Bind(identity) })
            select unit);
    }

    // --- [DECIDING]

    private static Fin<IO<Unit>> Kept(StudioState state, Candidate candidate)
        => (state.Bench.SettingOut.IsSome, state.Reach.Target(state)) switch {
            (true, _) => Placement.Kept(state, candidate),
            (false, { IsSome: true }) => state.Target.Map(reach => state.Assign(candidate, Together(reach, state.Beside))),
            (false, _) when candidate == state.Held => state.Bring(static bench => bench.With(bench.Subject)),
            (false, _) => state.Take($"Keep {candidate.Title}", candidate.Subject),
        };

    private static MaterialTarget Together(MaterialTarget reach, Option<MaterialTarget> beside)
        => (reach, beside.Map(static wall => wall is MaterialTarget.Surfaces { Rows: var rows } ? rows : []).IfNone([])) switch {
            (MaterialTarget.Surfaces { Rows: var own } surfaces, { IsEmpty: false } more) => surfaces with { Rows = (own + more).Distinct().Strict() },
            (MaterialTarget.Surfaces or MaterialTarget.Pieces or MaterialTarget.ByLayer or MaterialTarget.Ground or MaterialTarget.Uses, _) => reach,
        };

    private static Fin<StudioState> Exchanged(StudioState state)
        => (state.Bench.Compared, state.Held.Subject).Apply((compared, mine) =>
                state.With(bench => bench.With(compared.Other) with { Compared = Some(compared with { Other = mine }) })).As()
            .ToFin(Fault.Of(RhinoReason.Missing, nameof(Other)));

    // --- [DIFFERENCES]

    private static Option<Fin<Seq<DesignChange>>> Between(StudioState state)
        => (state.Finish, state.Rival.Bind(static other => other.Finish)).Apply(static (mine, theirs) => DesignChange.Between(mine, theirs)).As();

    private static Seq<DesignChange> Differences(StudioState state) => Between(state).Bind(static read => read.ToOption()).IfNone([]);

    private static IO<Unit> Taken(StudioState state, DesignChange change)
        => StudioState.Source(state.Document).Write(new Commit<StudioState>($"{change.Name} from {state.Rival.Map(static other => other.Title).IfNone("the other")}",
            now => StudioState.Designed.Changed(now, design => change.Change.Over(design))));

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>([
            Row.Show<StudioState>("Candidates", static state => new View.Text(state.Rival.Match(
                Some: other => $"{LocalText.Isolated(state.Title)}, against {LocalText.Isolated(other.Title)}",
                None: static () => "Choose Compare with This on any tile in Find.")) { Role = TypeRole.Note }),
            Flick,
            Row.Run<StudioState>("Split the View", static state => Halved(state)) with {
                Shown = static state => state.Rival.IsSome && state.Split.IsNone && !state.Realtime,
                Help = "The material in hand on the left of a line, the other on the right. Raytraced views show the model as the file has it.",
            },
            .. s_lines,
            Row.Run<StudioState>("Put the Other on Another Wall", static state => Neighbored(state)) with {
                Shown = static state => state.Rival.IsSome && state.Beside.IsNone && !state.Selected.IsEmpty,
                Help = "The second wall takes the setting out of the first, so both bonds share their courses.",
            },
            Row.Change<StudioState>("Back to One View of One Wall", static state => state.With(static bench => bench.Divided(None))) with { Shown = static state => state.Split.IsSome || state.Beside.IsSome },
            Row.Change<StudioState>("Exchange", Exchanged) with {
                Shown = static state => state.Rival.IsSome,
                Help = "Edit the other candidate and compare it with this one.",
            },
        ]),
        new Group<StudioState>(
            Row.Show<StudioState>("Compared", static state => new View.Text(Between(state).Match(
                Some: static read => read.Match(Succ: static _ => "Both have the same settings.", Fail: static refusal => refusal.Message),
                None: static () => "Only a material with a design has settings to compare.")) { Role = TypeRole.Note }) with { Shown = static state => Differences(state).IsEmpty },
            Row.Each<StudioState, DesignChange>(nameof(Differences), static state => Some(Differences(state))).Styled(arrangement: new Arrangement.List()) with {
                Ordered = false,
                Removable = false,
                Shown = static state => !Differences(state).IsEmpty,
                Identity = Some<Func<DesignChange, Key>>(static held => held.Key),
                Face = static (state, held) => new Item<DesignChange>(held.Name) {
                    Section = held.Section,
                    Note = held.Worded(state),
                    Actions = [Row.Run<DesignChange>("Take It", change => Taken(state, change)) with { Help = "Give this value of the other candidate to the material in hand." }],
                }.Styled(picture: held.Color.Map<ItemPicture>(static color => new ItemPicture.Drawn(ColorPicker.Patch(color)))),
                Activated = Some<Func<StudioState, DesignChange, IO<Unit>>>(Taken),
            }) { Shown = static state => state.Rival.IsSome },
        new Group<StudioState>(
            Row.Run<StudioState>("Keep This", static state => Kept(state, state.Held)),
            Row.Run<StudioState>("Keep the Other", static state => state.Rival.ToFin(Fault.Of(RhinoReason.Missing, nameof(Other))).Bind(other => Kept(state, other)))) {
            Name = "Decide",
            Shown = static state => state.Rival.IsSome,
        },
    ];
}
