using System.Reflection;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Interfaces;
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
    public Fin<Unit> Admits(string word, ScriptValue value) => value.Text.Bind(_ => Matches(word, value));

    internal Fin<Unit> Matches(string word, ScriptValue value)
        => (this, value) switch {
            (Any, _) => unit,
            (Optional, ScriptValue.Named { Value: var text }) when StringComparer.OrdinalIgnoreCase.Equals(text, ScriptValue.Absent.Value) => unit,
            (Optional { Inner: var inner }, _) => inner.Matches(word, value),
            (QuotedText { Rules.Length: var length }, ScriptValue.Quoted { Value: var text }) => length.Match<Fin<Unit>>(
                Some: limit => Fault.Unless(text.Length <= limit, RhinoReason.OutOfRange, (word, text.Length, limit)),
                None: static () => unit),
            (FilePath { Rules: var rules }, ScriptValue.Quoted { Value: var path }) => Fault.Unless(
                rules.Choice == FileChoice.Folder || rules.Kinds.IsEmpty || (Path.GetExtension(path).TrimStart('.') is { Length: > 0 } ext
                    && rules.Kinds.Bind(static kind => kind.Extensions).Exists(allowed => StringComparer.OrdinalIgnoreCase.Equals(allowed.TrimStart('.'), ext))),
                RhinoReason.Invalid, (word, path)),
            (Choice { Values: var choices }, _) => Fault.Unless(choices.Exists(choice => (choice, value) switch {
                (ScriptValue.Named left, ScriptValue.Named right) => StringComparer.OrdinalIgnoreCase.Equals(left.Value, right.Value),
                (ScriptValue.Case left, ScriptValue.Named right) => StringComparer.OrdinalIgnoreCase.Equals(left.Type.Name, right.Value),
                (ScriptValue.Named left, ScriptValue.Case right) => StringComparer.OrdinalIgnoreCase.Equals(left.Value, right.Type.Name),
                _ => choice == value,
            }), RhinoReason.Invalid, (word, value)),
            (Quantity quantity, ScriptValue.Number { Value: var number }) =>
                from bounded in quantity.Scale.Nearest(number).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit)
                from whole in Fault.Unless(!quantity.Integral || double.IsInteger(number), RhinoReason.Invalid, (word, number))
                from converted in quantity.Fits(number)
                select unit,
            _ => Fault.Of(RhinoReason.Invalid, (word, value)),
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
    public CommandPresentation Presentation {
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
           from properties in Input.Properties.Traverse(static held => held.Validate()).As()
           from configured in Input switch {
               CommandInput.Document or CommandInput.Selection => unit,
               CommandInput.Transformation { Prompt: var prompt } => Fault.Unless(
                   !string.IsNullOrWhiteSpace(prompt), RhinoReason.Invalid, (EnglishName, nameof(CommandInput.Transformation.Prompt))),
           }
           select unit;

    public Fin<Guid> ResolveId(Guid owner)
        => Id.Match(
            Some: id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id)).Map(_ => id),
            None: () => Fault.Unless(owner != Guid.Empty, RhinoReason.Invalid, (EnglishName, owner))
                .Map(_ => Uuid.NewNameBased(owner, EnglishName)));

    public Fin<Unit> Accepts(MacroStep step) => step.AcceptedBy(Input.Properties).Map(static _ => unit);

    public IO<InvocationOutcome> Invoke(RhinoDoc doc, params Seq<MacroStep> steps) => Macro.Of(this, steps).Invoke(doc);

    public IO<Result> Execute(RhinoDoc doc, bool scripted = false) => CommandInvocation.Execute(doc, EnglishName, scripted);

    internal static IO<Unit> Register(HostSession session, PlugIn owner, Seq<CommandDefinition> definitions)
        => unless(definitions.IsEmpty, (
            from planned in IO.lift(() => definitions.Traverse(definition => definition.Validate()
                .Bind(_ => definition.ResolveId(owner.Id)).Map(id => (Definition: definition, Id: id))).As())
            from unique in IO.lift((Conversions.Unique(planned, static row => row.Id),
                Conversions.Unique(planned, static row => row.Definition.EnglishName, StringComparer.OrdinalIgnoreCase)).Apply(static (_, _) => unit).As())
            let installed = Conversions.Rows(owner.GetCommands())
            let ids = installed.Select(static command => command.Id).ToFrozenSet()
            let names = installed.Select(static command => command.EnglishName).ToFrozenSet(StringComparer.OrdinalIgnoreCase)
            from free in IO.lift(Calls.Each(planned, (row, index) => {
                string name = row.Definition.EnglishName;
                Guid registered = Command.LookupCommandId(name, searchForEnglishName: true);
                Option<string> existing = Conversions.Present(Command.LookupCommandName(row.Id, englishName: true));
                return Fault.Unless(!ids.Contains(row.Id) && !names.Contains(name) && (registered == Guid.Empty || registered == row.Id)
                    && existing.ForAll(held => StringComparer.OrdinalIgnoreCase.Equals(held, name)), RhinoReason.Taken, (name, row.Id, registered, existing), index);
            }))
            from commands in Calls.Each(planned.Map(row => IO.lift(() => row.Definition.Create(row.Id, session))))
            from tracking in ActiveCommands.Track(commands)
            from registered in Calls.Each(commands.Map((command, index) => IO.lift(() => planned[index].Definition.Install(owner, command, index))))
            select unit).OnMainThread).As();

    private Fin<Command> Create(Guid id, HostSession owner) {
        Command command = Shell.Map(static create => create()).IfNone(() => Input switch {
            CommandInput.Document => new DocumentCommand(this),
            CommandInput.Selection => new SelectionCommand(this),
            CommandInput.Transformation => new TransformationCommand(this),
        });
        Style style = command.GetType().GetCustomAttribute<CommandStyleAttribute>(inherit: true)?.Styles ?? Style.None;
        return from allowed in Fault.Unless(!style.HasFlag(Style.System), RhinoReason.Unsupported, (EnglishName, style))
               from body in (Input, command) switch {
                   (CommandInput.Document, DocumentHost document) => Fin.Succ(document.Body),
                   (CommandInput.Selection, SelectionHost selection) => selection.Body,
                   (CommandInput.Transformation, TransformationHost transformation) => transformation.Body,
                   (CommandInput.Document or CommandInput.Selection or CommandInput.Transformation, _) => Mismatch(command),
               }
               from bound in body.Bind(owner, this, id, command)
               select command;
    }

    private Fin<Unit> Install(PlugIn owner, Command command, int index)
        => Fault.Unless(owner.RegisterCommand(command), RhinoReason.Declined, EnglishName, index).Map(_ => {
            History.Iter(history => command.HistoryReplayOnObjectAttributeChange = history.ReplayOnAttributeChange);
            return Input is CommandInput.Selection selection && command is SelCommand selecting ? selection.Configure(selecting) : unit;
        });

    internal Fault<RhinoReason> Mismatch(Command command) => Fault.Of(RhinoReason.Mismatched, (EnglishName, command.GetType()));
}

public sealed class CommandProperties {
    private readonly ILookup<string, CommandOption> _byWord;
    private readonly ILookup<Key, CommandOption> _byKey;
    private readonly Fin<Unit> _valid;

    private CommandProperties(Seq<Fin<CommandOption>> rows) {
        (Seq<Error> conversionErrors, Seq<CommandOption> entries) = rows.Partition();
        Entries = entries;
        Options = entries.Map(static entry => entry.Word.English).Strict();
        _byWord = entries.ToLookup(static entry => entry.Word.English, StringComparer.OrdinalIgnoreCase);
        _byKey = entries.ToLookup(static entry => entry.Property);
        Collisions = toSeq(_byWord.Concat(entries.ToLookup(static entry => entry.Word.Local, StringComparer.OrdinalIgnoreCase))
            .Where(static group => group.Skip(1).Any())
            .Select(static group => new OptionCollision(group.Key, toSeq(group.Select(static entry => entry.Property)).Strict()))
            .DistinctBy(static collision => (collision.Word.ToUpperInvariant(), collision.Properties))).Strict();
        Seq<Error> defects = conversionErrors
            + toSeq(_byKey).Filter(static group => group.Skip(1).Any()).Map<Error>(static group => Fault.Of(RhinoReason.Repeated, group.Key))
            + Collisions.Map<Error>(static collision => Fault.Of(RhinoReason.Repeated, collision));
        _valid = defects.IsEmpty ? unit : Error.Many(defects);
    }

    public Seq<string> Options { get; }

    public Seq<CommandOption> Entries { get; }

    public Seq<OptionCollision> Collisions { get; }

    public Fin<Unit> Validate() => _valid;

    public Fin<Unit> ValidateWith(Seq<string> extraOptionNames)
        => from valid in Validate()
           from extra in extraOptionNames.Traverse(ScriptValue.OptionWord).As()
           from english in Conversions.Unique(Options + extra.Map(static pair => pair.English), identity, StringComparer.OrdinalIgnoreCase)
           from local in Conversions.Unique(Entries.Map(static entry => entry.Word.Local) + extra.Map(static pair => pair.Local), identity, StringComparer.OrdinalIgnoreCase)
           select unit;

    public Option<CommandOption> Find(Key property) => Optional(_byKey[property].FirstOrDefault());

    public Fin<CommandOption> Resolve(string word)
        => toSeq(_byWord[word]) switch {
            [] => Fault.Of(RhinoReason.Missing, word),
            [var single] => single,
            _ => Fault.Of(RhinoReason.Repeated, word),
        };

    public Fin<Unit> Accepts(MacroStep step) => step.AcceptedBy(Some(this)).Map(static _ => unit);

    public static CommandProperties Of<TState>(Option<TState> start, params Seq<Property<TState>> properties) where TState : notnull
        => new(properties.Choose(property => property.Open(new Reader<TState>(start, property))).Strict());

    private sealed record Reader<TState>(Option<TState> Start, Property<TState> Property)
        : IShapeReader<Option<Fin<CommandOption>>> where TState : notnull {
        public Option<Fin<CommandOption>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               where typed.Write.IsSome
               let domain = Start.Map(typed.Domain).IfNone(static () => new Domain<T>.Any())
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
            number => Domain.Numbered(current, number).Match<Fin<Unit>>(
                Some: static made => made.Map(static _ => unit),
                None: static () => unit));

    private sealed record MaybeGrammar : IShapeReader<OptionGrammar> {
        public OptionGrammar Read<TInner>() where TInner : notnull
            => new OptionGrammar.Optional(GrammarOf<TInner>(new Domain<TInner>.Any(), None));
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
        IO<TState> read = source.Read.Bind(static targets => IO.lift(Conversions.Required(targets.Head, subject: typeof(TState))));
        IO<StageStep<TState, Unit>> resume = read.Map(static StageStep<TState, Unit> (next) => new StageStep<TState, Unit>.Next(next) { Undoable = false });
        return read.Bind(first => IO.lift(() => CommandProperties.Of(Some(first), properties(first))
            .ValidateWith(commands.Choose(static command => command.Name).Strict())) >> (Stages.Edit(first, prompt, static _ => unit) with {
                PropertiesAt = Some(properties),
                Commands = commands,
                Changed = (_, commit) => run.Commit(commit.Name, source.Write(commit)) >> CommandRun.Tell(commit.Name) >> resume,
                Executed = _ => resume,
            }).Ask(run.Document));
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
