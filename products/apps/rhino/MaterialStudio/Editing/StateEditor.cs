using Rasm.Editing.Fields;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.Render.Content;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StateEditor {
    private const string Built = "As built";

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
            StudioTools.Note("Changed", static state => Moved(state).Map(static moved
                => LocalText.Write("{count, plural, one {The library changed one value here.} other {The library changed {count, number} values here.}}", ("count", moved.Count)))),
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
            StudioTools.Note("Kept", static state => Kept(state).Map(static _ => "Another version of the library formed the maps of this material. They stay as they are.")),
            Row.Run<StudioState>("Form Again", static state => Kept(state).Map(static material => material.Renew).ToFin(Fault.Of(RhinoReason.Missing, nameof(DesignMaterial)))) with {
                Help = "Form the material with the version you have now, on every wall that wears it. The look can change a little, and undo does not bring the old maps back.",
            }) {
            Name = "Maps", Shown = static state => Kept(state).IsSome,
        }) {
        Name = nameof(Library),
        Shown = static state => Moved(state).IsSome || Kept(state).IsSome,
    };

    // --- [STATES]

    private static Fin<StudioState> Against(StudioState state, MaterialDesign design, string name)
        => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(finish => state.With(bench =>
            bench.Comparing(new Subject.Draft(Guid.Empty, finish with { Design = design }, Some($"{state.Title}, {name}")), leads: true)));

    private static string ApprovedOn(DateTimeOffset date)
        => LocalText.Write("Approved on {date}", ("date", TimeZoneInfo.ConvertTime(date, TimeProvider.System.LocalTimeZone).ToString("D", LocalText.Culture)));

    internal static Error Refusal(Error error)
        => error.FindFault(MaterialReason.Approved).Bind(static fault => fault.SubjectAs<MaterialRefusal>()).Bind(static refusal => refusal.Approved)
            .Map<Error>(date => Error.New(error.Code, ApprovedOn(date), error)).IfNone(error);

    internal static Group<StudioState> States { get; } = new([
        .. MaterialEditor.States(Built, TimeProvider.System, ApprovedOn).Under(StudioState.Designed).Rows,
        Row.Choose<StudioState, Option<string>>("Compare with",
            static state => state.Finish.ToSeq().Bind(static finish => Option<string>.None.Cons(finish.Design.States.Map(static held => Some(held.Name))).Filter(held => held != finish.Design.State)),
            static (state, other) => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                                     from design in other.Match<Fin<MaterialDesign>>(Some: finish.Design.In, None: () => finish.Design.Whole())
                                     from compared in Against(state, design, other.IfNone(Built))
                                     select compared) with {
            Face = static (_, held) => new Item<Option<string>>(held.IfNone(Built)),
            Shown = static state => state.Finish.Exists(static finish => !finish.Design.States.IsEmpty),
        },
    ]) {
        Name = nameof(States),
        Folded = true,
        Shown = static state => state.Finish.IsSome,
    };
}
