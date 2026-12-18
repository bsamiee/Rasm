using System.Collections.Generic;
using System.IO;
using System.Reflection;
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
using Rhino.Runtime;
using Rhino.UI;
using UUIDNext;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record HelpRequest(int LocaleId, bool EmbeddedBrowser, bool SearchLocalHelp);

public sealed record OptionCollision(string Word, Seq<Key> Properties);

public closed record OptionGrammar {
    public Fin<Unit> Admits(string word, ScriptValue value)
        => value.Text.Bind(_ => this switch {
            Any => Fin.Succ(unit),
            Optional { Inner: var inner } => value is ScriptValue.Named { Value: var text }
                && string.Equals(text, ((ScriptValue.Named)ScriptValue.Absent).Value, StringComparison.OrdinalIgnoreCase)
                ? Fin.Succ(unit)
                : inner.Admits(word, value),
            QuotedText { Rules: var rules } => value switch {
                ScriptValue.Quoted { Value: var text } => rules.Length.Match(
                    Some: limit => Fault.Unless(text.Length <= limit, RhinoReason.OutOfRange, (word, text.Length, limit)),
                    None: static () => Fin.Succ(unit)),
                ScriptValue.Named or ScriptValue.Number or ScriptValue.Case => Fault.Of(RhinoReason.Invalid, (word, value)),
            },
            FilePath { Rules: var rules } => value switch {
                ScriptValue.Quoted { Value: var path } => rules.Choice == FileChoice.Folder || rules.Kinds.IsEmpty
                    ? Fin.Succ(unit)
                    : Path.GetExtension(path).TrimStart('.') switch {
                        { Length: > 0 } ext when rules.Kinds.Bind(static kind => kind.Extensions)
                            .Exists(allowed => string.Equals(allowed.TrimStart('.'), ext, StringComparison.OrdinalIgnoreCase)) => Fin.Succ(unit),
                        _ => Fault.Of(RhinoReason.Invalid, (word, path)),
                    },
                ScriptValue.Named or ScriptValue.Number or ScriptValue.Case => Fault.Of(RhinoReason.Invalid, (word, value)),
            },
            Choice { Values: var choices } => Fault.Unless(choices.Exists(choice => Matches(choice, value)), RhinoReason.Invalid, (word, value)),
            Quantity { Scale: var scale, Integral: var integral, Fits: var fits } => value switch {
                ScriptValue.Number { Value: var number } =>
                    from finite in Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, (word, number))
                    from bounded in scale.Nearest(number).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit)
                    from whole in Fault.Unless(!integral || double.IsInteger(number), RhinoReason.Invalid, (word, number))
                    from converted in fits(number)
                    select unit,
                ScriptValue.Named or ScriptValue.Quoted or ScriptValue.Case => Fault.Of(RhinoReason.Invalid, (word, value)),
            },
        });

    private static bool Matches(ScriptValue offered, ScriptValue given)
        => (offered, given) switch {
            (ScriptValue.Named { Value: var left }, ScriptValue.Named { Value: var right }) => string.Equals(left, right, StringComparison.OrdinalIgnoreCase),
            (ScriptValue.Case { Type: var left }, ScriptValue.Case { Type: var right }) => left == right,
            (ScriptValue.Case { Type: var left }, ScriptValue.Named { Value: var right }) => string.Equals(left.Name, right, StringComparison.OrdinalIgnoreCase),
            (ScriptValue.Named { Value: var left }, ScriptValue.Case { Type: var right }) => string.Equals(left, right.Name, StringComparison.OrdinalIgnoreCase),
            (ScriptValue.Number { Value: var left }, ScriptValue.Number { Value: var right }) => left.Equals(right),
            (ScriptValue.Quoted { Value: var left }, ScriptValue.Quoted { Value: var right }) => string.Equals(left, right, StringComparison.Ordinal),
            _ => false,
        };

    public sealed record Any : OptionGrammar;

    public sealed record Optional(OptionGrammar Inner) : OptionGrammar;

    public sealed record QuotedText(TextRules Rules) : OptionGrammar;

    public sealed record FilePath(FileRules Rules) : OptionGrammar;

    public sealed record Choice(Seq<ScriptValue> Values) : OptionGrammar;

    public sealed record Quantity(Scale Scale, bool Integral, Func<double, Fin<Unit>> Fits) : OptionGrammar;
}

public sealed record CommandOption(Key Property, string Label, LocalizeStringPair Word, OptionGrammar Grammar);

public sealed record CommandDefinition(string EnglishName, CommandInput Input) {
    public Presentation Presentation {
        get => field ?? new(EnglishName);
        init;
    }

    public Option<Guid> Id { get; init; }
    public Option<HistoryReplay> History { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<HelpRequest, Option<string>>> HelpUrl { get; init; }
    public Option<Func<Command>> Shell { get; init; }
    public CommandItem<Macro>.Run Item => new(Presentation, Macro.Of(this));

    public Fin<Unit> Validate()
        => from named in HostUtils.RunningInRhino
               ? Fault.Unless(Command.IsValidCommandName(EnglishName), RhinoReason.Invalid, EnglishName)
               : ScriptValue.Token(EnglishName).Map(static _ => unit)
           from identified in Id.Traverse(id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id))).As()
           from configured in Input.Validate(EnglishName)
           select unit;

    public Fin<Guid> ResolveId(Guid owner)
        => Id.Match(
            Some: id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id)).Map(_ => id),
            None: () => Fault.Unless(owner != Guid.Empty, RhinoReason.Invalid, (EnglishName, owner))
                .Map(_ => Uuid.NewNameBased(owner, EnglishName)));

    public Fin<Unit> Accepts(MacroStep.Assign step)
        => Input.Properties.ToFin(Fault.Of(RhinoReason.Missing, step.Option)).Bind(properties => properties.Accepts(step));

    public Fin<Unit> Accepts(MacroStep step)
        => step switch {
            MacroStep.Assign assign => Accepts(assign),
            MacroStep.Literal literal => literal.Value.Text.Map(static _ => unit),
            MacroStep.Pause or MacroStep.Enter => Fin.Succ(unit),
        };

    public IO<InvocationOutcome> Invoke(RhinoDoc doc, params Seq<MacroStep> steps) => Macro.Of(this, steps).Invoke(doc);

    public IO<Result> Execute(RhinoDoc doc, bool scripted = false) => CommandInvocation.Execute(doc, EnglishName, scripted);

    internal IO<Unit> Register(PlugIn owner, int index)
        => (from command in IO.lift(() =>
                from valid in Validate()
                let made = Shell.Map(static create => create()).IfNone(() => Input switch {
                    CommandInput.Document => new DocumentCommand(this),
                    CommandInput.Selection => new SelectionCommand(this),
                    CommandInput.Transformation => new TransformationCommand(this),
                })
                from host in (Input, made) switch {
                    (CommandInput.Document, DocumentHost document) => Fin.Succ(document.Body),
                    (CommandInput.Selection, SelectionHost selection) => Fin.Succ(selection.Body),
                    (CommandInput.Transformation, TransformationHost transformation) => Fin.Succ(transformation.Body),
                    (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => Mismatch(made),
                }
                let style = made.GetType().GetCustomAttribute<CommandStyleAttribute>(inherit: true)?.Styles ?? Style.None
                from allowed in Fault.Unless(!style.HasFlag(Style.System), RhinoReason.Unsupported, (EnglishName, style))
                let bound = host.Bind(owner)
                let id = made.Id
                from identified in Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id))
                let installed = Conversions.Rows(owner.GetCommands())
                from unique in Fault.Unless(
                    !installed.Exists(existing => existing.Id == id || string.Equals(existing.EnglishName, EnglishName, StringComparison.OrdinalIgnoreCase)),
                    RhinoReason.Taken, (EnglishName, id))
                let registeredId = Command.LookupCommandId(EnglishName, searchForEnglishName: true)
                from free in Fault.Unless(registeredId == Guid.Empty || registeredId == id, RhinoReason.Taken, (EnglishName, registeredId))
                select made)
            from registered in IO.lift(() => Fault.Unless(HostRegistration.Register(owner, command), RhinoReason.Declined, EnglishName, index))
            from tracked in when(command is SelectionHost, IO.lift(SelectionFrames.EnsureAttached)).As()
            from replay in IO.lift(() => History.Iter(history => command.HistoryReplayOnObjectAttributeChange = history.ReplayOnAttributeChange))
            from configured in IO.lift(() => (Input, command) switch {
                (CommandInput.Selection selection, SelCommand selecting) => selection.Configure(selecting),
                (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => unit,
            })
            select unit).OnMainThread;

    internal Fault<RhinoReason> Mismatch(Command command) => Fault.Of(RhinoReason.Mismatched, (EnglishName, command.GetType()));
}

public sealed class CommandProperties {
    private readonly FrozenDictionary<string, ImmutableArray<CommandOption>> _byWord;
    private readonly FrozenDictionary<Key, CommandOption> _byKey;
    private readonly Seq<Error> _defects;

    private CommandProperties(Seq<Fin<CommandOption>> rows) {
        Entries = rows.Choose(static row => row.ToOption()).Strict();
        Options = Entries.Map(static entry => entry.Word.English).Strict();
        _byWord = Entries.GroupBy(static entry => entry.Word.English, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static group => group.Key, static group => group.ToImmutableArray(), StringComparer.OrdinalIgnoreCase);
        _byKey = Entries.AsEnumerable().DistinctBy(static entry => entry.Property)
            .ToFrozenDictionary(static entry => entry.Property, static entry => entry);
        Seq<OptionCollision> englishCollisions = toSeq(_byWord.Values)
            .Filter(static group => group.Length > 1)
            .Map(static group => new OptionCollision(group[0].Word.English, toSeq(group).Map(static entry => entry.Property).Strict()))
            .Strict();
        Seq<OptionCollision> localCollisions = toSeq(Entries.GroupBy(static entry => entry.Word.Local, StringComparer.OrdinalIgnoreCase))
            .Filter(static group => group.Count() > 1 && !englishCollisions.Exists(existing => string.Equals(existing.Word, group.Key, StringComparison.OrdinalIgnoreCase)))
            .Map(static group => new OptionCollision(group.Key, toSeq(group).Map(static entry => entry.Property).Strict()))
            .Strict();
        Collisions = englishCollisions + localCollisions;
        Seq<Error> conversionErrors = rows.Choose(static row => row.Match(Succ: static _ => Option<Error>.None, Fail: Some)).Strict();
        Seq<Error> duplicateKeys = toSeq(Entries.CountBy(static entry => entry.Property))
            .Filter(static counted => counted.Value > 1)
            .Map<Error>(static counted => Fault.Of(RhinoReason.Repeated, counted.Key))
            .Strict();
        Seq<Error> collisionErrors = Collisions.Map<Error>(static collision => Fault.Of(RhinoReason.Repeated, collision)).Strict();
        _defects = conversionErrors + duplicateKeys + collisionErrors;
    }

    public Seq<string> Options { get; }

    public Seq<CommandOption> Entries { get; }

    public Seq<OptionCollision> Collisions { get; }

    public Fin<Unit> Validate() => _defects.IsEmpty ? unit : Error.Many(_defects);

    public Option<CommandOption> Find(Key property) => _byKey.TryGetValue(property, out CommandOption? option) ? Some(option) : None;

    public Fin<CommandOption> Resolve(string word)
        => !_byWord.TryGetValue(word, out ImmutableArray<CommandOption> matches)
            ? Fault.Of(RhinoReason.Missing, word)
            : matches is [var single] ? single : Fault.Of(RhinoReason.Repeated, word);

    public Fin<Unit> Accepts(MacroStep.Assign step)
        => Resolve(step.Option).Bind(option => option.Grammar.Admits(step.Option, step.Value));

    public Fin<Unit> Accepts(MacroStep step)
        => step switch {
            MacroStep.Assign assign => Accepts(assign),
            MacroStep.Literal literal => literal.Value.Text.Map(static _ => unit),
            MacroStep.Pause or MacroStep.Enter => Fin.Succ(unit),
        };

    public static CommandProperties Of<TState>(Option<TState> start, params Seq<Property<TState>> properties) where TState : notnull
        => new(properties.Choose(property => property.Open(new Reader<TState>(start, property))).Strict());

    private sealed record Reader<TState>(Option<TState> Start, Property<TState> Property)
        : IShapeReader<Option<Fin<CommandOption>>> where TState : notnull {
        public Option<Fin<CommandOption>> Read<T>() where T : notnull
            => from typed in Optional(Property as Property<TState, T>)
               where typed.Write.IsSome
               let domain = Start.Map(typed.Domain).IfNone(static () => StateShape.Of<T>() switch {
                   StateShape.Value { Notation.IsSome: true } => new Domain<T>.Measured(Scale.Free),
                   StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases
                       or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe => new Domain<T>.Any(),
               })
               select ScriptValue.OptionWord(typed).Map(word => new CommandOption(typed.Key, typed.Name, word, GrammarOf(domain, Start.Bind(typed.Read))));
    }

    private static OptionGrammar GrammarOf<T>(Domain<T> domain, Option<T> current) where T : notnull
        => domain switch {
            Domain<T>.Offered { Items: var items } => new OptionGrammar.Choice(items.Map(ScriptValue.Of).Strict()),
            Domain<T>.Measured { Scale: var scale } => QuantityOf(scale, current),
            Domain<T>.Text { Rules: var rules } => new OptionGrammar.QuotedText(rules),
            Domain<T>.File { Rules: var rules } => new OptionGrammar.FilePath(rules),
            Domain<T>.Any => StateShape.Of<T>() switch {
                StateShape.Value { Type: var type } when type == typeof(bool) => new OptionGrammar.Choice([ScriptValue.Off, ScriptValue.On]),
                StateShape.Value { Type: var type } when type == typeof(string) => new OptionGrammar.QuotedText(new TextRules()),
                StateShape.Value { Notation.IsSome: true } => QuantityOf(Scale.Free, current),
                StateShape.Choice { Items: var items } => new OptionGrammar.Choice(items.Map(static ScriptValue (item) => new ScriptValue.Named(item.Identifier)).Strict()),
                StateShape.Cases { Variants: var variants } => new OptionGrammar.Choice(variants.Map(static ScriptValue (variant) => new ScriptValue.Case(variant.Shape.Type)).Strict()),
                StateShape.Maybe { Inner: var inner } => inner.Read(new MaybeGrammar()),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping => new OptionGrammar.Any(),
            },
        };

    private static OptionGrammar.Quantity QuantityOf<T>(Scale scale, Option<T> current) where T : notnull
        => new(
            scale,
            !typeof(T).IsEnum && Type.GetTypeCode(typeof(T)) is >= TypeCode.SByte and <= TypeCode.UInt64,
            number => Domain.Numbered(current, number).Match(
                Some: static made => made.Map(static _ => unit),
                None: static () => Fin.Succ(unit)));

    private sealed record MaybeGrammar : IShapeReader<OptionGrammar> {
        public OptionGrammar Read<TInner>() where TInner : notnull
            => new OptionGrammar.Optional(GrammarOf<TInner>(new Domain<TInner>.Any(), None));
    }
}

public closed record CommandInput {
    public Option<CommandProperties> Properties { get; init; }

    internal Fin<Unit> Validate(string commandName)
        => from properties in Properties.Traverse(static held => held.Validate()).As()
           from own in this switch {
               Document or Selection => Fin.Succ(unit),
               Transformation { Prompt: var prompt } => Fault.Unless(!string.IsNullOrWhiteSpace(prompt), RhinoReason.Invalid, (commandName, nameof(Transformation.Prompt))),
           }
           select unit;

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
        return read.Bind(first => IO.lift(() => AdmittedOptions(first, properties(first), commands)) >> new Stages<TState, Unit>(first, _ =>
            Prompt.Of(prompt, new ValueRequest<Unit>(new Domain<Unit>.Any()), _ => done) with {
                Accepts = new() { Nothing = new NothingEntry<StageStep<TState, Unit>>(None, done) },
            }) {
            PropertiesAt = Some(properties),
            Commands = commands,
            Changed = (_, commit) => run.Commit(commit.Name, source.Write(commit)) >> CommandRun.Tell(commit.Name) >> resume,
            Executed = _ => resume,
        }.Ask(run.Document));
    }

    private static Fin<Unit> AdmittedOptions<TState>(TState state, Seq<Property<TState>> properties, Seq<Command<TState>> commands) where TState : notnull {
        CommandProperties admitted = CommandProperties.Of(Some(state), properties);
        return from valid in admitted.Validate()
               from commandWords in commands.Choose(static command => command.Name)
                   .Traverse(static name => ScriptValue.Word(name, HostUtils.RunningInRhino ? Some(LocalText.Option(name).Local) : None)).As()
               from unique in Conversions.Unique(admitted.Options + commandWords.Map(static pair => pair.English), identity, StringComparer.OrdinalIgnoreCase)
               select unit;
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
        public bool ResetGripsOnCopy { get; init; }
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
