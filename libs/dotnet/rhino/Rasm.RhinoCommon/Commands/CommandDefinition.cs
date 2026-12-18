using System.Runtime.CompilerServices;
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
using Rhino.PlugIns;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandDefinition(string EnglishName, CommandInput Input) {
    public Presentation Presentation {
        get => field ?? new(EnglishName);
        init;
    }

    public Option<HistoryReplay> History { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<Command>> Shell { get; init; }
    public CommandItem<Macro>.Run Item => new(Presentation, Macro.Of(this));

    public Fin<Unit> Accepts(MacroStep.Assign step) => Input.Properties.ToFin(Fault.Of(RhinoReason.Missing, step.Option)).Bind(properties => properties.Accepts(step));

    internal IO<Unit> Register(PlugIn owner, int index)
        => from command in IO.lift(() =>
               from named in Fault.Unless(Command.IsValidCommandName(EnglishName), RhinoReason.Invalid, EnglishName)
               let made = Shell.Map(static create => create()).IfNone(() => Input switch {
                   CommandInput.Document => new DocumentCommand(this),
                   CommandInput.Selection => new SelectionCommand(this),
                   CommandInput.Transformation => new TransformationCommand(this),
               })
               from fitted in (Input, made) switch {
                   (CommandInput.Document, DocumentHost) or (CommandInput.Selection, SelectionHost) or (CommandInput.Transformation, TransformationHost)
                       => Fin.Succ(unit),
                   (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => Mismatch(made),
               }
               select made)
           from registered in IO.lift(() => Fault.Unless(RegisterCommand(owner, command), RhinoReason.Declined, EnglishName, index))
           from replay in IO.lift(() => History.Iter(history => command.HistoryReplayOnObjectAttributeChange = history.ReplayOnAttributeChange))
           from configured in IO.lift(() => (Input, command) switch {
               (CommandInput.Selection selection, SelCommand selecting) => selection.Configure(selecting),
               (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => unit,
           })
           select unit;

    internal Fault<RhinoReason> Mismatch(Command command) => Fault.Of(RhinoReason.Mismatched, (EnglishName, command.GetType()));

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = nameof(RegisterCommand))]
    private static extern bool RegisterCommand(PlugIn plugIn, Command command);
}

public sealed class CommandProperties {
    private readonly FrozenDictionary<string, ImmutableArray<Func<ScriptValue, Fin<Unit>>>> _byWord;

    private CommandProperties(Seq<(string Word, Func<ScriptValue, Fin<Unit>> Admits)> rows) {
        Options = rows.Map(static row => row.Word).Strict();
        _byWord = rows.GroupBy(static row => row.Word, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static entry => entry.Key, static entry => entry.Select(static row => row.Admits).ToImmutableArray(), StringComparer.OrdinalIgnoreCase);
    }

    public Seq<string> Options { get; }

    public Fin<Unit> Accepts(MacroStep.Assign step)
        => !_byWord.TryGetValue(step.Option, out ImmutableArray<Func<ScriptValue, Fin<Unit>>> admits)
            ? Fault.Of(RhinoReason.Missing, step.Option)
            : admits is [var admit] ? admit(step.Value) : Fault.Of(RhinoReason.Repeated, step.Option);

    public static CommandProperties Of<TState>(Option<TState> start, params Seq<Property<TState>> properties) where TState : notnull
        => new(properties.Choose(property => property.Open(new Reader<TState>(start, property))).Strict());

    private sealed record Reader<TState>(Option<TState> Start, Property<TState> Property)
        : IShapeReader<Option<(string Word, Func<ScriptValue, Fin<Unit>> Admits)>> where TState : notnull {
        public Option<(string Word, Func<ScriptValue, Fin<Unit>> Admits)> Read<T>() where T : notnull
            => from typed in Optional(Property as Property<TState, T>)
               where typed.Write.IsSome
               let word = ScriptValue.OptionName(typed)
               let domain = Start.Map(typed.Domain).IfNone(static () => StateShape.Of<T>() switch {
                   StateShape.Value { Notation.IsSome: true } => new Domain<T>.Measured(Scale.Free),
                   StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases
                       or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new Domain<T>.Any(),
               })
               select (word, Admission(domain, word));
    }

    private static Func<ScriptValue, Fin<Unit>> Admission<T>(Domain<T> domain, string word) where T : notnull
        => domain switch {
            Domain<T>.Offered { Items: var items } => Offered(items, word),
            Domain<T>.Measured { Scale: var scale } => value => value switch {
                ScriptValue.Number { Value: var number } => scale.Nearest(number).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit),
                ScriptValue.Named or ScriptValue.Quoted or ScriptValue.Case => Fault.Of(RhinoReason.Invalid, (word, value)),
            },
            Domain<T>.Any or Domain<T>.Text or Domain<T>.File => static _ => unit,
        };

    private static Func<ScriptValue, Fin<Unit>> Offered<T>(Seq<T> items, string word) where T : notnull {
        HashSet<ScriptValue> choices = toHashSet(items.Map(ScriptValue.Of));
        return value => Fault.Unless(choices.Contains(value), RhinoReason.Invalid, (word, value));
    }
}

public closed record CommandInput {
    public Option<CommandProperties> Properties { get; init; }

    public static CommandInput Editing<TState>(RhinoInterface<TState> view) where TState : notnull {
        Seq<Property<TState>> properties = Property.Derived<TState>();
        HostView.Panel panel = view.Panel;
        return new Document(run => run.Mode switch {
            RunMode.Scripted => panel.Floated(run.Document, None)
                >> IO.lift(() => view.State(run.Document)).Bind(source => Edited(run, panel.Presentation.Text, _ => properties, source)),
            RunMode.Interactive => view.Show(run.Document, expand: true).Map(unit),
        }) { Properties = CommandProperties.Of(Option<TState>.None, properties) };
    }

    public static CommandInput Editing<TState>(
        string prompt, Seq<Handle<TState>> handles, Func<CommandRun, IO<StateSource<TState>>> source,
            Func<CommandRun, StateSource<TState>, Seq<Command<TState>>> commands) where TState : notnull
        => new Document(run => source(run).Bind(held => Edited(
            run, prompt, state => handles.Filter(handle => handle.Offered(state)).Map(static handle => handle.Value).Strict(), held, commands(run, held)))) {
            Properties = CommandProperties.Of(Option<TState>.None, handles.Map(static handle => handle.Value)),
        };

    private static IO<Unit> Edited<TState>(CommandRun run, string prompt, Func<TState, Seq<Property<TState>>> properties,
        StateSource<TState> source, Seq<Command<TState>> commands = default) where TState : notnull {
        IO<StageStep<TState, Unit>> done = IO.pure<StageStep<TState, Unit>>(new StageStep<TState, Unit>.Done(unit));
        IO<TState> read = source.Read.Bind(static targets => IO.lift(Conversions.Required(targets.Head, subject: typeof(TState))));
        IO<StageStep<TState, Unit>> resume = read.Map(static StageStep<TState, Unit> (next) => new StageStep<TState, Unit>.Next(next) { Undoable = false });
        return read.Bind(first => new Stages<TState, Unit>(first, _ =>
            Prompt.Of(prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => done) with {
                Accepts = new() { Nothing = new NothingEntry<StageStep<TState, Unit>>(None, done) },
            }) {
            PropertiesAt = Some(properties),
            Commands = commands,
            Changed = (_, commit) => run.Commit(commit.Name, source.Write(commit)) >> CommandRun.Tell(commit.Name) >> resume,
            Executed = _ => resume,
        }.Ask(run.Document));
    }

    public sealed record Document(Func<CommandRun, IO<Unit>> Body) : CommandInput;

    public sealed record Selection(Func<RhinoObject, SelectionAnswer> Filter) : CommandInput {
        public Option<bool> TestLights { get; init; }
        public Option<bool> TestGrips { get; init; }
        public Option<bool> BeQuiet { get; init; }

        internal Unit Configure(SelCommand command) {
            TestLights.Iter(value => command.TestLights = value);
            TestGrips.Iter(value => command.TestGrips = value);
            return BeQuiet.Iter(value => command.BeQuiet = value);
        }
    }

    public sealed record Transformation(string Prompt, ObjectType Filter, Func<CommandRun, TransformObjectList, IO<(Transform Xform, bool Copy)>> Body) : CommandInput {
        public bool AutoHistory { get; init; } = true;
    }
}

public closed record SelectionAnswer {
    public sealed record Whole : SelectionAnswer;

    public sealed record Subobjects(IterableNE<ComponentIndex> Indices) : SelectionAnswer;

    public sealed record Skipped : SelectionAnswer;
}

public sealed record CommandRun(RhinoDoc Document, RunMode Mode, Command Command) {
    public Preference<TState> Stored<TState>(Seq<Property<TState>> properties, TState fallback) where TState : notnull
        => Preference.Of(new SettingsNode(new SettingsRoot.CommandNode(Command)), properties, fallback);

    public IO<T> Commit<T>(string said, IO<T> edit)
        => (from name in IO.lift(() => LocalText.Of(said).Local)
            from committed in Commits.Commit(Document, name, edit, Some<Redraw>(new Redraw.AllViews(Deferred: true)))
            from named in when(Document.UndoRecordingIsActive, UndoRecords.Describe(Document, name)).As()
            select committed.Value).OnMainThread;

    public static IO<Unit> Tell(string said) => IO.lift(() => RhinoApp.WriteLine(LocalText.Of(said).Local)).OnMainThread;
}
