using System.Globalization;
using System.Text.Json.Nodes;
using MaterialStudio.Interface;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Materials;
using Rasm.Materials.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rhino.DocObjects;
using UnitsNet.Units;
using Wacton.Unicolour;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Difference(string Section, string Name, Seq<(string Place, JsonNode Value)> Edits) {
    private const string Driven = "driven by a field";
    private static readonly Func<(MaterialDesign Mine, MaterialDesign Theirs), Seq<Difference>> s_between
        = memo<(MaterialDesign Mine, MaterialDesign Theirs), Seq<Difference>>(static pair => Read(pair.Mine, pair.Theirs));

    public Option<MaterialParameter> Parameter { get; init; }
    public (Option<Arr<double>> Mine, Option<Arr<double>> Theirs) Lanes { get; init; }

    internal Key Key => new Key.Named(Edits.Map(static edit => edit.Place).Head.IfNone(Name)).Under(new Key.Named(Name));

    internal Option<Unicolour> Color => Parameter.Filter(static parameter => parameter.Color).Bind(_ => Lanes.Theirs).Map(MaterialParameter.ReadColor);

    internal static Seq<Difference> Between(MaterialFinish mine, MaterialFinish theirs) => s_between((mine.Design, theirs.Design));

    internal Fin<MaterialDesign> Taken(MaterialDesign design) => Edits.FoldM(design, static (held, edit) => held.Edit(edit.Place, edit.Value)).As();

    // --- [READING]

    private static Seq<Difference> Read(MaterialDesign mine, MaterialDesign theirs) {
        (JsonNode? here, JsonNode? there) = (JsonNode.Parse(mine.To()), JsonNode.Parse(theirs.To()));
        return Shared(mine, theirs).Bind(pair => {
            FrozenDictionary<string, MaterialParameter> others = pair.Theirs.Stage.Parameters.ToFrozenDictionary(static parameter => parameter.Path, StringComparer.Ordinal);
            string section = pair.Mine.Name.IfNone(() => MaterialForm.Titled(pair.Mine.Stage.Name));
            Seq<Difference> single = toSeq(pair.Mine.Stage.Parameters).Filter(parameter => parameter.Path.StartsWith(pair.Here, StringComparison.Ordinal))
                .Choose(parameter => Optional(others.GetValueOrDefault($"{pair.There}{parameter.Path[pair.Here.Length..]}")).Bind(other => Compared(pair.Mine, parameter, pair.Theirs, other, section))).Strict();
            return Gathered(pair.Mine, single, section) + single;
        }).Strict();

        Option<Difference> Compared(MaterialStep own, MaterialParameter parameter, MaterialStep other, MaterialParameter source, string section) {
            (string place, string from) = ($"{own.Place}.{parameter.Path}", $"{other.Place}.{source.Path}");
            (Option<Arr<double>> Mine, Option<Arr<double>> Theirs) lanes = (own.Lanes(parameter), other.Lanes(source));
            Option<JsonNode> value = lanes.Theirs.Bind(held => parameter.Encode(held).ToOption()) || Stated(there, from);
            bool same = lanes.Mine.IsSome || lanes.Theirs.IsSome ? lanes.Mine == lanes.Theirs : JsonNode.DeepEquals(Stated(here, place).ToNullable(), Stated(there, from).ToNullable());
            return value.Filter(_ => !same).Map(held => new Difference(section, MaterialForm.Titled(parameter.Path.Replace('.', '_')), [(place, held)]) { Parameter = parameter, Lanes = lanes });
        }
    }

    private static Seq<(MaterialStep Mine, string Here, MaterialStep Theirs, string There)> Shared(MaterialDesign mine, MaterialDesign theirs)
        => mine.Steps.Bind(step => Alike(theirs, step.Stage, mine.Steps.TakeWhile(prior => prior != step).Count(prior => prior.Stage == step.Stage)).Match(
            Some: other => Seq((Mine: step, Here: "", Theirs: other, There: "")),
            None: () => toSeq(step.Stage.Parts).Fold(Seq<(MaterialStep Mine, string Here, MaterialStep Theirs, string There)>(), (held, part) =>
                held.Exists(outer => part.Path.StartsWith(outer.Here, StringComparison.Ordinal)) ? held : held + Holding(theirs, part.Part)
                    .Map(found => (Mine: step, Here: $"{part.Path}.", found.Theirs, There: $"{found.Path}.")).ToSeq())));

    private static Option<MaterialStep> Alike(MaterialDesign design, MaterialStage stage, int index) => design.Steps.Filter(step => step.Stage == stage).At(index);

    private static Option<(MaterialStep Theirs, string Path)> Holding(MaterialDesign design, string part)
        => design.Steps.Choose(step => toSeq(step.Stage.Parts).Find(member => string.Equals(member.Part, part, StringComparison.Ordinal)).Map(member => (Theirs: step, member.Path))).Head;

    private static Seq<Difference> Gathered(MaterialStep step, Seq<Difference> single, string section)
        => toSeq(step.Stage.Parts).Filter(static part => !part.Path.Contains('.')).Choose(part =>
            Some(single.Filter(held => held.Color.IsSome && held.Edits.Exists(edit => edit.Place.StartsWith($"{step.Place}.{part.Path}.", StringComparison.Ordinal))).Strict())
                .Filter(static colors => colors.Count > 1)
                .Map(colors => new Difference(section, $"{MaterialForm.Titled(part.Path)} colors, all {colors.Count.ToString(CultureInfo.CurrentCulture)}", colors.Bind(static held => held.Edits).Strict()) {
                    Parameter = colors.Head.Bind(static held => held.Parameter), Lanes = colors[0].Lanes,
                })).Strict();

    private static Option<JsonNode> Stated(JsonNode? root, string place)
        => toSeq(place.Split(['.', '[', ']'], StringSplitOptions.RemoveEmptyEntries)).Fold(Optional(root), static (found, key) => found.Bind(node => node switch {
            JsonObject fields => Optional(fields[key]),
            JsonArray rows => parseInt(key).Filter(index => index < rows.Count).Bind(index => Optional(rows[index])),
            _ => None,
        }));

    // --- [WORDS]

    internal string Worded(StudioState state) => Edits.Count > 1 ? "" : $"{Said(state, Lanes.Mine)}  →  {Said(state, Lanes.Theirs)}";

    private string Said(StudioState state, Option<Arr<double>> lanes)
        => (from held in lanes
            from parameter in Parameter
            select (parameter, held) switch {
                ( { Color: true }, _) => MaterialParameter.ReadColor(held).Hex,
                ( { Cases.IsEmpty: false }, [var only]) => parameter.Choice(only).Map(MaterialForm.Titled).IfNone(""),
                _ => string.Join(" × ", held.Map(value => Measured(state, parameter.Unit, value))),
            }).IfNone(Driven);

    private static string Measured(StudioState state, parameter_unit unit, double value) => unit switch {
        parameter_unit.meter => state.Units.Format(UnitsNet.Length.FromMeters(Rasm.RhinoCommon.Documents.Units.Quantities.Exact(value))),
        parameter_unit.radian => string.Create(CultureInfo.CurrentCulture, $"{double.RadiansToDegrees(value):0.#}°"),
        _ => value.ToString("0.###", CultureInfo.CurrentCulture),
    };
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class Comparison {
    private static Fin<StudioState> Exchanged(StudioState state)
        => state.Bench.Rival.ToFin(Fault.Of(RhinoReason.Missing, nameof(Workbench.Rival)))
            .Map(rival => state with {
                Bench = state.Bench.With(rival) with { Rival = Some(state.Bench.Subject), ShowsRival = state.Bench.ShowsRival, Beside = state.Bench.Beside },
            });

    internal static Field<StudioState, bool> Flick { get; } = Row.Of(static (StudioState state) => state.Bench.ShowsRival)
        .Styled(keys: Some<Shortcut>(new Shortcut.Pressed(ConsoleKey.Tab) { Modifiers = KeyModifiers.None })) with {
        Name = "Show the other",
        Shown = static state => state.Rival.IsSome && state.Bench.Beside.IsNone,
        Help = "Switch the wall between the two candidates in place.",
    };

    private static readonly Items<StudioState, Difference> s_differences = Row.Each<StudioState, Difference>("Differences", static state => Some(Differences(state)))
        .Styled(arrangement: new Arrangement.List()) with {
        Ordered = false,
        Removable = false,
        Shown = static state => !Differences(state).IsEmpty,
        Identity = Some<Func<Difference, Key>>(static held => held.Key),
        Face = static (state, held) => new Item<Difference>(held.Name) {
            Section = held.Section,
            Note = Conversions.Present(held.Worded(state)),
            Actions = [Row.Run<Difference>("Take It", difference => Taken(state, difference)) with { Help = "Give this value of the other candidate to the material in hand." }],
        }.Styled(picture: held.Color.Map<ItemPicture>(static color => new ItemPicture.Drawn(Swatch(color)))),
        Activated = Some<Func<StudioState, Difference, IO<Unit>>>(Taken),
    };

    internal static Seq<Group<StudioState>> Groups { get; } = [
        new Group<StudioState>(
            Row.Show<StudioState>("Candidates", static state => new View.Text(state.Rival.Match(
                Some: other => $"{state.Title}, against {other.Title}",
                None: static () => "Choose Compare with This on any tile in Find.")) { Role = TypeRole.Note }),
            Flick,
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
        new Group<StudioState>(s_differences) { Shown = static state => state.Rival.IsSome },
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

    private static Seq<Difference> Differences(StudioState state)
        => (from mine in state.Finish
            from theirs in state.Rival.Bind(static other => other.Appearance).Bind(static held => Optional(held as MaterialFinish))
            select Difference.Between(mine, theirs)).IfNone([]);

    private static IO<Unit> Taken(StudioState state, Difference difference)
        => StudioState.Source(state.Document).Write(new Commit<StudioState>($"{difference.Name} from {state.Rival.Map(static other => other.Title).IfNone("the other")}",
            now => now.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                .Bind(finish => difference.Taken(finish.Design).Map(design => now.With(finish with { Design = design })))));

    private static View Swatch(Unicolour color) => new View.Layers {
        BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Fill),
        Style = ElementStyle.Styled(StudioTheme.Swatch, new ViewStyle { Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(color))) }),
        Spoken = Accessible.Derived with { Label = color.Hex },
    };

    // --- [TWO_WALLS]

    private static IO<Unit> Neighbored(StudioState state) {
        bool faces = state.Selected.Head.Exists(static row => row.Target.Face.IsSet);
        SurfaceTarget Wall(FaceHit hit) => new(hit.Object.Id, faces ? hit.Face : ComponentIndex.Unset);

        bool Free(FaceHit hit) => SurfaceTarget.Accepts(hit.Object) && hit.Object.Document?.RuntimeSerialNumber == state.Document.RuntimeSerialNumber
            && (!faces || (hit.Piece.Within.IsEmpty && SurfaceTarget.IsFace(hit.Face))) && !state.Selected.Exists(row => row.Target == Wall(hit));

        return (from turn in MainLoop.Turn
                from picked in Prompt.Of("Pick the wall for the other candidate", new PointRequest().OnFaces(Free), IO.pure).Ask(state.Document)
                from hit in IO.lift(() => picked.Face.Filter(Free).ToFin(Fault.Of(RhinoReason.Missing, nameof(FaceHit))))
                let wall = Wall(hit)
                from first in state.Bench.SettingOut.Match(Some: static held => IO.pure(Some(held)), None: () => Placement.Existing(state))
                from both in first.Traverse(held => held.With(state.Document, state.Units, [wall])).As()
                from shown in state.Bring(bench => bench with { Beside = Some<MaterialTarget>(new MaterialTarget.Surfaces(wall)), SettingOut = both.Bind(identity) })
                select unit).OnMainThread;
    }
}
