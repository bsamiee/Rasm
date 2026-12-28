using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DesignChange(string Section, string Name, Differences<MaterialDesign> Change) {
    private static readonly Func<(MaterialDesign Mine, MaterialDesign Theirs), Fin<Seq<DesignChange>>> s_between
        = memo<(MaterialDesign Mine, MaterialDesign Theirs), Fin<Seq<DesignChange>>>(static pair => pair.Mine.Differences(pair.Theirs).Map(all =>
            toSeq(all.Rows.GroupBy(Sectioned)).Bind(part => Listed(pair.Mine, pair.Theirs, part.Key, all with { Rows = toSeq(part).Strict() })).Strict()));

    public Option<Unicolour> Color { get; init; }

    internal Key Key => Key.Composed(Change.Rows.Map(static row => row.Key));

    internal static Fin<Seq<DesignChange>> Between(MaterialFinish mine, MaterialFinish theirs) => s_between((mine.Design, theirs.Design));

    private static string Sectioned(Difference<MaterialDesign> row) => row.Place.Count > 1 ? string.Join(" · ", row.Place.Init) : "Steps";

    private static Seq<DesignChange> Listed(MaterialDesign mine, MaterialDesign theirs, string section, Differences<MaterialDesign> part) {
        Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> rows = part.Rows.Map(row => (Row: row, Color: Colored(theirs, row))).Strict();
        Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> colors = rows.Filter(static row => row.Color.IsSome).Strict();
        return Together(colors, "colors") + (colors.Count < rows.Count ? Together(rows, "settings") : [])
            + rows.Map(row => new DesignChange(section, Named(row.Row), part with { Rows = [row.Row] }) { Color = row.Color });

        Seq<DesignChange> Together(Seq<(Difference<MaterialDesign> Row, Option<Unicolour> Color)> held, string kind)
            => held.Count > 1 ? [new DesignChange(section, string.Create(LocalText.Culture, $"All {held.Count} {kind}"), part with { Rows = held.Map(static row => row.Row).Strict() }) {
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

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Comparison {
    private const double Level = 1e-3;

    private static Fin<StudioState> Exchanged(StudioState state)
        => state.Bench.Rival.ToFin(Fault.Of(RhinoReason.Missing, nameof(Workbench.Rival)))
            .Map(rival => state with {
                Bench = state.Bench.With(rival) with { Rival = Some(state.Bench.Subject), ShowsRival = state.Bench.ShowsRival, Beside = state.Bench.Beside, Split = state.Bench.Split },
            });

    internal static Field<StudioState, bool> Flick { get; } = Row.Of(static (StudioState state) => state.Bench.ShowsRival)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Tab) { Modifiers = KeyModifiers.None })) with {
        Name = "Show the other",
        Shown = static state => state.Rival.IsSome && state.Bench.Beside.IsNone,
        Help = "Switch the wall between the two candidates in place. In a split view they change sides.",
    };

    // --- [SPLIT]

    private static readonly Property<StudioState, ViewLine> s_line = Row.Of<StudioState, ViewLine>("Line between the two", static state => state.Bench.Split,
        static (state, line) => state with { Bench = state.Bench with { Split = Some(line) } }).Member;

    private static readonly Field<StudioState, double> s_across = Lined("Line across the view", static line => line.Through.X, static (line, share) => line with { Through = new Point2d(share, line.Through.Y) },
        Scale.Percent with { Landmarks = [new Landmark(0.5, "Middle")] }, static line => double.Abs(double.Cos(line.Turn.Radians.ToDouble())) > Level);

    private static readonly Field<StudioState, double> s_up = Lined("Line up the view", static line => line.Through.Y, static (line, share) => line with { Through = new Point2d(line.Through.X, share) },
        Scale.Percent with { Landmarks = [new Landmark(0.5, "Middle")] }, static line => double.Abs(double.Sin(line.Turn.Radians.ToDouble())) > Level);

    private static readonly Field<StudioState, double> s_turn = Lined("Turn of the line", static line => line.Turn.Radians.ToDouble(),
        static (line, radians) => line with { Turn = UnitsNet.Angle.FromRadians(Quantities.Exact(radians)) },
        Scale.Angle.Above(-double.Pi) with { Curve = new ScaleCurve.Periodic(double.Tau), Landmarks = [new Landmark(0d, "Upright"), new Landmark(double.Pi / 2d, "Level")] }, static _ => true);

    private static Field<StudioState, double> Lined(string name, Func<ViewLine, double> read, Func<ViewLine, double, ViewLine> write, Scale scale, Func<ViewLine, bool> moves)
        => Row.Of<StudioState, double>(name, state => state.Bench.Split.Map(read), (state, value) => state.Bench.Split.Map(line => s_line.Written(state, write(line, value))).IfNone(state),
            _ => new Domain<double>.Measured(scale)) with { Shown = state => state.Rival.IsSome && state.Bench.Split.Exists(moves) };

    internal static Widget Divided(WidgetState<StudioState> state, ViewportRef port)
        => (from line in state.Value.Bench.Split
            where line.Viewport == Some(port.Id) && !state.Value.Bench.Original && !state.Value.Realtime
            from rival in state.Value.Rival
            from camera in CameraSource.Viewed(state.Document, port.Viewport).ToOption()
            select camera.Sheet.Divider(state, state.Of(s_line), state.Value.Bench.ShowsRival ? (state.Value.Title, rival.Title) : (rival.Title, state.Value.Title))).IfNone(Widget.Empty);

    private static IO<Unit> Halved(StudioState state)
        => IO.lift(() => Optional(state.Document.Views.ActiveView).Map(static view => view.ActiveViewport.Id).ToFin(Fault.Of(RhinoReason.Missing, nameof(RhinoView)))).OnMainThread
            .Bind(viewport => state.Bring(bench => bench with { Split = Some(ViewLine.Middle with { Viewport = viewport }), Beside = None }));

    // --- [ROWS]

    private static readonly Items<StudioState, DesignChange> s_differences = Row.Each<StudioState, DesignChange>("Differences", static state => Some(Differences(state)))
        .Styled(arrangement: new Arrangement.List()) with {
        Ordered = false,
        Removable = false,
        Shown = static state => !Differences(state).IsEmpty,
        Identity = Some<Func<DesignChange, Key>>(static held => held.Key),
        Face = static (state, held) => new Item<DesignChange>(held.Name) {
            Section = held.Section,
            Note = held.Worded(state),
            Actions = [Row.Run<DesignChange>("Take It", change => Taken(state, change)) with { Help = "Give this value of the other candidate to the material in hand." }],
        }.Styled(picture: held.Color.Map<ItemPicture>(static color => new ItemPicture.Drawn(Swatch(color)))),
        Activated = Some<Func<StudioState, DesignChange, IO<Unit>>>(Taken),
    };

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Show<StudioState>("Candidates", static state => new View.Text(state.Rival.Match(
                Some: other => $"{state.Title}, against {other.Title}",
                None: static () => "Choose Compare with This on any tile in Find.")) { Role = TypeRole.Note }),
            Flick,
            Row.Run<StudioState>("Split the View", Halved) with {
                Shown = static state => state.Rival.IsSome && state.Bench.Split.IsNone && !state.Realtime,
                Help = "The material in hand on the left of a line, the other on the right. Raytraced views show the model as the file has it.",
            },
            s_across, s_up, s_turn,
            Row.Run<StudioState>("Back to a Whole View", static state => state.Bring(static bench => bench with { Split = None })) with {
                Shown = static state => state.Bench.Split.IsSome && state.Rival.IsSome,
            },
            Row.Run<StudioState>("Put the Other on Another Wall", Neighbored) with {
                Shown = static state => state.Rival.IsSome && state.Bench.Beside.IsNone && !state.Selected.IsEmpty,
                Help = "The second wall takes the setting out of the first, so both bonds share their courses.",
            },
            Row.Run<StudioState>("Back to One Wall", static state => state.Bring(static bench => bench with { Beside = None })) with {
                Shown = static state => state.Bench.Beside.IsSome,
            },
            Row.Change<StudioState>("Exchange", Exchanged) with {
                Shown = static state => state.Rival.IsSome,
                Help = "Edit the other candidate and compare it with this one.",
            }),
        new Group<StudioState>(
            Row.Show<StudioState>("Compared", static state => new View.Text(Between(state).Match(
                Some: static read => read.Match(Succ: static _ => "Both have the same settings.", Fail: static refusal => refusal.Message),
                None: static () => "Only a material with a design has settings to compare.")) { Role = TypeRole.Note }) with { Shown = static state => Differences(state).IsEmpty },
            s_differences) { Shown = static state => state.Rival.IsSome },
        new Group<StudioState>(
            Row.Run<StudioState>("Keep This", static state => Kept(state, state.Held, state.Bench.Subject)),
            Row.Run<StudioState>("Keep the Other", static state => state.Bench.Rival.Bind(subject => state.Rival.Map(other => (Subject: subject, Other: other)))
                .ToFin(Fault.Of(RhinoReason.Missing, nameof(Workbench.Rival))).Bind(rival => Kept(state, rival.Other, rival.Subject)))) {
            Name = "Decide",
            Shown = static state => state.Rival.IsSome,
        },
    ];

    // --- [DECIDING]

    private static Fin<IO<Unit>> Kept(StudioState state, Candidate candidate, Subject subject)
        => (state.Bench.SettingOut.IsSome, state.Reach.Target(state).Map(reach => Together(reach, state.Bench.Beside))) switch {
            (true, _) => Placement.Kept(state, candidate),
            (false, { IsSome: true } walls) => walls.Map(target => state.Assign(candidate, target)).ToFin(Fault.Of(RhinoReason.Missing, nameof(SurfaceTarget))),
            (false, _) => state.Bring(bench => bench.With(subject)),
        };

    private static MaterialTarget Together(MaterialTarget reach, Option<MaterialTarget> beside)
        => (reach, beside.Map(static wall => wall is MaterialTarget.Surfaces { Rows: var rows } ? rows : []).IfNone([])) switch {
            (MaterialTarget.Surfaces { Rows: var own } surfaces, { IsEmpty: false } more) => surfaces with { Rows = (own + more).Distinct().Strict() },
            _ => reach,
        };

    // --- [DIFFERENCES]

    private static Option<Fin<Seq<DesignChange>>> Between(StudioState state)
        => from mine in state.Finish
           from theirs in state.Rival.Bind(static other => other.Appearance).Bind(static held => Optional(held as MaterialFinish))
           select DesignChange.Between(mine, theirs);

    private static Seq<DesignChange> Differences(StudioState state) => Between(state).Bind(static read => read.ToOption()).IfNone([]);

    private static IO<Unit> Taken(StudioState state, DesignChange change)
        => StudioState.Source(state.Document).Write(new Commit<StudioState>($"{change.Name} from {state.Rival.Map(static other => other.Title).IfNone("the other")}",
            now => StudioState.Designed.Changed(now, design => change.Change.Over(design))));

    private static View Swatch(Unicolour color) => new View.Layers {
        Width = Sizing.Fill, Height = Sizing.Fill,
        Style = ElementStyle.Styled(StudioTheme.Swatch, new ViewStyle { Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(color))) }),
        Accessibility = new() { Label = color.Hex },
    };

    // --- [TWO_WALLS]

    private static IO<Unit> Neighbored(StudioState state) {
        bool faces = state.Selected.Head.Exists(static row => row.Target.Face.IsSet);
        SurfaceTarget Wall(FaceHit hit) => new(hit.Object.Id, faces ? hit.Face : ComponentIndex.Unset);

        bool Free(FaceHit hit) => SurfaceTarget.Accepts(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber
            && (!faces || (hit.Piece.Within.IsEmpty && SurfaceTarget.IsFace(hit.Face))) && !state.Selected.Exists(row => row.Target == Wall(hit));

        return (from turn in MainLoop.Turn
                from picked in Prompt.Of("Pick the wall for the other candidate", new PointRequest().OnFaces(Free)).Ask(state.Document)
                from hit in IO.lift(() => picked.Face.Filter(Free).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                let wall = Wall(hit)
                from first in state.Bench.SettingOut.Match(Some: static held => IO.pure(Some(held)), None: () => Placement.Existing(state))
                from both in first.Traverse(held => held.With(state.Document, state.Units, [wall])).As()
                from shown in state.Bring(bench => bench with { Beside = Some<MaterialTarget>(new MaterialTarget.Surfaces(wall)), Split = None, SettingOut = both.Bind(identity) })
                select unit).OnMainThread;
    }
}
