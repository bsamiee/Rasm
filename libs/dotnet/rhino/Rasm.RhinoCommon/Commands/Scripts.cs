using System.Collections.Generic;
using System.Globalization;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.NodeInCode;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Commands;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MacroEntry {
    public static readonly MacroEntry Cancelling = new("! ");
    public static readonly MacroEntry Nested = new("'");
    public static readonly MacroEntry Input = new("");

    public string Prefix { get; }
}

public closed record ScriptValue {
    public static ScriptValue Off { get; } = new Named("No");
    public static ScriptValue On { get; } = new Named("Yes");

    public Fin<string> Text
        => this switch {
            Named { Value: var word } => $"_{word}",
            Quoted { Value: var text } => Products.Quoted($"{text}"),
            Number { Value: var number } => number.ToString(CultureInfo.InvariantCulture),
            Case { Type: var type } => $"_{type.Name}",
        };

    public static Fin<LocalizeStringPair> Word(string english, Option<string> local = default)
        => Optional(RhinoGet.StringToCommandOptionName(english, local.IfNone(english)))
            .Filter(static pair => CommandLineOption.IsValidOptionName(pair.English) && CommandLineOption.IsValidOptionName(pair.Local))
            .ToFin(Fault.Of(RhinoReason.Invalid, english));

    internal static string OptionName<TState>(Property<TState> property) where TState : notnull
        => property.Key switch {
            Key.Path { Segments: [.., Key.Named { Name: var name }] } => name,
            Key.Path { Segments: [.., var last] } => last.Identifier,
            Key.Named { Name: var name } => name,
            Key.Ordinal or Key.Handle or Key.Path => property.Key.Identifier,
        };

    public static ScriptValue Of<T>(T value) where T : notnull
        => ((value, StateShape.Of<T>()) switch {
            (bool flag, StateShape.Value) => Some(flag ? On : Off),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value)).Map(static ScriptValue (item) => new Named(item.Identifier)),
            (_, StateShape.Cases) => Some<ScriptValue>(new Case(value.GetType())),
            (_, StateShape.Value { Dimension: var dimension }) when dimension.Exists(static held => held is Rasm.UI.Editing.Quantities.Dimension.Number)
                => Domain.Number(value).Map(static ScriptValue (number) => new Number(number)),
            (_, StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Dictionary or StateShape.Maybe) => Option<ScriptValue>.None,
        }).IfNone(() => new Quoted(string.Create(CultureInfo.InvariantCulture, $"{value}")));

    public sealed record Named(string Value) : ScriptValue;

    public sealed record Quoted(string Value) : ScriptValue;

    public sealed record Number(double Value) : ScriptValue;

    public sealed record Case(Type Type) : ScriptValue;
}

public closed record MacroStep {
    public Fin<string> Text
        => this switch {
            Assign { Option: var option, Value: var value } => value.Text.Map(text => $"_{option}={text}"),
            Literal { Value: var value } => value.Text,
            Pause => $"_{nameof(Pause)}",
            Enter => $"_{nameof(Enter)}",
        };

    public static Assign Of<TState, T>(Property<TState, T> property, T value) where TState : notnull where T : notnull
        => new(ScriptValue.OptionName(property), ScriptValue.Of(value));

    public sealed record Assign(string Option, ScriptValue Value) : MacroStep;

    public sealed record Literal(ScriptValue Value) : MacroStep;

    public sealed record Pause : MacroStep;

    public sealed record Enter : MacroStep;
}

public sealed record Macro(string Command, Seq<MacroStep> Steps) {
    public MacroEntry Entry { get; init; } = MacroEntry.Cancelling;
    public bool Scripted { get; init; }
    public bool FromMenu { get; init; }
    public Option<Macro> Then { get; init; }
    public Option<CommandDefinition> Definition { get; private init; }

    public Fin<string> Text
        => (Steps.Traverse(static step => step.Text).As(), Then.Traverse(static next => next.Text).As())
            .Apply((steps, then) => string.Join(' ', Seq(Entry.Prefix + (Scripted ? "_-" : "_") + Command) + steps + then.ToSeq()))
            .As();

    public static Macro Of(CommandDefinition command, params Seq<MacroStep> steps) => new(command.EnglishName, steps) { Definition = command };

    public IO<Unit> Run(RhinoDoc doc, Option<string> display = default)
        => IO.lift(() => Text).Bind(text => iff(
            FromMenu,
            IO.lift(() => Products.Scripted(doc).Bind(open => Fault.Unless(
                    open.RuntimeSerialNumber == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, open.RuntimeSerialNumber)))
                .Bind(_ => Products.Accepted(() => RhinoApp.RunMenuScript(text))),
            Products.Script(doc, text, display: display)).As());
}

public sealed record Assignment<TState>(Property<TState> Property, MacroStep.Assign Step, string Effect, Func<TState, Fin<TState>> Apply) where TState : notnull {
    public bool Holds(TState state) => Apply(state).ToOption().Exists(next => EqualityComparer<TState>.Default.Equals(next, state));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Assignment {
    extension<TState, T>(Property<TState, T> property) where TState : notnull where T : notnull {
        public Assignment<TState> To(T value)
            => new(
                property,
                MacroStep.Of(property, value),
                value is true ? property.Help.IfNone(property.Name) : $"{property.Name}: {Item.Named(unit, value).Name}",
                state => property.Written(state, value));
    }
}

public static class Scripts {
    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => from engine in Products.Of(static () => PythonScript.Create())
           from configured in IO.lift(() => engine.SetupScriptContext(doc))
           from bound in IO.lift(() => variables.Iter(engine.SetVariable))
           from value in call(engine) | @catch(static error => error.IsExceptional, error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
           select value;

    public static IO<Unit> RunFile(RhinoDoc doc, FilePath path)
        => new Macro("ScriptEditor", [new MacroStep.Literal(new ScriptValue.Named("Run")), new MacroStep.Literal(new ScriptValue.Quoted(path.To()))]) {
            Entry = MacroEntry.Input,
            Scripted = true,
        }.Run(doc);

    public static IO<(HashMap<string, Option<object>> Outputs, Seq<string> Warnings)> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, bool keepTree)
        => IO.lift(() => Conversions.Required(node.Evaluate(inputs.Map(static input => input.Case), keepTree, out string[] warnings)).Map(values => (
            toHashMap(toSeq(node.OutputNames).Zip(toSeq(values), static (name, value) => (name, Optional(value)))),
            Conversions.Rows(warnings))));
}
