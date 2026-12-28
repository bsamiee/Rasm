using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Widgets.Interaction;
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

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CommandDefinition(string EnglishName, CommandInput Input) {
    public CommandDefinition(string englishName, Func<CommandRun, IO<Unit>> body, Option<CommandProperties> properties = default)
        : this(englishName, new CommandInput.Document(body) { Properties = properties }) { }

    public CommandPresentation Presentation {
        get => field ?? new(EnglishName);
        init;
    }

    public Style Style { get; init; }
    public Option<Guid> Id { get; init; }
    public Option<HistoryReplay> History { get; init; }
    public Func<(int LocaleId, bool EmbeddedBrowser, bool SearchLocalHelp), Option<HelpTopic>> Help { get; init; } = static _ => None;
    public CommandItem<Macro>.Run Item => new(Presentation, Macro.Of(this));

    public PropertyItems<TState, T> Items<TState, T>(Property<TState, T> property) where TState : notnull where T : notnull => new(this, property);

    public Condition<Option<RhinoDoc>> Running
        => new(document => IO.lift(() =>
            document.ForAll(static doc => !doc.IsClosing && doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber)
                && Conversions.Present(Command.LookupCommandId(EnglishName, searchForEnglishName: true)).Exists(static id => RhinoCommands.Stack().Last == Some(id)))
            .OnMainThread) {
            Changed = static _ => RhinoCommands.Events.Signal(),
            Menus = true,
        };

    // --- [RULES]

    public Fin<Unit> Validate()
        => from named in HostUtils.RunningInRhino
               ? Fault.Unless(Command.IsValidCommandName(EnglishName), RhinoReason.Invalid, EnglishName)
               : ScriptWord.Token(EnglishName).Map(static _ => unit)
           from allowed in Fault.Unless(!Style.HasFlag(Style.System), RhinoReason.Unsupported, (EnglishName, Style))
           from identified in Id.Traverse(id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id))).As()
           from properties in Input.Properties.Traverse(static held => held.Validate()).As()
           from configured in Fault.Unless(Input is not CommandInput.Transformation { Prompt: var prompt } || !string.IsNullOrWhiteSpace(prompt),
               RhinoReason.Invalid, (EnglishName, nameof(CommandInput.Transformation.Prompt)))
           select unit;

    public Fin<Unit> Accepts(params Seq<MacroStep> steps)
        => steps.Choose(static step => step.Option.Map(option => (Option: option, step.Value)))
            .Traverse(step => Input.Properties.ToFin(Fault.Of(RhinoReason.Missing, step.Option)).Bind(properties => properties.Accepts(step.Option, step.Value))).As()
            .Map(static _ => unit);

    // --- [REGISTRATION]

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
            from commands in Calls.Each(planned.Map(row => IO.lift(() => CommandHosts.Create(new CommandBody(row.Definition, session, row.Id)))))
            from tracking in RhinoCommands.Track(commands)
            from registered in Calls.Each(commands.Map((command, index) => IO.lift(() => planned[index].Definition.Install(owner, command, index))))
            select unit).OnMainThread).As();

    private Fin<Guid> ResolveId(Guid owner)
        => (Id || Conversions.Present(owner).Map(held => Uuid.NewNameBased(held, EnglishName))).ToFin(Fault.Of(RhinoReason.Invalid, (EnglishName, owner)));

    private Fin<Unit> Install(PlugIn owner, Command command, int index)
        => Fault.Unless(owner.RegisterCommand(command), RhinoReason.Declined, EnglishName, index).Map(_ => {
            History.Iter(history => command.HistoryReplayOnObjectAttributeChange = history.ReplayOnAttributeChange);
            return Input is CommandInput.Selection selection && command is SelCommand selecting ? selection.Configure(selecting) : unit;
        });
}

public sealed class CommandProperties {
    private readonly ILookup<string, CommandOption> _byWord;
    private readonly Seq<CommandOption> _entries;
    private readonly Fin<Unit> _valid;

    private CommandProperties(Seq<Fin<CommandOption>> rows) {
        (Seq<Error> refused, _entries) = rows.Partition();
        _byWord = _entries.ToLookup(static entry => entry.Word.English, StringComparer.OrdinalIgnoreCase);
        Seq<Error> defects = refused
            + toSeq(_entries.ToLookup(static entry => entry.Property)).Filter(static group => group.Skip(1).Any()).Map<Error>(static group => Fault.Of(RhinoReason.Repeated, group.Key))
            + toSeq(_byWord.Concat(_entries.ToLookup(static entry => entry.Word.Local, StringComparer.OrdinalIgnoreCase))
                .Where(static group => group.Skip(1).Any())
                .Select(static group => (Word: group.Key, Properties: toSeq(group.Select(static entry => entry.Property)).Strict()))
                .Distinct()).Map<Error>(static shared => Fault.Of(RhinoReason.Repeated, shared));
        _valid = defects.IsEmpty ? unit : Error.Many(defects);
    }

    public Seq<LocalizeStringPair> Options => _entries.Map(static entry => entry.Word);

    internal Fin<Unit> Validate() => _valid;

    internal Fin<Unit> ValidateWith(Seq<string> extraOptionNames)
        => from valid in Validate()
           from extra in extraOptionNames.Traverse(ScriptWord.OptionName).As()
           from english in Conversions.Unique(Options + extra, static pair => pair.English, StringComparer.OrdinalIgnoreCase)
           from local in Conversions.Unique(Options + extra, static pair => pair.Local, StringComparer.OrdinalIgnoreCase)
           select unit;

    internal Fin<Unit> Accepts(string option, ScriptValue value)
        => toSeq(_byWord[option]) switch {
            [] => Fault.Of(RhinoReason.Missing, option),
            [var single] => single.Grammar.Matches(option, value),
            _ => Fault.Of(RhinoReason.Repeated, option),
        };

    public static CommandProperties Of<TState>(Option<TState> start, params Seq<Property<TState>> properties) where TState : notnull
        => new(properties.Choose(property => property.Open(new Reader<TState>(start, property))).Strict());

    private sealed record Reader<TState>(Option<TState> Start, Property<TState> Property)
        : IShapeReader<Option<Fin<CommandOption>>> where TState : notnull {
        public Option<Fin<CommandOption>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               where typed.Write.IsSome
               let domain = Start.Map(typed.Domain).IfNone(static () => new Domain<T>.Any())
               select ScriptWord.OptionName(typed).Map(word => new CommandOption(typed.Key, word, OptionGrammar.Of(domain, Start.Bind(typed.Read))));
    }
}

internal sealed record CommandOption(Key Property, LocalizeStringPair Word, OptionGrammar Grammar);

internal closed record OptionGrammar {
    public sealed record Any : OptionGrammar;

    public sealed record Optional(OptionGrammar Inner) : OptionGrammar;

    public sealed record QuotedText(TextRules Rules) : OptionGrammar;

    public sealed record FilePath(FileRules Rules) : OptionGrammar;

    public sealed record Choice(Seq<ScriptValue> Values) : OptionGrammar;

    public sealed record Quantity(Scale Scale, bool Integral, Func<double, Fin<Unit>> Fits) : OptionGrammar;

    public Fin<Unit> Matches(string option, ScriptValue value)
        => (this, value) switch {
            (Any, _) => unit,
            (Optional, ScriptWord word) when word == ScriptWord.None => unit,
            (Optional { Inner: var inner }, _) => inner.Matches(option, value),
            (QuotedText { Rules.Length: var length }, string text) => length.Match(
                Some: limit => Fault.Unless(text.Length <= limit, RhinoReason.OutOfRange, (option, text.Length, limit)),
                None: static () => unit),
            (FilePath { Rules: var rules }, string path) => Fault.Unless(
                rules.Choice == FileChoice.Folder || rules.Kinds.IsEmpty || (Path.GetExtension(path).TrimStart('.') is { Length: > 0 } ext
                    && rules.Kinds.Bind(static kind => kind.Extensions).Exists(allowed => StringComparer.OrdinalIgnoreCase.Equals(allowed.TrimStart('.'), ext))),
                RhinoReason.Invalid, (option, path)),
            (Choice { Values: var choices }, _) => Fault.Unless(choices.Exists(choice => choice.Equals(value)), RhinoReason.Invalid, (option, value)),
            (Quantity quantity, double number) =>
                from bounded in quantity.Scale.Nearest(number).Refusal.Match<Fin<Unit>>(Some: static refusal => refusal, None: static () => unit)
                from whole in Fault.Unless(!quantity.Integral || double.IsInteger(number), RhinoReason.Invalid, (option, number))
                from converted in quantity.Fits(number)
                select unit,
            (QuotedText or FilePath or Quantity, _) => Fault.Of(RhinoReason.Invalid, (option, value)),
        };

    public static OptionGrammar Of<T>(Domain<T> domain, Option<T> current) where T : notnull
        => domain switch {
            Domain<T>.Offered { Items: var items } => new Choice(items.Map(ScriptValue.Of).Strict()),
            Domain<T>.Measured { Scale: var scale } => QuantityOf(scale, current),
            Domain<T>.Text { Rules: var rules } => new QuotedText(rules),
            Domain<T>.File { Rules: var rules } => new FilePath(rules),
            Domain<T>.Any => StateShape.Of<T>() switch {
                StateShape.Value { Type: var type } when type == typeof(bool) => new Choice([ScriptWord.No, ScriptWord.Yes]),
                StateShape.Value { Type: var type } when type == typeof(string) => new QuotedText(new TextRules()),
                StateShape.Value { Notation.IsSome: true } => QuantityOf(Scale.Free, current),
                StateShape.Choice { Items: var items } => Words(items.Map(static item => item.Identifier)),
                StateShape.Cases { Variants: var variants } => Words(variants.Map(static variant => variant.Shape.Type.Name)),
                StateShape.Maybe { Inner: var inner } => inner.Read(new MaybeGrammar()),
                StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping => new Any(),
            },
        };

    private static Choice Words(Seq<string> names)
        => new(names.Choose(static name => ScriptWord.Validated(name).ToOption().Map<ScriptValue>(static word => word)).Strict());

    private static Quantity QuantityOf<T>(Scale scale, Option<T> current) where T : notnull
        => new(
            scale,
            !typeof(T).IsEnum && Type.GetTypeCode(typeof(T)) is >= TypeCode.SByte and <= TypeCode.UInt64,
            number => Domain.Numbered(current, number).Match(
                Some: static made => made.Map(static _ => unit),
                None: static () => unit));

    private sealed record MaybeGrammar : IShapeReader<OptionGrammar> {
        public OptionGrammar Read<TInner>() where TInner : notnull => new Optional(Of(new Domain<TInner>.Any(), None));
    }
}

public closed record CommandInput {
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

    public Option<CommandProperties> Properties { get; init; }

    public static CommandInput Editing<TState>(PanelDefinition<TState> view) where TState : notnull {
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
}

public readonly union SelectionAnswer(bool, IterableNE<ComponentIndex>);

public sealed record CommandRun(RhinoDoc Document, RunMode Mode, Command Command) {
    public Preference<TState> Stored<TState>(Seq<Property<TState>> properties, TState fallback) where TState : notnull
        => Preference.Of(new SettingsNode(new SettingsRoot.CommandNode(Command)), properties, fallback);

    public IO<T> Commit<T>(string said, IO<T> edit)
        => (from name in IO.lift(() => LocalText.Of(said).Local)
            from committed in Commits.Commit(Document, name, edit, Some<Redraw>(new Redraw.AllViews(Deferred: true)))
            from named in when(Document.UndoRecordingIsActive, UndoRecords.Describe(Document, name)).As()
            select committed).OnMainThread;

    public static IO<Unit> Tell(string said) => IO.lift(() => RhinoApp.WriteLine(LocalText.Of(said).Local)).OnMainThread;
}
