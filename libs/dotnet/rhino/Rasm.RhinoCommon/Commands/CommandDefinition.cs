using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandDefinition(string EnglishName, CommandInput Input) {
    public Presentation Presentation { get; init; } = EnglishName;
    public Option<HistoryReplay> History { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<Command>> Shell { get; init; }
    public Option<CommandProperties> Properties => Input.Properties;

    public CommandItem<Macro>.Run Item => new(Presentation, Macro.Of(this));

    public Fin<Unit> Accepts(MacroStep.Assign step) => Properties.ToFin(Fault.Of(RhinoReason.Missing, step.Option)).Bind(properties => properties.Accepts(step));

    internal Fin<Command> Realized()
        => from named in Fault.Unless(Command.IsValidCommandName(EnglishName), RhinoReason.Invalid, EnglishName)
           from bound in Session.PlugIn
           let command = Shell.Map(static create => create()).IfNone(() => Input switch {
               CommandInput.Document => new DocumentCommand(this),
               CommandInput.Selection => new SelectionCommand(this),
               CommandInput.Transformation => new TransformationCommand(this),
           })
           from fitted in Fault.Unless(
               (Input, command) switch {
                   (CommandInput.Document, DocumentHost) or (CommandInput.Selection, SelectionHost) or (CommandInput.Transformation, TransformationHost) => true,
                   (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => false,
               },
               RhinoReason.Mismatched,
               (EnglishName, command.GetType()))
           select command;

    internal Unit Configured(Command command)
        => ignore((
            command.HistoryReplayOnObjectAttributeChange = History.Map(static history => history.ReplayOnAttributeChange).IfNone(command.HistoryReplayOnObjectAttributeChange),
            (Input, command) switch {
                (CommandInput.Selection { Rules: var rules }, SelCommand selecting) => rules.Applied(selecting),
                (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => unit,
            }));
}

public abstract record CommandProperties {
    public abstract Seq<string> Options { get; }

    public abstract Fin<Unit> Accepts(MacroStep.Assign step);

    public static CommandProperties Of<TState>(Option<TState> start, params Seq<Property<TState>> properties) where TState : notnull
        => new Declared<TState>(start, properties.Choose(Facet<TState>.Opened).Strict());
}

public closed record CommandInput {
    public Option<CommandProperties> Properties { get; init; }

    public static CommandInput Editing<TState>(RhinoInterface<TState> view) where TState : notnull
        => new Document(run => iff(
            run.Mode is RunMode.Scripted,
            view.Panel.Floated(run.Document, None).Bind(_ => Edited(run, view.Panel.Presentation.Text, Property.Derived<TState>(), view.State(run.Document))),
            view.Show(run.Document).Map(static _ => unit)).As()) {
            Properties = CommandProperties.Of(Option<TState>.None, Property.Derived<TState>()),
        };

    public static CommandInput Editing<TState>(
        string prompt, Seq<Handle<TState>> handles, Func<CommandRun, IO<StateSource<TState>>> source, Func<CommandRun, StateSource<TState>, Seq<Command<TState>>> commands) where TState : notnull
        => new Document(run => source(run).Bind(held => Edited(
            run, prompt, new Func<TState, Seq<Property<TState>>>(state => handles.Filter(handle => handle.Offered(state)).Map(static handle => handle.Value).Strict()), held, commands(run, held)))) {
            Properties = CommandProperties.Of(Option<TState>.None, handles.Map(static handle => handle.Value)),
        };

    private static IO<Unit> Edited<TState>(CommandRun run, string prompt, StageProperties<TState> properties, StateSource<TState> source, Seq<Command<TState>> commands = default) where TState : notnull {
        IO<TState> read = source.Read.Bind(static targets => IO.lift(targets.Head.ToFin(Fault.Of(RhinoReason.Missing, typeof(TState)))));
        return read.Bind(first => new Stages<TState, Unit>(first, _ =>
            Prompt.Of(prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), static _ => IO.pure<StageStep<TState, Unit>>(new StageStep<TState, Unit>.Done(unit))) with {
                Accepts = new() { Nothing = new NothingEntry<StageStep<TState, Unit>>(None, IO.pure<StageStep<TState, Unit>>(new StageStep<TState, Unit>.Done(unit))) },
            }) {
            Properties = properties,
            Commands = commands,
            Changed = (_, commit) => run.Commit(commit.Name, source.Write(commit)).Bind(_ => run.Tell(commit.Name)).Bind(_ => read).Map(static StageStep<TState, Unit> (next) => new StageStep<TState, Unit>.Next(next) { Undoable = false }),
        }.Ask(run.Document));
    }

    public sealed record Document(Func<CommandRun, IO<Unit>> Body) : CommandInput;

    public sealed record Selection(Func<RhinoObject, SelectionAnswer> Filter) : CommandInput {
        public SelectionRules Rules { get; init; } = new();
    }

    public sealed record Transformation(string Prompt, ObjectType Filter, Func<CommandRun, TransformObjectList, IO<(Transform Xform, bool Copy)>> Body) : CommandInput;
}

public sealed record SelectionRules {
    public Option<bool> TestLights { get; init; }
    public Option<bool> TestGrips { get; init; }
    public Option<bool> BeQuiet { get; init; }

    internal Unit Applied(SelCommand command)
        => ignore((command.TestLights, command.TestGrips, command.BeQuiet) = (TestLights.IfNone(command.TestLights), TestGrips.IfNone(command.TestGrips), BeQuiet.IfNone(command.BeQuiet)));
}

public closed record SelectionAnswer {
    public sealed record Whole : SelectionAnswer;

    public sealed record Subobjects(IterableNE<ComponentIndex> Indices) : SelectionAnswer;

    public sealed record Skipped : SelectionAnswer;
}

public sealed record CommandRun(RhinoDoc Document, RunMode Mode, Command Command) {
    public Preference<TState> Stored<TState>(Seq<Property<TState>> properties, TState fallback) where TState : notnull
        => Preference.Of(new PreferenceSource.Node(new SettingsNode(new SettingsRoot.CommandNode(Command))), properties, fallback);

    public IO<T> Commit<T>(string said, IO<T> edit)
        => from committed in Commits.Commit(Document, said, edit, Some<Redraw>(new Redraw.AllViews(Deferred: true)))
           from open in IO.lift(() => Document.UndoRecordingIsActive).OnMainThread
           from named in when(open, UndoRecords.Describe(Document, LocalText.Of(said).Local)).As()
           select committed.Value;

    public IO<Unit> Tell(string said) => IO.lift(() => RhinoApp.WriteLine(LocalText.Of(said).Local)).OnMainThread;
}

file sealed record Facet<TState>(string Word, Func<Option<TState>, ScriptValue, Fin<Unit>> Admits) where TState : notnull {
    public static Option<Facet<TState>> Opened(Property<TState> property) => property.Open(new Opener(property));

    private sealed record Opener(Property<TState> Property) : IShapeReader<Option<Facet<TState>>> {
        public Option<Facet<TState>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               where typed.Write.IsSome
               let word = ScriptValue.OptionName(typed)
               select new Facet<TState>(
                   word,
                   (start, value) => start.Map(typed.Domain).IfNone(() => StateShape.Of<T>() switch {
                       StateShape.Value { Dimension.IsSome: true } => new Domain<T>.Measured(Scale.Free),
                       StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe => new Domain<T>.Any(),
                   }) switch {
                       Domain<T>.Offered { Items: var items } => Fault.Unless(items.Exists(item => ScriptValue.Of(item) == value), RhinoReason.Invalid, (word, value)),
                       Domain<T>.Measured { Scale: var scale } => value switch {
                           ScriptValue.Number { Value: var number } => scale.Nearest(number).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit),
                           ScriptValue.Named or ScriptValue.Quoted or ScriptValue.Case => Fault.Of(RhinoReason.Invalid, (word, value)),
                       },
                       Domain<T>.Any or Domain<T>.Text or Domain<T>.File => unit,
                   });
    }
}

file sealed record Declared<TState>(Option<TState> Start, Seq<Facet<TState>> Facets) : CommandProperties where TState : notnull {
    public override Seq<string> Options => Facets.Map(static facet => facet.Word);

    public override Fin<Unit> Accepts(MacroStep.Assign step)
        => Facets.Filter(facet => string.Equals(facet.Word, step.Option, StringComparison.OrdinalIgnoreCase)) switch {
            [] => Fault.Of(RhinoReason.Missing, step.Option),
            [var only] => only.Admits(Start, step.Value),
            _ => Fault.Of(RhinoReason.Repeated, step.Option),
        };
}
