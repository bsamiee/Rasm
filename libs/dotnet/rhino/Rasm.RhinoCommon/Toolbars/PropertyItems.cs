using System.Globalization;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Settings;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Interfaces;
using Rhino;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ItemArrangement {
    public static readonly ItemArrangement Buttons = new(static (_, rows) => Clusters(rows).Map(static cluster => cluster.Runs.Map<CommandItem<Macro>>(static run => run)));
    public static readonly ItemArrangement Flyout = new(static (whole, rows) => [[new CommandItem<Macro>.Choice(whole.Presentation, rows.Map(static row => row.Run))]]);
    public static readonly ItemArrangement FlyoutPerGroup = new(static (whole, rows) =>
        [Clusters(rows).Map<CommandItem<Macro>>(cluster => new CommandItem<Macro>.Choice(cluster.Group.IfNone(whole.Presentation), cluster.Runs))]);
    public static readonly ItemArrangement FlyoutUnderCommand = new(static (whole, rows) =>
        [[new CommandItem<Macro>.Menu(whole.Presentation, Clusters(rows).Map(static cluster => cluster.Runs.Map<CommandItem<Macro>>(static run => run))) {
            Primary = Some(whole),
        }]]);

    [UseDelegateFromConstructor]
    internal partial Seq<Seq<CommandItem<Macro>>> Arranged(CommandItem<Macro>.Run whole, Seq<(Option<CommandPresentation> Group, CommandItem<Macro>.Run Run)> rows);

    private static Seq<(Option<CommandPresentation> Group, Seq<CommandItem<Macro>.Run> Runs)> Clusters(Seq<(Option<CommandPresentation> Group, CommandItem<Macro>.Run Run)> rows)
        => toSeq(rows.GroupBy(static row => row.Group).Select(static cluster => (cluster.Key, toSeq(cluster.Select(static row => row.Run)).Strict())));
}

public sealed record PropertyItems<TState, T>(CommandDefinition Command, Property<TState, T> Property) where TState : notnull where T : notnull {
    private readonly Option<Func<T, CommandPresentation>> _presented;
    private readonly Option<CommandPresentation> _whole;

    public ItemArrangement Arrangement { get; init; } = ItemArrangement.Buttons;
    public Seq<Assignment<TState>> Fixed { get; init; }
    public Seq<Assignment<TState>> Alternate { get; init; }
    public Seq<T> Stops { get; init; }
    public Option<Preference<TState>> Marks { get; init; }
    public Option<Func<RhinoDoc, Preference<TState>>> DocumentMarks { get; init; }
    public Option<Condition<Option<RhinoDoc>>> Enabled { get; init; }

    public Func<T, CommandPresentation> Presented {
        get
            => _presented.IfNone(() => value => new CommandPresentation((StateShape.Of<T>(), value) switch {
                (StateShape.Choice or StateShape.Cases, _) => Item.Named(unit, value).Name,
                (_, bool) => Property.Name,
                (StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe, _)
                    => string.Create(CultureInfo.InvariantCulture, $"{value}"),
            }) { Platforms = Command.Presentation.Platforms });
        init => _presented = Some(value);
    }

    public CommandPresentation Whole {
        get => _whole.IfNone(() => new CommandPresentation($"{Command.EnglishName}.{Property.Key.Identifier}") {
            Caption = Property.Name,
            Help = Property.Help,
            Platforms = Command.Presentation.Platforms,
        });
        init => _whole = Some(value);
    }

    public Func<T, Option<CommandPresentation>> Grouped { get; init; } = static _ => None;
    public Func<CommandPresentation, Seq<string>, string> AlternateHelp { get; init; } = static (shown, effects) => string.Join(", ", shown.Help.IfNone(shown.Caption).Cons(effects));
    public Func<Macro, Macro> Shaped { get; init; } = static macro => macro;

    public Seq<Seq<CommandItem<Macro>>> Groups {
        get {
            CommandPresentation whole = Whole;
            Seq<Assignment<TState>> fixedSteps = LastByProperty(Fixed);
            Seq<Assignment<TState>> alternates = LastByProperty(Alternate);
            Seq<Assignment<TState>> shared = fixedSteps.Filter(step => step.Property.Key != Property.Key).Strict();
            Seq<T> values = (Stops, StateShape.Of<T>()) switch {
                ( { IsEmpty: false }, _) => Stops,
                (_, StateShape.Choice { Items: var items }) => items.Choose(static item => Typed(item.Item)),
                (_, StateShape.Cases { Instances: var instances }) => instances.Choose(Typed),
                (_, StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe) => Typed(item: true).ToSeq(),
            };
            return whole.Platforms.Within(Command.Presentation.Platforms).Match(
                Some: scope => Arrangement.Arranged(WithAlternate(whole with { Platforms = scope }, fixedSteps, alternates, None),
                    values.Choose(value => {
                        CommandPresentation item = Presented(value);
                        return item.Platforms.Within(scope).Map(platform =>
                            (Grouped(value), WithAlternate(item with { Platforms = platform }, shared.Add(Property.To(value)), alternates, Some(value))));
                    })),
                None: static () => Seq<Seq<CommandItem<Macro>>>());
        }
    }

    public Fin<Seq<Seq<CommandItem<Macro>>>> CheckedGroups {
        get {
            Seq<Seq<CommandItem<Macro>>> groups = Groups.Strict();
            Seq<MacroStep.Assign> assigns = groups.Flatten()
                .Bind(static item => item.Runs)
                .Bind(static run => run.Cons(run.Alternate.ToSeq()))
                .Bind(static run => run.Action.Steps)
                .Choose(static step => step switch {
                    MacroStep.Assign assign => Some(assign),
                    MacroStep.Literal or MacroStep.Pause or MacroStep.Enter => None,
                })
                .Distinct()
                .Strict();
            return assigns.Traverse(Command.Accepts).As().Map(_ => groups);
        }
    }

    private CommandItem<Macro>.Run WithAlternate(CommandPresentation shown, Seq<Assignment<TState>> assigned, Seq<Assignment<TState>> configured, Option<T> chosen) {
        Seq<Assignment<TState>> alternates = configured.IsEmpty
            ? Typed(chosen.Exists(static value => value is false)).Map(Property.To).ToSeq()
            : configured;
        HashSet<Key> replaced = toHashSet(alternates.Map(static assignment => assignment.Property.Key));
        Seq<Assignment<TState>> right = assigned.Filter(step => !replaced.Contains(step.Property.Key)) + alternates;
        CommandItem<Macro>.Run left = Run(shown, assigned);
        return alternates.IsEmpty || assigned.Map(static value => value.Step) == right.Map(static value => value.Step)
            ? left
            : left with { Alternate = Some(Run(shown with { Help = AlternateHelp(shown, alternates.Map(static assignment => assignment.Effect)) }, right)) };
    }

    private static Seq<Assignment<TState>> LastByProperty(Seq<Assignment<TState>> assignments)
        => toSeq(assignments.Reverse().DistinctBy(static assignment => assignment.Property.Key).Reverse()).Strict();

    private static Option<T> Typed(object? item) => item is T value ? Some(value) : None;

    private CommandItem<Macro>.Run Run(CommandPresentation presented, Seq<Assignment<TState>> assigned)
        => new(presented, Shaped(Macro.Of(Command, assigned.Map<MacroStep>(static assignment => assignment.Step)))) {
            Enabled = Enabled,
            Marked = assigned.IsEmpty
                ? None
                : DocumentMarks.Map(read => new Condition<Option<RhinoDoc>>(doc =>
                    doc.Match(Some: open => read(open).Read.Map(state => assigned.ForAll(assignment => assignment.Holds(state))), None: static () => IO.pure(value: false))) {
                    Changed = doc => doc.Match(Some: open => HostEvent.Of(read(open).State.Changed), None: static () => HostEvent.Empty<Unit>()),
                    Menus = true,
                })
                    | Marks.Map(marks => Condition.Over((Option<RhinoDoc> _) => marks, state => assigned.ForAll(assignment => assignment.Holds(state))) with { Menus = true }),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PropertyItems {
    public static PropertyItems<TState, T> Of<TState, T>(CommandDefinition command, Property<TState, T> property) where TState : notnull where T : notnull => new(command, property);
}
