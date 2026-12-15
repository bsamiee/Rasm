using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Collections;
using Rhino.Commands;
using Rhino.DocObjects;
using Rhino.UI;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CommandDefinition(string EnglishName, CommandInput Input) {
    public Option<HistoryReplay> History { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<Command>> Shell { get; init; }
    public Option<CommandProperties> Properties => Input.Properties;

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
            from mode in (Prompt.Of(
                    view.Panel.Presentation.Text,
                    new ValueRequest<Panels.FloatPanelMode>(new Domain<Panels.FloatPanelMode>.Offered(toSeq(Enum.GetValues<Panels.FloatPanelMode>()))),
                    static entered => IO.pure(Some(entered.Value))) with {
                Accepts = new() { Nothing = new NothingEntry<Option<Panels.FloatPanelMode>>(None, IO.pure(Option<Panels.FloatPanelMode>.None)) },
            }).Ask(run.Document)
            from shown in mode.Traverse(chosen => HostPanel.Show(view.Panel, chosen)).As()
            let source = view.State(run.Document)
            from targets in source.Read
            from first in IO.lift(targets.Head.ToFin(Fault.Of(RhinoReason.Missing, view.Identity)))
            from edited in Monad.recur<IO, TState, Unit>(first, state => (Prompt.Of(
                    view.Panel.Presentation.Text,
                    new ValueRequest<Unit>(new Domain<Unit>.Any()),
                    static _ => IO.pure(Option<TState>.None)) with {
                Options = PromptOptions.Of(Property.Derived<TState>(), state, commit => source.Write(commit).Bind(_ => source.Read).Map(read => Some(read.Head.IfNone(state)))),
                Accepts = new() { Nothing = new NothingEntry<Option<TState>>(None, IO.pure(Option<TState>.None)) },
            }).Ask(run.Document).Map(static next => next.Map(Next.Loop<TState, Unit>).IfNone(static () => Next.Done<TState, Unit>(unit)))).As()
            select unit,
            view.Show(run.Document).Map(static _ => unit)).As()) {
            Properties = CommandProperties.Of(Option<TState>.None, Property.Derived<TState>()),
        };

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
    public Preference<TState> Stored<TState>(Seq<Property<TState>> properties, TState fallback) where TState : notnull {
        Seq<Kept<TState>> kept = properties
            .Choose(Facet<TState>.Opened)
            .Choose(facet => facet.Stored(new PreferenceSource.Node(new SettingsNode(new SettingsRoot.CommandNode(Command))), fallback))
            .Strict();
        return Preference.Of(
            kept.FoldM(fallback, static (state, row) => row.Recall(state)),
            state => kept.MapM(row => row.Keep(state)).Map(static _ => unit),
            Some(Monoid.combine(kept.Map(static row => row.Changed))));
    }
}

file sealed record Kept<TState>(Func<TState, IO<TState>> Recall, Func<TState, IO<Unit>> Keep, HostEvent<Unit> Changed) where TState : notnull;

file sealed record Facet<TState>(string Word, Func<Option<TState>, ScriptValue, Fin<Unit>> Admits, Func<PreferenceSource, TState, Option<Kept<TState>>> Stored)
    where TState : notnull {
    public static Option<Facet<TState>> Opened(Property<TState> property)
        => property.GetType().GenericTypeArguments switch {
            [_, var value] => StateShape.Of(value).Read(new Opener(property)),
            _ => None,
        };

    private sealed record Opener(Property<TState> Property) : IShapeReader<Option<Facet<TState>>> {
        public Option<Facet<TState>> Read<T>() where T : notnull
            => from typed in Conversions.Cast<Property<TState, T>>(Property).ToOption()
               from write in typed.Write
               let word = ScriptValue.Word(typed)
               select new Facet<TState>(
                   word,
                   (start, value) => (start.Map(typed.Domain).IfNone(() => StateShape.Of<T>() switch {
                       StateShape.Value { Dimension.IsSome: true } => new Domain<T>.Measured(Scale.Free),
                       StateShape.Value or StateShape.Choice or StateShape.Record or StateShape.Cases or StateShape.Sequence or StateShape.Maybe => new Domain<T>.Any(),
                   }), value) switch {
                       (Domain<T>.Offered { Items: var items }, _) => Fault.Unless(items.Exists(item => ScriptValue.Of(item) == value), RhinoReason.Invalid, (word, value)),
                       (Domain<T>.Measured { Scale: var scale }, ScriptValue.Number { Value: var number })
                           => Fault.Unless(number >= scale.Low && number <= scale.High, RhinoReason.Invalid, (word, value)),
                       (Domain<T>.Measured, ScriptValue.Named or ScriptValue.Quoted) => Fault.Of(RhinoReason.Invalid, (word, value)),
                       (Domain<T>.Any or Domain<T>.Text or Domain<T>.File, _) => unit,
                   },
                   (source, fallback) => typed.Read(fallback).Map(rest => Preference.Of(source, typed.Key, rest)).Map(stored => new Kept<TState>(
                       state => stored.Read.Bind(value => IO.lift(write(state, value))),
                       state => typed.Read(state).Traverse(stored.Write).As().Map(static _ => unit),
                       stored.Signal)));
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
