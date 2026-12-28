using MaterialStudio.Library;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Panels;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;

namespace MaterialStudio.Editing;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class StateEditor {
    internal const string Built = "As built";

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

    internal static string ApprovedOn(DateTimeOffset date)
        => LocalText.Write("Approved on {date}", ("date", TimeZoneInfo.ConvertTime(date, TimeProvider.System.LocalTimeZone).ToString("D", LocalText.Culture)));

    internal static Error Refusal(Error error)
        => error.FindFault(MaterialReason.Approved).Bind(static fault => fault.SubjectAs<MaterialRefusal>()).Bind(static refusal => refusal.Approved)
            .Map<Error>(date => Error.New(error.Code, ApprovedOn(date), error)).IfNone(error);

    internal static Option<DateTimeOffset> Approval(StudioState state)
        => state.Finish.Bind(static finish => finish.Design.States.Find(row => Some(row.Name) == finish.Design.State).Bind(static row => row.Approved));

    private static Item<T> Tile<T>(StudioState state, Option<string> name, Item<T> item) where T : notnull
        => item.Styled(picture: from finish in state.Finish
                                from design in name.Match<Fin<MaterialDesign>>(Some: finish.Design.In, None: () => finish.Design.Whole()).ToOption()
                                from picture in MaterialTile.Picture(state, new Candidate { Appearance = Some<MaterialAppearance>(finish with { Design = design }) })
                                select (ItemPicture)picture);

    private static Fin<StudioState> Changed(StudioState state, MaterialDesign design)
        => StudioState.Designed.Written(state, design).Map(next => (
            from entry in state.Stored
            from name in state.Finish.Bind(static finish => finish.Design.State)
            where !design.States.Exists(row => string.Equals(row.Name, name, StringComparison.Ordinal))
            select next.With((_, wall) => wall.States.Find(entry.Id).Exists(held => held == Some(name))
                ? wall with { States = design.State.IsSome ? wall.States.AddOrUpdate(entry.Id, design.State) : wall.States.Remove(entry.Id) }
                : wall, everywhere: true)).IfNone(next));

    private sealed record Choice(Guid Material, Seq<SurfaceTarget> Walls, Option<string> Name, bool Shared = false) {
        internal static Seq<Choice> Offered(StudioState state)
            => (from entry in state.Stored
                from finish in state.Finish
                where state.Worn.Exists(worn => worn.Id == entry.Id) && !state.Laid.IsEmpty
                let choice = new Choice(entry.Id, state.Targets, None)
                select choice.Cons(finish.Design.States.Map(row => choice with { Name = Some(row.Name) }))
                    .Add(choice with { Shared = true })).IfNone([]);

        internal StudioState Applied(StudioState state)
            => state.With((_, wall) => wall with { States = Shared ? wall.States.Remove(Material) : wall.States.AddOrUpdate(Material, Name) });
    }

    internal static Group<StudioState> States { get; } = new([
        StudioTools.Note("Approval", static state => Approval(state).Map(ApprovedOn)),
        .. MaterialEditor.States(Built, TimeProvider.System, ApprovedOn).Under(StudioState.Designed.Read, Changed).Rows
            .Rewritten<Field<StudioState, Option<string>>>(static field => field with { Face = (state, name) => Tile(state, name, field.Face(state, name)) }),
        Row.Change<StudioState>("Unlock", static state => StudioState.Designed.Changed(state, design =>
            design.State.Match(Some: name => design.Whole().Edit(MaterialEdit.Approve(name, None)).Bind(whole => whole.In(name)), None: () => Fin.Succ(design)))) with {
            Shown = static state => Approval(state).IsSome,
        },
        Row.Choose<StudioState, Choice>("This wall only", Choice.Offered, static (state, choice) => choice.Applied(state)) with {
            Face = static (state, choice) => choice.Shared ? new Item<Choice>("Follow the material") : Tile(state, choice.Name, new Item<Choice>(choice.Name.IfNone(Built))),
            Shown = static state => !Choice.Offered(state).IsEmpty,
            Help = "Keep a state on the selected walls as the shared material changes, or let them follow it again.",
        },
        Row.Choose<StudioState, Option<string>>("Compare with",
            static state => state.Finish.ToSeq().Bind(static finish => Option<string>.None.Cons(finish.Design.States.Map(static held => Some(held.Name))).Filter(held => held != finish.Design.State)),
            static (state, other) => from finish in state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish)))
                                     from design in other.Match<Fin<MaterialDesign>>(Some: finish.Design.In, None: () => finish.Design.Whole())
                                     from compared in Against(state, design, other.IfNone(Built))
                                     select compared) with {
            Face = static (state, held) => Tile(state, held, new Item<Option<string>>(held.IfNone(Built))),
            Shown = static state => state.Finish.Exists(static finish => !finish.Design.States.IsEmpty),
        },
    ]) {
        Name = nameof(States),
        Key = new Key.Named(nameof(States)),
        Folded = true,
        Shown = static state => state.Finish.IsSome,
    };
}
