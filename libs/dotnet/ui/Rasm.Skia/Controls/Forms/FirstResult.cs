using System.Globalization;
using Rasm.Editing.Fields;

namespace Rasm.Skia.Controls.Forms;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record FirstResult<TState>(Form<TState> Form, Search Filter, CultureInfo Culture) : FieldReader<TState, Option<IO<Unit>>> where TState : notnull {
    private sealed record Chosen(FirstResult<TState> Result) : CommandReader<TState, Option<IO<Unit>>> {
        public override Option<IO<Unit>> Read(Command<TState>.Change change) => None;

        public override Option<IO<Unit>> Read(Command<TState>.Run effect) => None;

        public override Option<IO<Unit>> Read<T>(Command<TState>.Choose<T> offer)
            => Form<TState>.Choices(offer, Result.Form.State, Result.Filter, Result.Culture).ToOption().Bind(static choices => choices.Head.Map(static choice => choice.Action.Run));
    }

    internal Option<IO<Unit>> Of(Seq<Row<TState>> rows)
        => rows.Filter(Form.Shown).Choose(row => {
            FirstResult<TState> inner = this with { Filter = Filter.Unanswered(row, Culture) };
            return row switch {
                Group<TState> group => inner.Of(group.Rows),
                Field<TState> field => field.Read(inner) || field.Folded.Filter(Form.Shown).Bind(more => inner.Of(more.Rows)),
                Command<TState> command => command.Read(new Chosen(inner)),
                Display<TState> => Option<IO<Unit>>.None,
            };
        }).Head;

    public override Option<IO<Unit>> Read<T>(Field<TState, T> field) => None;

    public override Option<IO<Unit>> Read<T>(Items<TState, T> items)
        => from activate in items.Activated
           from target in Form.State.Targets.Head
           from values in items.Member.In(Form.State).Value
           let held = values.Filter(item => items.Holds(target, item))
           from found in toSeq(held.Choose(item => items.Matched.Bind(matched => matched(target, item)).Map(match => (Item: item, Score: (float)match.Score)))
                   .OrderByDescending(static row => row.Score)).Head.Map(static row => row.Item)
               || held.Find(item => Filter.Matches(items.Face(target, item).In(Culture), Culture))
           select activate(target, found);
}
