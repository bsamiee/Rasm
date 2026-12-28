using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Styling;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StateEditor {
    private const string Built = "As built";

    // --- [STATES]

    internal static Field<MaterialDesign, Option<string>> Shown { get; } = MaterialEditor.State with {
        Shown = static design => !design.States.IsEmpty,
        Face = static (design, state) => new Item<Option<string>>(state.IfNone(Built)) { Note = Approved(design, state) ? Some(nameof(Approved)) : None },
        Help = "Edits go to the state shown here. A change to the material as built reaches every state that did not set that value itself.",
    };

    private static readonly Field<MaterialDesign, string> s_named = Row.Of<MaterialDesign, string>("New state from this", static _ => Some(""), Added,
        static _ => new Domain<string>.Text(new TextRules { Placeholder = "After 30 years" })) with {
        Help = "Type a name to keep the material as it is now beside the others. Naming one that exists shows it.",
    };

    private static readonly Field<MaterialDesign, bool> s_approved = Row.Of<MaterialDesign, bool>(nameof(Approved),
        static design => design.State.Map(state => Approved(design, Some(state))),
        static (design, approved) => InState(design, state => MaterialEdit.Approve(state, approved))) with {
        Shown = static design => design.State.IsSome,
        Help = "Protects this state. An edit to it is refused until you turn this off.",
    };

    private static readonly Field<MaterialDesign, string> s_renamed = Row.Of<MaterialDesign, string>("Name of this state", static design => design.State,
        static (design, name) => name.Trim() switch {
            "" => design,
            var wanted when Some(wanted) == design.State => design,
            var wanted => from state in design.State.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialDesign.State)))
                          from renamed in design.Whole().Edit(MaterialEdit.Rename(Variant(state), wanted))
                          from shown in renamed.In(wanted)
                          select shown,
        }) with {
        Shown = static design => design.State.IsSome,
    };

    private static readonly Command<MaterialDesign>.Change s_removed = Row.Change<MaterialDesign>("Remove This State",
        static design => design.State.Match(Some: state => design.Whole().Edit(MaterialEdit.Remove(Variant(state))), None: () => design)) with {
        Shown = static design => design.State.Exists(state => !Approved(design, Some(state))),
    };

    private static string Variant(string state) => $"variants.{state}";

    private static bool Approved(MaterialDesign design, Option<string> state) => design.States.Exists(held => held.Approved && Some(held.Name) == state);

    private static Fin<MaterialDesign> InState(MaterialDesign design, Func<string, MaterialEdit> edit)
        => from state in design.State.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialDesign.State)))
           from whole in design.Whole().Edit(edit(state))
           from shown in whole.In(state)
           select shown;

    private static Fin<MaterialDesign> Added(MaterialDesign design, string name)
        => name.Trim() switch {
            "" => design,
            var known when design.States.Exists(state => string.Equals(state.Name, known, StringComparison.Ordinal)) => design.In(known),
            var wanted => from made in design.Whole().Edit(MaterialEdit.Approve(wanted, approved: false))
                          from shown in made.In(wanted)
                          from own in design.Whole().Differences(design)
                          from copied in own.Over(shown)
                          select copied,
        };

    // --- [OWN_VALUES]

    private static readonly Items<MaterialDesign, Difference<MaterialDesign>> s_own = Row.Each<MaterialDesign, Difference<MaterialDesign>>("Only in this state",
        static design => design.State.Map(_ => Own(design)),
        static (design, kept) => design.Edit([.. Own(design).Filter(row => !kept.Exists(held => held.Key == row.Key)).Choose(static row => Place(row.Key)).Map(MaterialEdit.Remove)])) with {
        Ordered = false,
        Identity = Some<Func<Difference<MaterialDesign>, Key>>(static row => row.Key),
        Face = static (_, row) => new Item<Difference<MaterialDesign>>(row.Place.Last.IfNone("")) { Section = string.Join(" · ", row.Place.Init) },
        Shown = static design => !Own(design).IsEmpty,
        Help = "Values this state sets for itself. Remove one, and it follows the material as built again.",
    };

    private static Seq<Difference<MaterialDesign>> Own(MaterialDesign design)
        => design.State.IsNone ? [] : design.Whole().Differences(design).Map(static all => all.Rows).IfFail([]);

    private static Option<string> Place(Key key) => key switch {
        Key.Path { Segments: [Key.Named { Name: var step }, Key.Named { Name: var path }] } => Some($"{step}.{path}"),
        Key.Named { Name: var step } => Some(step),
        _ => None,
    };

    // --- [LIBRARY]

    private static readonly Func<MaterialDesign, Option<(MaterialDesign Today, int Count)>> s_moved = memo<MaterialDesign, Option<(MaterialDesign Today, int Count)>>(static design =>
        from today in design.Edit(MaterialEdit.Update()).ToOption()
        from all in design.Differences(today).ToOption()
        where !all.Rows.IsEmpty
        select (today, all.Rows.Count));

    private static Option<(MaterialDesign Today, int Count)> Moved(StudioState state) => state.Finish.Bind(static finish => s_moved(finish.Design));

    private static Option<DesignMaterial> Kept(StudioState state)
        => state.Stored.Bind(entry => Contents.Live<DesignMaterial>(state.Document, entry.Id)).Filter(static material => material.IsFromAnotherVersion);

    internal static Group<StudioState> Library { get; } = new(
        new Group<StudioState>(
            Row.Show<StudioState>("Changed", static state => new View.Text(Moved(state).Map(static moved => moved.Count switch {
                1 => "The library changed one value here.",
                var count => string.Create(LocalText.Culture, $"The library changed {count:N0} values here."),
            }).IfNone("")) { Role = TypeRole.Note }),
            Row.Change<StudioState>("See Them", static state => Moved(state).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialDesign))).Bind(moved => Against(state, moved.Today, "with the library’s values"))) with {
                Help = "Compare the material as it is with the same one on today’s presets.",
            },
            Row.Change<StudioState>("Take Them", static state => StudioState.Designed.Changed(state, static design => design.Edit(MaterialEdit.Update()))) with {
                Help = "Values you set yourself stay.",
            },
            Row.Change<StudioState>("Leave Them", static state => StudioState.Designed.Changed(state, static design => design.Edit(MaterialEdit.Keep()))) with {
                Help = "The material stays as it is, until the library changes again.",
            }) {
            Name = "Values", Shown = static state => Moved(state).IsSome,
        },
        new Group<StudioState>(
            Row.Show<StudioState>("Kept", static _ => new View.Text("Another version of the library formed the maps of this material. They stay as they are.") { Role = TypeRole.Note }),
            Row.Run<StudioState>("Form Again", static state => Kept(state).Map(static material => material.Renew).ToFin(Fault.Of(RhinoReason.Missing, nameof(DesignMaterial)))) with {
                Help = "Form the material with the version you have now, on every wall that wears it. The look can change a little, and undo does not bring the old maps back.",
            }) {
            Name = "Maps", Shown = static state => Kept(state).IsSome,
        }) {
        Name = nameof(Library),
        Shown = static state => Moved(state).IsSome || Kept(state).IsSome,
    };

    // --- [CONTROLS]

    private static Fin<StudioState> Against(StudioState state, MaterialDesign design, string name)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(finish => state with {
            Bench = state.Bench.Comparing(new Subject.Draft(Guid.Empty, finish with { Design = design }, Some($"{state.Title}, {name}")), leads: true),
        });

    private static readonly Command<StudioState>.Choose<Option<string>> s_against = Row.Choose<StudioState, Option<string>>("Compare with",
        static state => state.Finish.ToSeq().Bind(static finish => Option<string>.None.Cons(finish.Design.States.Map(static held => Some(held.Name))).Filter(held => held != finish.Design.State)),
        static (state, other) => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                                 from design in other.Match<Fin<MaterialDesign>>(Some: finish.Design.In, None: () => finish.Design.Whole())
                                 from compared in Against(state, design, other.IfNone(Built))
                                 select compared) with {
        Face = static (_, held) => new Item<Option<string>>(held.IfNone(Built)),
        Shown = static state => state.Finish.Exists(static finish => !finish.Design.States.IsEmpty),
    };

    internal static Group<StudioState> States { get; } = new([
        .. new Group<MaterialDesign>(Shown, s_named, s_renamed, s_approved, s_own, s_removed).Under(StudioState.Designed).Rows, s_against,
    ]) {
        Name = nameof(States),
        Folded = true,
        Shown = static state => state.Finish.IsSome,
    };
}
