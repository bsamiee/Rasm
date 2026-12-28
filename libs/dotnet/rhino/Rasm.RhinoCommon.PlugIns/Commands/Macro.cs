using System.ComponentModel;
using System.Globalization;
using System.Text;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.Storage.Files;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.NodeInCode;
using Rhino.Runtime;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.PlugIns.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MacroEntry {
    public static readonly MacroEntry Cancelling = new("! ");
    public static readonly MacroEntry Nested = new("'");
    public static readonly MacroEntry Input = new("");

    public string Prefix { get; }
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
internal sealed partial class ScriptWord {
    public static ScriptWord Yes { get; } = new(nameof(Yes));
    public static ScriptWord No { get; } = new(nameof(No));
    public static ScriptWord None { get; } = new(nameof(None));

    public static Fin<ScriptWord> Validated(string value) => TryCreate(value, out ScriptWord? word, out Fault<RhinoReason>? fault) ? word : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = Stripped(value) switch {
            "" => (Fault.Of(RhinoReason.Invalid, value), value),
            var word => (default(Fault<RhinoReason>?), word),
        };

    private static string Stripped(string raw) => string.Concat(raw.EnumerateRunes().Where(static rune => Rune.IsLetterOrDigit(rune) || rune.Value == '_'));

    // --- [OPTIONS]

    internal static Fin<LocalizeStringPair> OptionName(string english, params Seq<string> said) => Paired(isValue: false, english, [english, .. said]);

    [Description("The word a macro writes for the property, with the translation its caption has in a panel")]
    internal static Fin<LocalizeStringPair> OptionName<TState>(Property<TState> property) where TState : notnull
        => Paired(isValue: false, Named(property), property.Name, Named(property));

    [Description("The word of a choice, with the translation of what it is called in a panel")]
    internal static Fin<LocalizeStringPair> OptionValue(string english, params Seq<string> said) => Paired(isValue: true, english, [english, .. said]);

    internal static string Option<TState>(Property<TState> property) where TState : notnull
        => OptionName(property).Map(static pair => pair.English).IfFail(_ => Named(property));

    internal static Fin<string> Token(string word)
        => Fault.Unless(word.Length > 0 && string.Equals(Stripped(word), word, StringComparison.Ordinal), RhinoReason.Unqualified, word).Map(_ => word);

    [Description("A translation the command line cannot take leaves the English word")]
    private static Fin<LocalizeStringPair> Paired(bool isValue, string english, params Seq<string> said)
        => HostUtils.RunningInRhino
            ? said.Choose(LocalText.Translated).Add(english)
                .Choose(local => Optional(RhinoGet.StringToCommandOptionName(english, local))
                    .Filter(pair => Seq(pair.English, pair.Local).ForAll(isValue ? CommandLineOption.IsValidOptionValueName : CommandLineOption.IsValidOptionName))).Head
                .ToFin(Fault.Of(RhinoReason.Invalid, english))
            : Validated(english).Map(static string (word) => word).Bind(word => Fault.Unless(isValue || !Rune.IsDigit(Rune.GetRuneAt(word, 0)), RhinoReason.Invalid, english)
                .Map(_ => new LocalizeStringPair(word, word)));

    private static string Named<TState>(Property<TState> property) where TState : notnull
        => (property.Key is Key.Path { Segments: [.., var last] } ? last : property.Key) switch {
            Key.Named { Name: var name } => name,
            (Key.Ordinal or Key.Position or Key.Slot or Key.Path) and var key => key.Identifier,
        };
}

internal sealed record BaseQuantity(double Value);

internal readonly union ScriptValue(ScriptWord, string, double, Point3d, BaseQuantity) {
    public override string ToString() => Text().IfFail(static error => error.Message);

    internal Fin<string> Text(Option<Notation> notation = default)
        => this switch {
            ScriptWord word => $"_{word}",
            string text => Calls.Quoted($"{text}"),
            double number => Numeral(number),
            BaseQuantity { Value: var value } => notation.Match(
                Some: held => held switch {
                    Notation.Spatial { Power: 1 } => Numeral(value).Map(static text => $"{text}m"),
                    Notation.Spatial => Numeral(value),
                    Notation.Number or Notation.Angle or Notation.Time or Notation.Physical => Numeral(held.Shown(value, default)),
                },
                None: () => Numeral(value)),
            Point3d point => Fault.Unless(point.IsValid, RhinoReason.OutOfRange, point)
                .Map(_ => string.Create(CultureInfo.InvariantCulture, $"w{point.X},{point.Y},{point.Z}")),
            null => Fault.Of(RhinoReason.Missing, nameof(ScriptValue)),
        };

    private static Fin<string> Numeral(double number) => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number).Map(_ => number.ToString(CultureInfo.InvariantCulture));

    // --- [ENCODING]

    internal static ScriptValue Of<T>(T value) where T : notnull
        => ((value, StateShape.Of<T>()) switch {
            (bool flag, StateShape.Value) => Some<ScriptValue>(flag ? ScriptWord.Yes : ScriptWord.No),
            (Point3d point, _) => Some<ScriptValue>(point),
            (_, StateShape.Maybe { Inner: var inner }) => Some(inner.Read(new MaybeValue(value))),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value)).Bind(static item => Worded(item.Identifier)),
            (_, StateShape.Cases) => Worded(value.GetType().Name),
            (_, StateShape.Value) => Domain.Number(value).Map<ScriptValue>(static number => number),
            (_, StateShape.Record or StateShape.Sequence or StateShape.Mapping) => Option<ScriptValue>.None,
        }).IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{value}"));

    internal ScriptValue Based => this is double number ? new BaseQuantity(number) : this;

    internal Option<string> Word => this is ScriptWord word ? Some<string>(word) : None;

    private static Option<ScriptValue> Worded(string name) => ScriptWord.Validated(name).ToOption().Map<ScriptValue>(static word => word);

    private sealed record MaybeValue(object Value) : IShapeReader<ScriptValue> {
        public ScriptValue Read<TInner>() where TInner : notnull
            => Value switch {
                Option<TInner> option => option.Match<ScriptValue>(Some: Of, None: static () => ScriptWord.None),
                TInner inner => Of(inner),
                _ => ScriptWord.None,
            };
    }

    // --- [DECODING]

    internal Fin<Option<T>> Decoded<T>(Domain<T> domain, Option<T> current, string option) where T : notnull {
        Notation notation = domain.EffectiveScale.Notation;
        Fault<RhinoReason> refused = Fault.Of(RhinoReason.Invalid, (option, this));
        return (PromptOptions.Offered(domain).Strict(), this, domain) switch {
            ( { IsEmpty: false } items, _, _) => Offered(items, this is BaseQuantity { Value: var based } ? based : this).ToFin(refused).Map(static item => Some(item)),
            (_, string path, Domain<T>.File { Rules: var rules }) => Fits(rules, option, path).Map(_ => Typed<T>(path)),
            (_, BaseQuantity { Value: var based }, _) => domain.Decoded(current, based).Map(static made => Some(made)),
            (_, double, _) when notation is Notation.Spatial => Option<T>.None,
            (_, double number, _) => domain.Decoded(current, notation.Based(number, default)).Map(static made => Some(made)),
            (_, string text, _) when Typed<T>(text) is { IsSome: true } held => held,
            (_, Point3d point, _) when Typed<T>(point) is { IsSome: true } held => held,
            _ when typeof(T) == typeof(string) || Domain.Numbered(current, 0d).IsSome => refused,
            _ => Option<T>.None,
        };
    }

    private static Option<T> Offered<T>(Seq<T> items, ScriptValue value) where T : notnull => items.Find(item => Equals(Of(item).Value, value.Value));

    private static Option<T> Typed<T>(object value) => value is T held ? Some(held) : None;

    internal static Fin<Unit> Fits(FileRules rules, string option, string path)
        => Fault.Unless(
            rules.Choice == FileChoice.Folder || rules.Kinds.IsEmpty || (Path.GetExtension(path).TrimStart('.') is { Length: > 0 } extension
                && rules.Kinds.Bind(static kind => kind.Extensions).Exists(allowed => StringComparer.OrdinalIgnoreCase.Equals(allowed.TrimStart('.'), extension))),
            RhinoReason.Invalid, (option, path))
            .MapFail(fault => Error.New(LocalText.Of("“{0}” must end in {1}", Path.GetFileName(path), string.Join(", ", rules.Kinds.Bind(static kind => kind.Extensions))).Local, fault));
}

public sealed record MacroStep {
    public static MacroStep Enter { get; } = Word(nameof(Enter));
    public static MacroStep Pause { get; } = Word(nameof(Pause));
    public static MacroStep MultiPause { get; } = Word(nameof(MultiPause));

    internal Option<string> Option { get; }
    internal ScriptValue Value { get; }

    [Description("The value of a property as it was given, which finds its choice where two share a word")]
    internal Option<object> Given { get; private init; }

    private MacroStep(Option<string> option, ScriptValue value) => (Option, Value) = (option, value);

    internal Fin<string> Text
        => Option.Match(
            Some: name => (ScriptWord.Token(name), Value.Text()).Apply(static (option, value) => $"_{option}={value}").As(),
            None: () => Value.Text());

    public static MacroStep Word(string name) => new(None, ScriptWord.Create(name));

    public static MacroStep Of<T>(T value) where T : notnull => new(None, ScriptValue.Of(value));

    public static MacroStep Of<T>(string option, T value) where T : notnull => new(option, ScriptValue.Of(value));

    public static MacroStep Of<TState, T>(Property<TState, T> property, T value) where TState : notnull where T : notnull
        => new(ScriptWord.Option(property), ScriptValue.Of(value).Based) { Given = Some<object>(value) };

    public static implicit operator MacroStep(string text) => new(None, text);

    public static implicit operator MacroStep(double number) => new(None, number);

    public static implicit operator MacroStep(Point3d point) => new(None, point);
}

public sealed record Macro(string Command, Seq<MacroStep> Steps = default) {
    public MacroEntry Entry { get; init; } = MacroEntry.Cancelling;
    public bool Scripted { get; init; }
    public Option<Macro> Then { get; init; }
    public Option<CommandDefinition> Definition { get; private init; }

    public Seq<Macro> Chain => toSeq(SuperEnumerable.TraverseDepthFirst(this, static macro => macro.Then.ToSeq())).Strict();

    public Fin<string> Text => Chain.Traverse(static macro => macro.Phrase).As().Map(static phrases => string.Join(' ', phrases));

    private Fin<string> Phrase
        => (ScriptWord.Token(Command), Definition.Match(
                Some: command => command.Written(Steps),
                None: () => Steps.Traverse(static step => step.Text).As()))
            .Apply((command, steps) => string.Join(' ', (Entry.Prefix + (Scripted ? "_-" : "_") + command).Cons(steps))).As();

    public static Macro Of(CommandDefinition command, params Seq<MacroStep> steps) => new(command.EnglishName, steps) { Definition = command };

    public IO<Unit> Run(RhinoDoc doc, bool fromMenu = false, Option<string> display = default, bool echo = false)
        => from text in IO.lift(() => Text)
           from open in RhinoCommands.OpenDocument(doc)
           from accepted in fromMenu ? RhinoCommands.RunFromMenu(open, text) : Calls.Script(open, text, echo, display)
           select unit;

    public IO<Unit> Completed(RhinoDoc doc, Option<string> display = default, bool echo = false)
        => RhinoCommands.Completed(doc, this, display, echo).Bind(result => IO.lift(result.ToFin(Command)));

    // --- [KEYS]

    public IO<bool> OfferAlias(string alias, bool instant = false) => Offered(alias, AppSettings.Alias(alias), text => (text, instant));

    public IO<bool> OfferShortcut(KeyboardKey key, ModifierKey modifier = ModifierKey.None) => Offered($"{modifier} {key}", AppSettings.Shortcut(key, modifier), identity);

    private IO<bool> Offered<T>(string name, Preference<Option<T>> setting, Func<string, T> entry) where T : notnull
        => from text in IO.lift(() => Text)
           from offer in IO.lift(() => SettingsNode.Current.Map(node => Preference.Stored<string>(node.Child(nameof(Offered)), new Key.Named(name))))
           from earlier in offer.Read
           from held in setting.Read
           let free = earlier.IsNone && held.IsNone
           from written in when(free, setting.Write(Some(entry(text)))).As()
           from kept in when(earlier.IsNone, offer.Write(Some(text))).As()
           select free;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scripts {
    public static IO<T> Python<T>(RhinoDoc doc, HashMap<string, object?> variables, Func<PythonScript, IO<T>> call)
        => (from open in RhinoCommands.OpenDocument(doc, includeHeadless: true)
            from named in IO.lift(variables.Keys.ToSeq().Traverse(static name => Fault.Unless(!string.IsNullOrWhiteSpace(name), RhinoReason.Unqualified, name)).As())
            from engine in Calls.Of(PythonScript.Create)
            from result in (IO.lift(() => {
                engine.SetupScriptContext(open);
                variables.Iter(engine.SetVariable);
            }) >> IO.lift(() => call(engine)).Flatten())
                | @catch(static error => error.IsExceptional && RhinoResults.NotCancelled(error),
                    error => IO.fail<T>(Fault.Of(RhinoReason.Raised, engine.GetStackTraceFromException(error.ToException()), inner: error)))
            select result).OnMainThread;

    public static IO<Unit> RunFile(RhinoDoc doc, FilePath path)
        => new Macro("ScriptEditor", [MacroStep.Word("Run"), path.To()]) { Entry = MacroEntry.Input, Scripted = true }.Run(doc);

    extension(ComponentFunctionInfo node) {
        public IO<(Seq<(string Name, Option<object> Value)> Outputs, Seq<string> Warnings)> Evaluated(Seq<Option<object>> inputs, bool keepTree = false)
            => IO.lift(() =>
                from fitted in Fault.Unless(inputs.Count <= node.InputNames.Count, RhinoReason.OutOfRange, (node.ComponentGuid, inputs.Count, node.InputNames.Count))
                from arguments in toSeq(node.InputNames).Map((name, index) => (Name: name, Index: index, Value: inputs.At(index).Flatten()))
                    .Traverse(input => Fault.Unless(input.Value.IsSome || node.InputsOptional.ElementAtOrDefault(input.Index),
                        RhinoReason.Missing, (node.ComponentGuid, input.Name), input.Index).Map(_ => input.Value)).As()
                from results in Results(node, arguments, keepTree)
                select results);
    }

    private static Fin<(Seq<(string Name, Option<object> Value)> Outputs, Seq<string> Warnings)> Results(ComponentFunctionInfo node, Seq<Option<object>> arguments, bool keepTree) {
        object?[]? values = node.Evaluate(arguments.Map(static argument => argument.ValueUnsafe()).ToArray(), keepTree, out string[]? messages);
        Seq<string> warnings = Conversions.Rows(messages).Filter(static warning => !string.IsNullOrWhiteSpace(warning)).Strict();
        return from outputs in Optional(values).ToFin(warnings.IsEmpty
                   ? Fault.Of(RhinoReason.Declined, node.ComponentGuid)
                   : Fault.Of(RhinoReason.Declined, node.ComponentGuid, inner: Error.Many(warnings.Map(Error.New))))
               from count in Fault.Unless(outputs.Length == node.OutputNames.Count, RhinoReason.Mismatched, (node.ComponentGuid, outputs.Length, node.OutputNames.Count))
               select (toSeq(node.OutputNames.Zip(outputs, static (name, value) => (Name: name, Value: Optional(value)))).Strict(), warnings);
    }
}
