using System.Globalization;
using System.Text;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Interfaces;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.NodeInCode;
using Rhino.Runtime;
using Rhino.UI;
using SuperLinq;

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
            Named { Value: var word } => Token(word).Map(static text => $"_{text}"),
            Quoted { Value: var text } => Calls.Quoted($"{text}"),
            Number { Value: var number } => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number)
                .Map(_ => number.ToString(CultureInfo.InvariantCulture)),
            Case { Type: var type } => Token(type.Name).Map(static text => $"_{text}"),
        };

    internal static Fin<string> Token(string word)
        => Fault.Unless(word.Length > 0 && word.EnumerateRunes().All(static rune => Rune.IsLetterOrDigit(rune) || rune.Value == '_'),
            RhinoReason.Unqualified, word).Map(_ => word);

    public static Fin<LocalizeStringPair> Word(string english, Option<string> local = default)
        => Optional(RhinoGet.StringToCommandOptionName(english, local.IfNone(english)))
            .Filter(static pair => CommandLineOption.IsValidOptionName(pair.English) && CommandLineOption.IsValidOptionName(pair.Local))
            .ToFin(Fault.Of(RhinoReason.Invalid, english));

    internal static string OptionName<TState>(Property<TState> property) where TState : notnull {
        Key key = property.Key is Key.Path { Segments: [.., var last] } ? last : property.Key;
        return key switch {
            Key.Named { Name: var name } => name,
            Key.Ordinal or Key.Position or Key.Slot or Key.Path => key.Identifier,
        };
    }

    public static ScriptValue Of<T>(T value) where T : notnull
        => ((value, StateShape.Of<T>()) switch {
            (bool flag, StateShape.Value) => Some(flag ? On : Off),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value)).Map(static ScriptValue (item) => new Named(item.Identifier)),
            (_, StateShape.Cases) => Some<ScriptValue>(new Case(value.GetType())),
            (_, StateShape.Value { Notation: var notation }) when notation.Exists(static held => held is Notation.Number)
                => Domain.Number(value).Map(static ScriptValue (number) => new Number(number)),
            (_, StateShape.Value or StateShape.Record or StateShape.Sequence or StateShape.Mapping or StateShape.Maybe) => Option<ScriptValue>.None,
        }).IfNone(() => new Quoted(string.Create(CultureInfo.InvariantCulture, $"{value}")));

    public sealed record Named(string Value) : ScriptValue;

    public sealed record Quoted(string Value) : ScriptValue;

    public sealed record Number(double Value) : ScriptValue;

    public sealed record Case(Type Type) : ScriptValue;
}

public closed record MacroStep {
    public Fin<string> Text
        => this switch {
            Assign { Option: var option, Value: var value } => (ScriptValue.Token(option), value.Text)
                .Apply(static (word, text) => $"_{word}={text}").As(),
            Literal { Value: var value } => value.Text,
            Pause => $"_{nameof(Pause)}",
            Enter => $"_{nameof(Enter)}",
        };

    public static Assign Of<TState, T>(Property<TState, T> property, T value) where TState : notnull where T : notnull => new(ScriptValue.OptionName(property), ScriptValue.Of(value));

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
        => toSeq(SuperEnumerable.TraverseDepthFirst(this, static macro => macro.Then.ToSeq()))
            .Traverse(static macro => macro.Phrase).As().Map(static phrases => string.Join(' ', phrases));

    private Fin<string> Phrase
        => (ScriptValue.Token(Command), Steps.Traverse(static step => step.Text).As())
            .Apply((command, steps) => string.Join(' ', (Entry.Prefix + (Scripted ? "_-" : "_") + command).Cons(steps))).As();

    public static Macro Of(CommandDefinition command, params Seq<MacroStep> steps) => new(command.EnglishName, steps) { Definition = command };

    public IO<Unit> Run(RhinoDoc doc, Option<string> display = default)
        => IO.lift(() => Text).Bind(text => FromMenu
            ? IO.lift(() =>
                from open in Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber), subject: doc.RuntimeSerialNumber)
                let serial = open.RuntimeSerialNumber
                from live in Fault.Unless(!open.IsClosing && !open.IsHeadless, RhinoReason.Unavailable, serial)
                from active in Fault.Unless(serial == RhinoDoc.ActiveDoc?.RuntimeSerialNumber, RhinoReason.Mismatched, serial)
                from accepted in Fault.Unless(RhinoApp.RunMenuScript(text), RhinoReason.Declined, Command)
                select unit).OnMainThread
            : Calls.Script(doc, text, display: display));
}

public sealed record Assignment<TState>(
    Property<TState> Property,
    MacroStep.Assign Step,
    string Effect,
    Func<TState, Fin<TState>> Apply,
    Func<TState, bool> Holds) where TState : notnull;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Assignment {
    extension<TState, T>(Property<TState, T> property) where TState : notnull where T : notnull {
        public Assignment<TState> To(T value)
            => new(
                property,
                MacroStep.Of(property, value),
                value is true ? property.Help.IfNone(property.Name) : $"{property.Name}: {Item.Named(unit, value).Name}",
                state => property.Written(state, value),
                state => property.Read(state) == Some(value));
    }
}

public static class Scripts {
    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => Calls.Of(PythonScript.Create).Bind(engine =>
            (IO.lift(() => {
                engine.SetupScriptContext(doc);
                variables.Iter(engine.SetVariable);
            }) >> IO.lift(() => call(engine)).Flatten())
            | @catch(static error => error.IsExceptional && !error.Is(Errors.Cancelled),
                error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error))))
            .OnMainThread;

    public static IO<Unit> RunFile(RhinoDoc doc, FilePath path)
        => new Macro("ScriptEditor", [new MacroStep.Literal(new ScriptValue.Named("Run")), new MacroStep.Literal(new ScriptValue.Quoted(path.To()))]) {
            Entry = MacroEntry.Input,
            Scripted = true,
        }.Run(doc);

    public static IO<(HashMap<string, Option<object>> Outputs, Seq<string> Warnings)> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, bool keepTree)
        => IO.lift(() => {
            object[] values = node.Evaluate(inputs.Map(static input => input.ValueUnsafe()), keepTree, out string[] warnings);
            return from outputs in Conversions.Required(values, subject: node.ComponentGuid)
                   from count in Fault.Unless(outputs.Length == node.OutputNames.Count, RhinoReason.Mismatched, (node.ComponentGuid, outputs.Length, node.OutputNames.Count))
                   from rows in Conversions.Unique(toSeq(node.OutputNames.Zip(outputs, static (name, value) => (Name: name, Value: Optional(value)))),
                       static row => row.Name, StringComparer.Ordinal)
                   select (toHashMap(rows.Map(static row => (row.Name, row.Value))), Conversions.Rows(warnings).Strict());
        });
}
