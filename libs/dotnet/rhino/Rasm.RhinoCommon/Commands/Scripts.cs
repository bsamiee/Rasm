using System.Collections.Generic;
using System.Globalization;
using System.Text;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Interfaces;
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
    public static ScriptValue Absent { get; } = new Named("None");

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

    public static Fin<LocalizeStringPair> Word(string english, Option<string> local = default) {
        string localized = local.IfNone(english);
        return HostUtils.RunningInRhino
            ? Optional(RhinoGet.StringToCommandOptionName(english, localized))
                .Filter(static pair => CommandLineOption.IsValidOptionName(pair.English) && CommandLineOption.IsValidOptionName(pair.Local))
                .ToFin(Fault.Of(RhinoReason.Invalid, english))
            : (Sanitized(english, allowLeadingDigit: false), Sanitized(localized, allowLeadingDigit: false))
                .Apply(static (en, loc) => new LocalizeStringPair(en, loc)).As();
    }

    public static Fin<LocalizeStringPair> ValueWord(string english, Option<string> local = default) {
        string localized = local.IfNone(english);
        return HostUtils.RunningInRhino
            ? Optional(RhinoGet.StringToCommandOptionName(english, localized))
                .Filter(static pair => CommandLineOption.IsValidOptionValueName(pair.English) && CommandLineOption.IsValidOptionValueName(pair.Local))
                .ToFin(Fault.Of(RhinoReason.Invalid, english))
            : (Sanitized(english, allowLeadingDigit: true), Sanitized(localized, allowLeadingDigit: true))
                .Apply(static (en, loc) => new LocalizeStringPair(en, loc)).As();
    }

    internal static Fin<LocalizeStringPair> OptionWord<TState>(Property<TState> property) where TState : notnull {
        string raw = RawOptionName(property);
        Option<string> localized = HostUtils.RunningInRhino ? Some(LocalText.Option(raw).Local) : None;
        return Word(raw, localized);
    }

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

    public Fin<string> Text => Chain.Traverse(static macro => macro.Phrase).As().Map(static phrases => string.Join(' ', phrases));

    public Fin<string> Admit() => Chain.Traverse(static macro => macro.Admitted()).As().Map(static phrases => string.Join(' ', phrases));

    private Fin<string> Phrase
        => (ScriptValue.Token(Command), Steps.Traverse(static step => step.Text).As())
            .Apply((command, steps) => string.Join(' ', (Entry.Prefix + (Scripted ? "_-" : "_") + command).Cons(steps))).As();

    private Fin<string> Admitted()
        => from defined in Definition.Traverse(command =>
               from valid in command.Input.Properties.Traverse(static properties => properties.Validate()).As()
               from steps in Steps.Traverse(command.Accepts).As()
               select unit).As()
           from phrase in Phrase
           select phrase;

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

public sealed record NodePort(int Index, string Name, string Description, string TypeName, bool Optional);

public sealed record NodeOutput(int Index, string Name, string Description, string TypeName, Option<object> Value, NodeTree Tree);

public sealed record NodeEvaluation(Guid ComponentId, NodeTree Tree, Seq<NodeOutput> Outputs, Seq<string> Warnings) {
    public Option<NodeOutput> Port(int index) => Outputs.At(index);

    public Seq<NodeOutput> Named(string name) => Outputs.Filter(output => string.Equals(output.Name, name, StringComparison.Ordinal)).Strict();

    public Fin<HashMap<string, Option<object>>> ByName
        => Conversions.Unique(Outputs, static output => output.Name, StringComparer.Ordinal)
            .Map(static rows => toHashMap(rows.Map(static row => (row.Name, row.Value))));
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
        => (from open in IO.lift(() =>
                from live in Conversions.Required(RhinoDoc.FromRuntimeSerialNumber(doc.RuntimeSerialNumber), subject: doc.RuntimeSerialNumber)
                from active in Fault.Unless(!live.IsClosing, RhinoReason.Unavailable, live.RuntimeSerialNumber)
                from named in variables.Keys.ToSeq().Traverse(static name => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Unqualified, name)).As()
                select live)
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

    public static Seq<NodePort> Inputs(ComponentFunctionInfo node) {
        IReadOnlyList<string> names = node.InputNames;
        IReadOnlyList<string> descriptions = node.InputDescriptions;
        IReadOnlyList<string> types = node.InputTypeNames;
        IReadOnlyList<bool> optionals = node.InputsOptional;
        return toSeq(Enumerable.Range(0, names.Count)).Map(index => new NodePort(
            index,
            names[index] ?? string.Empty,
            index < descriptions.Count ? descriptions[index] ?? string.Empty : string.Empty,
            index < types.Count ? types[index] ?? string.Empty : string.Empty,
            index < optionals.Count && optionals[index])).Strict();
    }

    public static IO<NodeEvaluation> Evaluate(ComponentFunctionInfo node, Seq<Option<object>> inputs, NodeTree tree = NodeTree.Flattened)
        => IO.lift(() =>
            from mode in Conversions.Known(tree)
            let ports = Inputs(node)
            from fitted in Fault.Unless(inputs.Count <= ports.Count, RhinoReason.OutOfRange, (node.ComponentGuid, inputs.Count, ports.Count))
            from prepared in ports.Traverse(port => inputs.At(port.Index).Flatten().Match<Fin<NodeArgument>>(
                Some: static value => new NodeArgument.Provided(value),
                None: () => port.Optional
                    ? new NodeArgument.Omitted()
                    : Fault.Of(RhinoReason.Missing, (node.ComponentGuid, port.Name), port.Index))).As()
            let arguments = prepared.Map(static arg => arg switch {
                NodeArgument.Provided { Value: var value } => value,
                NodeArgument.Omitted => (object?)null,
            }).ToArray()
            let evaluated = Ran(node, arguments, mode)
            let warnings = Conversions.Rows(evaluated.Warnings).Filter(static warning => !string.IsNullOrWhiteSpace(warning)).Strict()
            from outputs in Optional(evaluated.Values).ToFin(warnings.IsEmpty
                ? Fault.Of(RhinoReason.Declined, node.ComponentGuid)
                : Fault.Of(RhinoReason.Declined, node.ComponentGuid, inner: Error.Many(warnings.Map(Error.New))))
            let names = node.OutputNames
            let descriptions = node.OutputDescriptions
            let types = node.OutputTypeNames
            from count in Fault.Unless(outputs.Length == names.Count, RhinoReason.Mismatched, (node.ComponentGuid, outputs.Length, names.Count))
            select new NodeEvaluation(
                node.ComponentGuid,
                mode,
                toSeq(Enumerable.Range(0, outputs.Length)).Map(index => new NodeOutput(
                    index,
                    names[index] ?? string.Empty,
                    index < descriptions.Count ? descriptions[index] ?? string.Empty : string.Empty,
                    index < types.Count ? types[index] ?? string.Empty : string.Empty,
                    Optional(outputs[index]),
                    mode)).Strict(),
                warnings));

    private static (object?[]? Values, string[]? Warnings) Ran(ComponentFunctionInfo node, object?[] arguments, NodeTree tree) {
        object?[]? values = node.Evaluate(arguments, tree is NodeTree.Preserved, out string[]? warnings);
        return (values, warnings);
    }

    private closed record NodeArgument {
        public sealed record Provided(object Value) : NodeArgument;

        public sealed record Omitted : NodeArgument;
    }
}
