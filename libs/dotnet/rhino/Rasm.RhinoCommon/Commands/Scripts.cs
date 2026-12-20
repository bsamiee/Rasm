using System.Globalization;
using System.Text;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Interfaces;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.NodeInCode;
using Rhino.Runtime;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

public enum NodeTree {
    Flattened,
    Preserved,
}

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
    public static Named Absent { get; } = new("None");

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

    public static Fin<LocalizeStringPair> Word(string english, Option<string> local = default) => Word(english, local.IfNone(english), isValue: false);

    public static Fin<LocalizeStringPair> ValueWord(string english, Option<string> local = default) => Word(english, local.IfNone(english), isValue: true);

    private static Fin<LocalizeStringPair> Word(string english, string local, bool isValue) {
        Func<string, bool> valid = isValue ? CommandLineOption.IsValidOptionValueName : CommandLineOption.IsValidOptionName;
        return HostUtils.RunningInRhino
            ? Optional(RhinoGet.StringToCommandOptionName(english, local)).Filter(pair => valid(pair.English) && valid(pair.Local)).ToFin(Fault.Of(RhinoReason.Invalid, english))
            : (Sanitized(english, isValue), Sanitized(local, isValue)).Apply(static (en, loc) => new LocalizeStringPair(en, loc)).As();
    }

    public static Fin<LocalizeStringPair> OptionWord(string english) => Word(english, HostUtils.RunningInRhino ? Some(LocalText.Option(english).Local) : None);

    public static Fin<LocalizeStringPair> OptionWord<TState>(Property<TState> property) where TState : notnull => OptionWord(RawOptionName(property));

    internal static string OptionName<TState>(Property<TState> property) where TState : notnull {
        string raw = RawOptionName(property);
        return Word(raw).Map(static pair => pair.English).IfFail(raw);
    }

    private static string RawOptionName<TState>(Property<TState> property) where TState : notnull {
        Key key = property.Key is Key.Path { Segments: [.., var last] } ? last : property.Key;
        return key switch {
            Key.Named { Name: var name } => name,
            Key.Ordinal or Key.Position or Key.Slot or Key.Path => key.Identifier,
        };
    }

    private static Fin<string> Sanitized(string raw, bool allowLeadingDigit) {
        string cleaned = string.Concat(raw.EnumerateRunes().Where(static rune => Rune.IsLetterOrDigit(rune) || rune.Value == '_'));
        return cleaned.EnumerateRunes().FirstOrDefault() is { Value: > 0 } first
            && (allowLeadingDigit || Rune.IsLetter(first) || first.Value == '_')
            ? cleaned
            : Fault.Of(RhinoReason.Invalid, raw);
    }

    public static ScriptValue Of<T>(T value) where T : notnull
        => ((value, StateShape.Of<T>()) switch {
            (bool flag, StateShape.Value) => Some(flag ? On : Off),
            (_, StateShape.Maybe { Inner: var inner }) => Some(inner.Read(new MaybeValue(value))),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value)).Map(static ScriptValue (item) => new Named(item.Identifier)),
            (_, StateShape.Cases) => Some<ScriptValue>(new Case(value.GetType())),
            (_, StateShape.Value) => Domain.Number(value).Map(static ScriptValue (number) => new Number(number)),
            (_, StateShape.Record or StateShape.Sequence or StateShape.Mapping) => Option<ScriptValue>.None,
        }).IfNone(() => new Quoted(string.Create(CultureInfo.InvariantCulture, $"{value}")));

    private sealed record MaybeValue(object Value) : IShapeReader<ScriptValue> {
        public ScriptValue Read<TInner>() where TInner : notnull
            => Value switch {
                Option<TInner> option => option.Match(Some: Of, None: static () => Absent),
                TInner inner => Of(inner),
                _ => Absent,
            };
    }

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

    internal Fin<string> AcceptedBy(Option<CommandProperties> options)
        => this is Assign assign
            ? from properties in options.ToFin(Fault.Of(RhinoReason.Missing, assign.Option))
              from option in properties.Resolve(assign.Option)
              from text in Text
              from accepted in option.Grammar.Matches(assign.Option, assign.Value)
              select text
            : Text;

    public static Assign Of<TState, T>(Property<TState, T> property, T value) where TState : notnull where T : notnull
        => new(ScriptValue.OptionName(property), ScriptValue.Of(value));

    public static Assign Absent<TState, T>(Property<TState, Option<T>> property) where TState : notnull where T : notnull
        => new(ScriptValue.OptionName(property), ScriptValue.Absent);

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

    public Seq<Macro> Chain => toSeq(SuperEnumerable.TraverseDepthFirst(this, static macro => macro.Then.ToSeq())).Strict();

    public Fin<string> Text => Render(static macro => macro.Phrase());

    public Fin<string> Admit() => Render(static macro => macro.Phrase(macro.Definition));

    private Fin<string> Render(Func<Macro, Fin<string>> phrase)
        => Chain.Traverse(phrase).As().Map(static phrases => string.Join(' ', phrases));

    private Fin<string> Phrase(Option<CommandDefinition> definition = default) {
        Option<CommandProperties> options = definition.Bind(static command => command.Input.Properties);
        return options.Traverse(static properties => properties.Validate()).As()
            .Bind(_ => (ScriptValue.Token(Command), Steps.Traverse(step => definition.IsSome ? step.AcceptedBy(options) : step.Text).As())
                .Apply((command, steps) => string.Join(' ', (Entry.Prefix + (Scripted ? "_-" : "_") + command).Cons(steps))).As());
    }

    public static Macro Of(CommandDefinition command, params Seq<MacroStep> steps) => new(command.EnglishName, steps) { Definition = command };

    public IO<Unit> Run(RhinoDoc doc, Option<string> display = default) => CommandInvocation.Admit(doc, this, display);

    public IO<InvocationOutcome> Invoke(RhinoDoc doc, Option<string> display = default, bool echo = false) => CommandInvocation.Invoke(doc, this, display, echo);
}

public sealed record Assignment<TState>(
    Property<TState> Property,
    MacroStep.Assign Step,
    string Effect,
    Func<TState, Fin<TState>> Apply,
    Func<TState, bool> Holds) where TState : notnull;

public sealed record NodePort(int Index, Option<string> Name, Option<string> Description, Option<string> TypeName, bool Optional);

public sealed record NodeOutput(int Index, Option<string> Name, Option<string> Description, Option<string> TypeName, Option<object> Value, NodeTree Tree);

public sealed record NodeEvaluation(Guid ComponentId, NodeTree Tree, Seq<NodeOutput> Outputs, Seq<string> Warnings) {
    public Option<NodeOutput> Port(int index) => index < 0 ? None : Outputs.At(index);

    public Seq<NodeOutput> Named(string name)
        => Outputs.Filter(output => output.Name.Exists(held => string.Equals(held, name, StringComparison.Ordinal))).Strict();

    public Fin<HashMap<string, Option<object>>> ByName
        => Outputs.Traverse(static output => output.Name
                .ToFin(Fault.Of(RhinoReason.Missing, output.Index, output.Index))
                .Map(name => (Name: name, output.Value))).As()
            .Bind(static named => Conversions.Unique(named, static row => row.Name, StringComparer.Ordinal))
            .Map(static rows => toHashMap(rows));
}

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
        => (from open in CommandInvocation.OpenDocument(doc, includeHeadless: true)
            from named in IO.lift(variables.Keys.ToSeq().Traverse(static name => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Unqualified, name)).As())
            from engine in Calls.Of(PythonScript.Create)
            from result in (IO.lift(() => {
                engine.SetupScriptContext(open);
                variables.Iter(engine.SetVariable);
            }) >> IO.lift(() => call(engine)).Flatten())
                | @catch(static error => error.IsExceptional && !error.Is(Errors.Cancelled),
                    error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
            select result).OnMainThread;

    public static IO<Unit> RunFile(RhinoDoc doc, FilePath path)
        => new Macro("ScriptEditor", [new MacroStep.Literal(new ScriptValue.Named("Run")), new MacroStep.Literal(new ScriptValue.Quoted(path.To()))]) {
            Entry = MacroEntry.Input,
            Scripted = true,
        }.Run(doc);

    public static Seq<NodePort> Inputs(ComponentFunctionInfo node)
        => toSeq(node.InputNames).Map((name, index) => new NodePort(index, Conversions.Present(name),
            Conversions.Present(node.InputDescriptions.ElementAtOrDefault(index)), Conversions.Present(node.InputTypeNames.ElementAtOrDefault(index)),
            node.InputsOptional.ElementAtOrDefault(index))).Strict();

    public static IO<NodeEvaluation> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, NodeTree tree = NodeTree.Flattened)
        => IO.lift(() =>
            from mode in Conversions.Known(tree)
            let ports = Inputs(node)
            from fitted in Fault.Unless(inputs.Count <= ports.Count, RhinoReason.OutOfRange, (node.ComponentGuid, inputs.Count, ports.Count))
            from arguments in ports.Traverse(port => {
                Option<object> value = inputs.At(port.Index).Flatten();
                return Fault.Unless(port.Optional || value.IsSome, RhinoReason.Missing, (node.ComponentGuid, port.Name), port.Index).Map(_ => value);
            }).As()
            from results in Evaluated(node, arguments, mode)
            select results);

    private static Fin<NodeEvaluation> Evaluated(ComponentFunctionInfo node, Seq<Option<object>> arguments, NodeTree mode) {
        object?[]? values = node.Evaluate(arguments.Map(static argument => argument.ValueUnsafe()).ToArray(), mode is NodeTree.Preserved, out string[]? messages);
        Seq<string> warnings = Conversions.Rows(messages).Filter(static warning => !string.IsNullOrWhiteSpace(warning)).Strict();
        return from outputs in Optional(values).ToFin(warnings.IsEmpty
                   ? Fault.Of(RhinoReason.Declined, node.ComponentGuid)
                   : Fault.Of(RhinoReason.Declined, node.ComponentGuid, inner: Error.Many(warnings.Map(Error.New))))
               from count in Fault.Unless(outputs.Length == node.OutputNames.Count, RhinoReason.Mismatched, (node.ComponentGuid, outputs.Length, node.OutputNames.Count))
               select new NodeEvaluation(node.ComponentGuid, mode, toSeq(outputs).Map((value, index) => new NodeOutput(
                   index, Conversions.Present(node.OutputNames[index]), Conversions.Present(node.OutputDescriptions.ElementAtOrDefault(index)),
                   Conversions.Present(node.OutputTypeNames.ElementAtOrDefault(index)), Optional(value), mode)).Strict(), warnings);
    }
}
