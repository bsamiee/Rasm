using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Reflection.Emit;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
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

public sealed record CommandDefinition {
    public CommandDefinition(string englishName, Func<CommandRun, IO<Unit>> body)
        : this(englishName, (CommandBody owner) => Hosted<DocumentHost>(owner, body)) { }

    private CommandDefinition(string englishName, Func<CommandBody, Command> host) => (EnglishName, Host) = (englishName, host);

    public string EnglishName { get; init; }

    public CommandPresentation Presentation {
        get => field ?? new(EnglishName);
        init;
    }

    public Style Style { get; init; }
    public Option<Guid> Id { get; init; }
    public Option<HistoryReplay> History { get; init; }
    public Func<(int LocaleId, bool EmbeddedBrowser, bool SearchLocalHelp), Option<string>> Help { get; init; } = static _ => None;

    [Description("Asked each time before the command runs. Where it fails, the command ends with that reason and one that selects takes nothing")]
    public IO<Unit> Allowed { get; init; } = unitIO;

    [Description("Words the person reads when the command refuses. Rhino's language replaces a sentence the plug-in's own table translates")]
    public Func<RhinoDoc, Error, string> Refusal { get; init; } = static (_, error) => error.Message;

    private Func<CommandBody, Command> Host { get; }
    private CommandOptions Options { get; init; } = CommandOptions.Empty;
    private Option<Action<Command>> Configure { get; init; }

    // --- [KINDS]

    [Description("Command with settings of its own. Every prompt offers them as options, a macro can set them, and an interactive run starts from what the last one finished with. A cancel or a refusal keeps nothing, and a script starts from the values stated here. A row of a panel keeps its caption, its choices and the rule it shows by")]
    public static CommandDefinition Of<TSettings>(string englishName, TSettings start, Func<CommandRun, Preference<TSettings>, IO<Unit>> body,
        Seq<Property<TSettings>> options = default, Option<Seq<Property<TSettings>>> remembered = default, Func<TSettings, Fin<Unit>>? ready = null, Seq<Row<TSettings>> rows = default)
        where TSettings : notnull {
        CommandOptions<TSettings> held = new((options.IsEmpty && rows.IsEmpty ? Property.Derived<TSettings>() : options).Map(static Row<TSettings> (property) => Row.Of(property)) + rows, Some(start), Optional(ready));
        return new(englishName, (CommandRun run) => held.Run(run, start, remembered.IfNone(held.Properties), body)) { Options = held };
    }

    [Description("Command that selects what the filter accepts. Rhino asks for the parts of an object only after the filter refused the whole")]
    public static CommandDefinition Selecting(
        string englishName, Func<RhinoObject, bool> filter, Func<RhinoObject, Seq<ComponentIndex>>? parts = null, Action<SelCommand>? configure = null)
        => new(englishName, (CommandBody owner) => Hosted<SelectionHost>(owner, filter, parts ?? (static _ => []))) {
            Configure = Optional(configure).Map<Action<Command>>(static apply => command => apply((SelCommand)command)),
        };

    [Description("Command that moves or copies what the person selects, grips included, by the transform its body answers")]
    public static CommandDefinition Transforming(string englishName, string prompt, Func<CommandRun, TransformObjectList, IO<(Transform Xform, bool Copy)>> body,
        ObjectType filter = ObjectType.AnyObject, bool autoHistory = true, bool resetGripsOnCopy = false)
        => new(englishName, (CommandBody owner) => Hosted<TransformationHost>(owner, prompt, body, filter, autoHistory, resetGripsOnCopy));

    [Description("States the options the command's own prompts offer, so a macro that names another one is refused")]
    public CommandDefinition Offering<TState>(params Seq<Property<TState>> properties) where TState : notnull => Offering(properties.Map(static Row<TState> (property) => Row.Of(property)));

    public CommandDefinition Offering<TState>(params Seq<Row<TState>> rows) where TState : notnull => this with { Options = new CommandOptions<TState>(rows, None, None) };

    private static Command Hosted<THost>(CommandBody body, params Seq<object> bound) where THost : Command
        => (Command)Activator.CreateInstance(HostTypes.Derived<THost>(body.Definition.EnglishName,
            new CustomAttributeBuilder(typeof(CommandStyleAttribute).GetConstructors()[0], [body.Definition.Style]), [body, .. bound]))!;

    // --- [BUTTONS]

    [Description("Button or menu item that runs the command with these steps. Its tooltip says what the command would refuse")]
    public CommandItem<Macro> Item(params Seq<MacroStep> steps)
        => new(Presentation with { Notes = Presentation.Notes + Options.Refusal(steps).Map(static refusal => refusal.Message).ToSeq() }, Macro.Of(this, steps));

    public Condition<Option<RhinoDoc>> Running
        => new(document => IO.lift(() =>
            document.ForAll(static doc => !doc.IsClosing && doc.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber)
                && Conversions.Present(Command.LookupCommandId(EnglishName, searchForEnglishName: true)).Exists(static id => Command.GetCommandStack() is [.., var last] && last == id))
            .OnMainThread) {
            Changed = static _ => RhinoCommands.Began.Signal() + RhinoCommands.Ended.Signal(),
            Menus = true,
        };

    // --- [RULES]

    public Fin<Unit> Validate()
        => from named in HostUtils.RunningInRhino
               ? Fault.Unless(Command.IsValidCommandName(EnglishName), RhinoReason.Invalid, EnglishName)
               : ScriptWord.Token(EnglishName).Map(static _ => unit)
           from allowed in Fault.Unless(!Style.HasFlag(Style.System), RhinoReason.Unsupported, (EnglishName, Style))
           from identified in Id.Traverse(id => Fault.Unless(id != Guid.Empty, RhinoReason.Invalid, (EnglishName, id))).As()
           from options in Options.Validate()
           select unit;

    public Fin<Unit> Accepts(params Seq<MacroStep> steps) => Written(steps).Map(static _ => unit);

    internal Fin<Seq<string>> Written(Seq<MacroStep> steps) => Options.Written(steps);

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
            from commands in Calls.Each(planned.Map(row => IO.lift(() => row.Definition.Host(new CommandBody(row.Definition, session, row.Id)))))
            from beginning in commands.Choose(static command => command is SelectionHost selecting ? Some(selecting.Beginning) : None).IterM(identity)
            from registered in Calls.Each(commands.Map((command, index) => IO.lift(() => planned[index].Definition.Install(owner, command, index))))
            select unit).OnMainThread).As();

    private Fin<Guid> ResolveId(Guid owner)
        => (Id || Conversions.Present(owner).Map(held => Uuid.NewNameBased(held, EnglishName))).ToFin(Fault.Of(RhinoReason.Invalid, (EnglishName, owner)));

    private Fin<Unit> Install(PlugIn owner, Command command, int index)
        => Fault.Unless(owner.RegisterCommand(command), RhinoReason.Declined, EnglishName, index).Map(_ => {
            History.Iter(history => command.HistoryReplayOnObjectAttributeChange = history.ReplayOnAttributeChange);
            return Configure.Iter(apply => apply(command));
        });
}

public sealed record CommandRun(RhinoDoc Document, RunMode Mode, Command Command) {
    internal CommandOptions Options { get; init; } = CommandOptions.Empty;

    [Description("Answer to a prompt, or to several one after another, which also offer the command's settings. A script that sets what the command refuses ends there")]
    public IO<T> Ask<T>(Prompt<T> prompt) => Options.Checked(prompt).In(this).Ask(Document);

    public IO<TAnswer> Ask<TAnswer>(string text, Request<TAnswer> request) => Ask(Prompt.Of(text, request));

    public IO<T> Commit<T>(string said, IO<T> edit)
        => (from name in IO.lift(() => LocalText.Of(said).Local)
            from committed in Commits.Commit(Document, name, edit, Some<Redraw>(new Redraw.AllViews(Deferred: true)))
            from named in when(Document.UndoRecordingIsActive, Calls.Accepted(() => Document.SetCurrentUndoRecordDescription(name))).As()
            select committed).OnMainThread;

    public IO<Unit> Edit<TState>(string prompt, StateSource<TState> source, Func<TState, Seq<Property<TState>>> properties, Seq<Row<TState>> rows = default)
        where TState : notnull => Edit(Document, prompt, source, properties, rows, commit => Commit(commit.Name, source.Write(commit)));

    [Description("Edits a state by options where no command of the plug-in runs, as a page of Rhino's options does in a script")]
    public static IO<Unit> Edit<TState>(RhinoDoc doc, string prompt, StateSource<TState> source, Func<TState, Seq<Property<TState>>> properties, Seq<Row<TState>> rows,
        Func<Commit<TState>, IO<Unit>> write) where TState : notnull {
        IO<TState> read = source.Read.Bind(static targets => IO.lift(Conversions.Required(targets.Head, subject: typeof(TState))));
        IO<Next<TState, Unit>> resume = read.Map(Next.Loop<TState, Unit>);
        return read.Bind(first => IO.lift(() => new CommandOptions<TState>(properties(first).Map(static Row<TState> (property) => Row.Of(property)) + rows, Some(first), None).Validate())
            >> (Prompt.Edit(prompt, first, static _ => unit) with {
                Properties = properties,
                Rows = rows,
                Changed = (_, commit) => write(commit) >> Notice.Tell(commit.Name) >> resume,
                Executed = _ => resume,
            }).Ask(doc));
    }
}

internal abstract record CommandOptions {
    internal static CommandOptions Empty { get; } = new CommandOptions<Unit>([], None, None);

    internal abstract Fin<Unit> Validate();

    internal abstract Fin<Seq<string>> Written(Seq<MacroStep> steps);

    internal abstract Option<Error> Refusal(Seq<MacroStep> steps);

    [Description("Whether prompts of the run offer settings")]
    internal abstract bool Offers { get; }

    [Description("The settings as options of a prompt, each of which asks again once it is written")]
    internal abstract IO<Seq<PromptRoute<T>>> Offered<T>(IO<T> again);

    [Description("The prompt with an answer taken only while the settings are accepted")]
    internal abstract Prompt<T> Checked<T>(Prompt<T> prompt);
}

internal sealed record CommandOptions<TState>(Seq<Row<TState>> Rows, Option<TState> Start, Option<Func<TState, Fin<Unit>>> Ready) : CommandOptions where TState : notnull {
    private sealed record Entry(Key Property, LocalizeStringPair Word, Func<Option<TState>, MacroStep, Fin<(Option<TState> State, string Text)>> Enter);

    [Description("The options a macro can set: what the prompt offers for a field, with the words it offers")]
    private sealed record Reader(Option<TState> Start) : FieldReader<TState, Option<Fin<Entry>>> {
        public override Option<Fin<Entry>> Read<T>(Field<TState, T> field)
            => field.Member.Write.IsSome && (field.Member.Shape is StateShape.Value or StateShape.Choice or StateShape.Cases
                    || Start.Exists(state => field.Member.Domain(state) is Domain<T>.Offered))
                ? Some(ScriptWord.OptionName(field.Member).Map(word => new Entry(field.Member.Key, word, (state, step) => Entered(field, word.English, state, step))))
                : None;

        public override Option<Fin<Entry>> Read<T>(Items<TState, T> items) => None;

        private static Fin<(Option<TState> State, string Text)> Entered<T>(Field<TState, T> field, string option, Option<TState> state, MacroStep step) where T : notnull {
            Property<TState, T> property = field.Member;
            Domain<T> domain = state.Map(property.Domain).IfNone(static () => new Domain<T>.Any());
            Option<TState> known = state.Filter(held => property.Read(held).IsSome);
            Option<(T Value, string Word)> chosen =
                from given in step.Given
                from value in given is T typed ? Some(typed) : None
                from word in PromptOptions.WordOf(PromptOptions.Offered(domain), value, state.Map<Func<T, string>>(held => item => field.Face(held, item).Name))
                select (value, word);
            return from entered in chosen.Match<Fin<Option<T>>>(Some: static held => Some(held.Value), None: () => step.Value.Decoded(domain, state.Bind(property.Read), option))
                   from next in (from held in known from typed in entered select property.Written(held, typed)).Traverse(static made => made).As()
                   from text in chosen.Match<Fin<string>>(Some: static held => $"_{held.Word}", None: () => step.Value.Text(domain.EffectiveScale.Notation))
                   select (next || state, text);
        }
    }

    private Option<Preference<TState>> Settings { get; init; }

    internal Seq<Property<TState>> Properties => Listed.Choose(static row => row is Field<TState> shown ? Some(shown.Property) : None).Strict();

    private Seq<Row<TState>> Listed => Rows.Bind(static row => row.Preorder());

    private Seq<Fin<Entry>> Entries => Listed.Choose(row => row is Field<TState> shown ? shown.Read(new Reader(Start)) : None).Strict();

    internal override Fin<Unit> Validate()
        => (Entries.Traverse(static entry => entry).As(), Listed.Choose(static row => row is Command<TState> ? row.Name : None).Traverse(static name => ScriptWord.OptionName(name)).As()).Apply(static (own, added) => (Own: own, Words: own.Map(static entry => entry.Word) + added)).As()
            .Bind(static held => (
                Conversions.Unique(held.Own, static entry => entry.Property),
                Conversions.Unique(held.Words, static word => word.English, StringComparer.OrdinalIgnoreCase)).Apply(static (_, _) => unit).As());

    // --- [MACROS]

    internal override Fin<Seq<string>> Written(Seq<MacroStep> steps) => Applied(steps).Map(static held => held.Texts);

    internal override Option<Error> Refusal(Seq<MacroStep> steps)
        => from rule in Ready
           from held in Applied(steps).ToOption()
           from state in held.State
           from refusal in rule(state).Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))
           select refusal;

    private Fin<(Option<TState> State, Seq<string> Texts)> Applied(Seq<MacroStep> steps) {
        ILookup<string, Entry> entries = Entries.Bind(static entry => entry.ToSeq()).ToLookup(static entry => entry.Word.English, StringComparer.OrdinalIgnoreCase);
        return steps.FoldM((State: Start, Texts: Seq<string>()), (held, step) => Added(entries, held, step)).As();
    }

    private static Fin<(Option<TState> State, Seq<string> Texts)> Added(ILookup<string, Entry> entries, (Option<TState> State, Seq<string> Texts) held, MacroStep step)
        => step.Option.Match<Fin<(Option<TState> State, Seq<string> Texts)>>(
            Some: option => toSeq(entries[option]).Strict() switch {
                [] => Fault.Of(RhinoReason.Missing, option),
                [var only] => (ScriptWord.Token(option), only.Enter(held.State, step))
                    .Apply((name, entered) => (entered.State, held.Texts.Add($"_{name}={entered.Text}"))).As(),
                _ => Fault.Of(RhinoReason.Repeated, option),
            },
            None: () => step.Value.Text().Map(text => (held.State, held.Texts.Add(text))));

    // --- [RUNS]

    internal IO<Unit> Run(CommandRun run, TState first, Seq<Property<TState>> remembered, Func<CommandRun, Preference<TState>, IO<Unit>> body)
        => from stored in IO.lift(() => Preference.Of(SettingsNode.Of(run.Command), remembered, first))
           from start in run.Mode is RunMode.Interactive ? stored.Read : IO.pure(first)
           from held in atomIO(start)
           let settings = Preference.Of(held.ValueIO, value => held.SwapIO(_ => value).Map(unit))
           from done in body(run with { Options = this with { Settings = Some(settings) } }, settings)
           from kept in when(run.Mode is RunMode.Interactive, held.ValueIO.Bind(stored.Write)).As()
           select unit;

    internal override bool Offers => Settings.IsSome;

    internal override IO<Seq<PromptRoute<T>>> Offered<T>(IO<T> again)
        => Settings.Match(
            Some: settings => settings.Read.Map(state => PromptOptions.Of([], state, commit => IO.lift(commit.Change(state)).Bind(settings.Write).Bind(_ => again), Rows, None)),
            None: static () => IO.pure(Seq<PromptRoute<T>>()));

    internal override Prompt<T> Checked<T>(Prompt<T> prompt)
        => (from settings in Settings from rule in Ready select (Settings: settings, Rule: rule)).Match(
            Some: held => prompt.Bind(answer => held.Settings.Read.Bind(state => IO.lift(held.Rule(state))).Map(_ => answer)),
            None: () => prompt);
}

internal sealed record CommandBody(CommandDefinition Definition, HostSession Owner, Guid Id) {
    public string LocalName => Conversions.Present(Localization.LocalizeCommandName(Definition.EnglishName, Owner.Assembly)).IfNone(Definition.EnglishName);

    public string HelpUrl(int localeId, bool embeddedBrowser, bool searchLocalHelp)
        => Conversions.Unset(ViewCatalog.Topic(Definition.Help((localeId, embeddedBrowser, searchLocalHelp)))
                .Bind(topic => Conversions.Present(RhinoHelp.GetHelpUrl(topic, localeId, embeddedBrowser, searchLocalHelp)))
            || Owner.Product.ToOption().Bind(static id => Conversions.Present(PlugIn.GetPlugInInfo(id)?.WebSite)));

    public bool Replay(ReplayHistoryData data, Func<ReplayHistoryData, bool> inherited)
        => Owner.Run(Definition.History.Map(history => history.Replay(data).Map(static _ => true)).IfNone(() => IO.lift(() => inherited(data))), Definition.EnglishName)
            .IfFail(alternative: false);

    public Result Run(Command command, RhinoDoc doc, RunMode mode, Func<CommandRun, IO<Unit>> body)
        => Answered(doc, Definition.Allowed.Bind(_ => body(new CommandRun(doc, mode, command))).ToResult(), Result.Failure);

    public bool Allows(RhinoDoc doc) => Answered(doc, Definition.Allowed.Map(static _ => true), refused: false);

    private T Answered<T>(RhinoDoc doc, IO<T> work, T refused)
        => Owner.Run(work | @catch(static error => error.IsExpected && !error.IsCancellation, error =>
            from told in (error is ManyErrors many ? many.Errors : Seq(error)).IterM(each => Notice.Tell(Definition.Refusal(doc, each)))
            from traced in IO.lift(() => Activity.Current.Failed(error))
            select refused), Definition.EnglishName).IfFail(refused);
}

internal abstract class DocumentHost(CommandBody body, Func<CommandRun, IO<Unit>> run) : Command {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, run);
}

internal abstract class SelectionHost(CommandBody body, Func<RhinoObject, bool> filter, Func<RhinoObject, Seq<ComponentIndex>> parts) : SelCommand {
    private bool _allowed;

    [Description("Rhino asks for one object after another and never runs the command itself, so its rule is asked once as it begins")]
    internal IO<Unit> Beginning
        => RhinoCommands.Began.Choose(args => args.CommandId == Id ? Optional(args.Document) : None).Within(doc => IO.lift(() => { _allowed = body.Allows(doc); }));

    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override bool SelFilter(RhinoObject rhObj) => _allowed && filter(rhObj);

    protected sealed override bool SelSubObjectFilter(RhinoObject rhObj, List<ComponentIndex> indicesToSelect) {
        Seq<ComponentIndex> chosen = _allowed ? parts(rhObj).Choose(Conversions.Present).Strict() : [];
        indicesToSelect.AddRange(chosen);
        return !chosen.IsEmpty;
    }
}

internal abstract class TransformationHost(CommandBody body, string prompt, Func<CommandRun, TransformObjectList, IO<(Transform Xform, bool Copy)>> move,
    ObjectType filter, bool autoHistory, bool resetGripsOnCopy) : TransformCommand {
    public sealed override Guid Id => body.Id;

    public sealed override string EnglishName => body.Definition.EnglishName;

    public sealed override string LocalName => body.LocalName;

    protected sealed override string GetHelpUrl(int localeId, bool forEmbeddedBrowser, bool searchLocalHelp) => body.HelpUrl(localeId, forEmbeddedBrowser, searchLocalHelp);

    protected sealed override bool ReplayHistory(ReplayHistoryData replayData) => body.Replay(replayData, base.ReplayHistory);

    protected sealed override Result RunCommand(RhinoDoc doc, RunMode mode) => body.Run(this, doc, mode, Transformed);

    private IO<Unit> Transformed(CommandRun run)
        => (from list in use(static () => new TransformObjectList())
            from selected in IO.lift(() => {
                string shown = LocalText.Of(prompt).Local;
                return (filter is ObjectType.AnyObject ? SelectObjects(shown, list) : SelectObjects(shown, filter, list))
                    .ToFin(prompt)
                    .Bind(_ => Fault.Unless(list.Count > 0, RhinoReason.Nothing, prompt));
            })
            from moved in move(run, list)
            from applied in IO.lift(() => Fault.Unless(moved.Xform.IsValid, RhinoReason.Invalid, moved.Xform))
                >> IO.lift(() => TransformObjects(list, moved.Xform, moved.Copy, autoHistory))
                >> IO.lift(() => moved.Copy && resetGripsOnCopy && list.GripCount > 0).Bind(reset => when(reset, IO.lift(() => ResetGrips(list))).As())
            select unit).Bracket().OnMainThread;
}
