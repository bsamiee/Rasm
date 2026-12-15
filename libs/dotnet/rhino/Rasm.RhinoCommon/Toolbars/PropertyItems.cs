using System.Globalization;
using System.Reflection;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Settings;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;

namespace Rasm.RhinoCommon.Toolbars;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class ItemArrangement {
    public static readonly ItemArrangement Buttons = new(static (_, rows) => Clusters(rows).Map(static cluster => cluster.Runs.Map<CommandItem<Macro>>(static run => run)));
    public static readonly ItemArrangement Flyout = new(static (whole, rows) => [[new CommandItem<Macro>.Choice(whole, rows.Map(static row => row.Run))]]);
    public static readonly ItemArrangement FlyoutPerGroup = new(static (whole, rows) =>
        [Clusters(rows).Map<CommandItem<Macro>>(cluster => new CommandItem<Macro>.Choice(cluster.Group.IfNone(whole), cluster.Runs))]);

    [UseDelegateFromConstructor]
    internal partial Seq<Seq<CommandItem<Macro>>> Arranged(Presentation whole, Seq<(Option<Presentation> Group, CommandItem<Macro>.Run Run)> rows);

    private static Seq<(Option<Presentation> Group, Seq<CommandItem<Macro>.Run> Runs)> Clusters(Seq<(Option<Presentation> Group, CommandItem<Macro>.Run Run)> rows)
        => toSeq(rows.GroupBy(static row => row.Group).Select(static cluster => (cluster.Key, toSeq(cluster.Select(static row => row.Run)).Strict())));
}

public sealed record PropertyItems<TState, T>(CommandDefinition Command, Property<TState, T> Property) where TState : notnull where T : notnull {
    public ItemArrangement Arrangement { get; init; } = ItemArrangement.Buttons;
    public Seq<Assignment<TState>> Fixed { get; init; }
    public Seq<Assignment<TState>> Alternate { get; init; }
    public Seq<T> Stops { get; init; }
    public Option<Preference<TState>> Marks { get; init; }
    public Func<T, Presentation> Presented { get; init; } = value => new(Worded(Property, value));
    public Func<T, Option<Presentation>> Grouped { get; init; } = static _ => None;
    public Func<Macro, Macro> Shaped { get; init; } = static macro => macro;

    public Seq<Seq<CommandItem<Macro>>> Groups
        => Arrangement.Arranged(
            new Presentation(string.Create(CultureInfo.InvariantCulture, $"{Command.EnglishName}.{Property.Key.Identifier}")) { Caption = Property.Name, Help = Property.Help },
            Values.Map(value => (Grouped(value), Run(Presented(value), Fixed.Add(Property.To(value))))));

    private Seq<T> Values
        => (Stops, StateShape.Of<T>()) switch {
            ( { IsEmpty: false }, _) => Stops,
            (_, StateShape.Choice { Items: var items }) => items.Choose(static item => item.Item is T value ? Some(value) : None),
            (_, StateShape.Cases { Of: var cases }) => cases.Choose(static held => Instance(held.Shape.Type)),
            (_, StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional) => true is T on ? Seq(on) : Seq<T>(),
        };

    private Seq<Assignment<TState>> Alternates
        => (Alternate, false) switch {
            ( { IsEmpty: true }, T off) => [Property.To(off)],
            _ => Alternate,
        };

    private CommandItem<Macro>.Run Run(Presentation presented, Seq<Assignment<TState>> assigned)
        => new(presented with { Help = Helped(presented) }, Scripted(assigned)) {
            Alternate = Alternates switch {
                { IsEmpty: true } => None,
                var alternates => Some(new CommandItem<Macro>.Run(presented, Scripted(assigned + alternates))),
            },
            Marked = Marks.Map(marks => new ItemRule(_ => marks.Read.Map(state => assigned.ForAll(assignment => assignment.Holds(state)))) { Menus = true }),
        };

    private Option<string> Helped(Presentation presented)
        => Alternates switch {
            { IsEmpty: true } => presented.Help,
            var alternates => string.Join(Environment.NewLine, alternates.Map(static assignment => assignment.Step.Text).Cons(presented.Help.IfNone(presented.Caption))),
        };

    private Macro Scripted(Seq<Assignment<TState>> assigned) => Shaped(Macro.Of(Command, assigned.Map<MacroStep>(static assignment => assignment.Step)));

    private static string Worded(Property<TState, T> property, T value)
        => (StateShape.Of<T>(), value) switch {
            (StateShape.Choice or StateShape.Cases, _) => Item<T>.Named(unit, value).Name,
            (StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional, bool) => property.Name,
            (StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Optional, _) => string.Create(CultureInfo.InvariantCulture, $"{value}"),
        };

    private static Option<T> Instance(Type type)
        => (Optional(type.GetProperty(nameof(StateShape.Member.Default), BindingFlags.Public | BindingFlags.Static)).Bind(static held => Optional(held.GetValue(null)))
                || toSeq(type.GetConstructors()).Find(static held => held.GetParameters().All(static parameter => parameter.HasDefaultValue))
                    .Map(static held => held.Invoke([.. held.GetParameters().Select(static parameter => parameter.DefaultValue)])))
            .Bind(static made => made is T value ? Some(value) : None);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PropertyItems {
    public static PropertyItems<TState, T> Of<TState, T>(CommandDefinition command, Property<TState, T> property) where TState : notnull where T : notnull => new(command, property);
}
