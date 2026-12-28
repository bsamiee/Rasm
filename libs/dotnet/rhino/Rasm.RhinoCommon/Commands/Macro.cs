using System.Globalization;
using System.Text;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Input;
using Rhino.Input.Custom;
using Rhino.Runtime;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MacroEntry {
    public static readonly MacroEntry Cancelling = new("! ");
    public static readonly MacroEntry Nested = new("'");
    public static readonly MacroEntry Input = new("");

    public string Prefix { get; }
}

public enum CommandPending {
    Queued,
    Chained,
    Paused,
    Unknown,
    NotBegun,
    Running,
}

[ValueObject<string>]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class ScriptWord {
    public static ScriptWord Yes { get; } = new(nameof(Yes));
    public static ScriptWord No { get; } = new(nameof(No));
    public static ScriptWord None { get; } = new(nameof(None));
    public static ScriptWord Enter { get; } = new(nameof(Enter));
    public static ScriptWord Pause { get; } = new(nameof(Pause));
    public static ScriptWord MultiPause { get; } = new(nameof(MultiPause));

    public static Fin<ScriptWord> Validated(string value) => TryCreate(value, out ScriptWord? word, out Fault<RhinoReason>? fault) ? word : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => (validationError, value) = Stripped(value) switch {
            "" => (Fault.Of(RhinoReason.Invalid, value), value),
            var word => (default(Fault<RhinoReason>?), word),
        };

    private static string Stripped(string raw) => string.Concat(raw.EnumerateRunes().Where(static rune => Rune.IsLetterOrDigit(rune) || rune.Value == '_'));

    // --- [OPTIONS]

    public static Fin<LocalizeStringPair> OptionName(string english)
        => Paired(english, HostUtils.RunningInRhino ? LocalText.Option(english).Local : english, isValue: false);

    internal static Fin<LocalizeStringPair> OptionName<TState>(Property<TState> property) where TState : notnull => OptionName(Named(property));

    internal static Fin<LocalizeStringPair> OptionValue(string english, string local) => Paired(english, local, isValue: true);

    internal static string Option<TState>(Property<TState> property) where TState : notnull {
        string raw = Named(property);
        return Paired(raw, raw, isValue: false).Map(static pair => pair.English).IfFail(raw);
    }

    internal static Fin<string> Token(string word)
        => Fault.Unless(word.Length > 0 && string.Equals(Stripped(word), word, StringComparison.Ordinal), RhinoReason.Unqualified, word).Map(_ => word);

    private static Fin<LocalizeStringPair> Paired(string english, string local, bool isValue) {
        Func<string, bool> valid = isValue ? CommandLineOption.IsValidOptionValueName : CommandLineOption.IsValidOptionName;
        return HostUtils.RunningInRhino
            ? Optional(RhinoGet.StringToCommandOptionName(english, local)).Filter(pair => valid(pair.English) && valid(pair.Local)).ToFin(Fault.Of(RhinoReason.Invalid, english))
            : (Portable(english), Portable(local)).Apply(static (first, second) => new LocalizeStringPair(first, second)).As();

        Fin<string> Portable(string raw)
            => Validated(raw).Map(static string (word) => word).Bind(word => Fault.Unless(isValue || !Rune.IsDigit(Rune.GetRuneAt(word, 0)), RhinoReason.Invalid, raw).Map(_ => word));
    }

    private static string Named<TState>(Property<TState> property) where TState : notnull
        => (property.Key is Key.Path { Segments: [.., var last] } ? last : property.Key) switch {
            Key.Named { Name: var name } => name,
            Key key => key.Identifier,
        };
}

public readonly union ScriptValue(ScriptWord, string, double, Point3d) {
    public override string ToString() => Text.IfFail(static error => error.Message);

    internal Fin<string> Text
        => this switch {
            ScriptWord word => $"_{word}",
            string text => Calls.Quoted($"{text}"),
            double number => Fault.Unless(double.IsFinite(number), RhinoReason.OutOfRange, number).Map(_ => number.ToString(CultureInfo.InvariantCulture)),
            Point3d point => Fault.Unless(point.IsValid, RhinoReason.OutOfRange, point)
                .Map(_ => string.Create(CultureInfo.InvariantCulture, $"w{point.X},{point.Y},{point.Z}")),
            null => Fault.Of(RhinoReason.Missing, nameof(ScriptValue)),
        };

    public static ScriptValue Of<T>(T value) where T : notnull
        => ((value, StateShape.Of<T>()) switch {
            (bool flag, StateShape.Value) => Some<ScriptValue>(flag ? ScriptWord.Yes : ScriptWord.No),
            (_, StateShape.Maybe { Inner: var inner }) => Some(inner.Read(new MaybeValue(value))),
            (_, StateShape.Choice { Items: var items }) => items.Find(item => Equals(item.Item, value)).Bind(static item => Worded(item.Identifier)),
            (_, StateShape.Cases cases) => cases.Unmarshal(value).Bind(row => cases.Variants.At(row.Index)).Bind(static held => Worded(held.Identifier)),
            (_, StateShape.Value) => Domain.Number(value).Map<ScriptValue>(static number => number),
            (_, StateShape.Record or StateShape.Sequence or StateShape.Mapping) => Option<ScriptValue>.None,
        }).IfNone(() => string.Create(CultureInfo.InvariantCulture, $"{value}"));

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
}

public sealed record MacroStep(Option<string> Option, ScriptValue Value) {
    internal Fin<string> Text
        => Option.Match(
            Some: name => (ScriptWord.Token(name), Value.Text).Apply(static (option, value) => $"_{option}={value}").As(),
            None: () => Value.Text);

    public static MacroStep Of<TState, T>(Property<TState, T> property, T value) where TState : notnull where T : notnull
        => new(ScriptWord.Option(property), ScriptValue.Of(value));

    public static implicit operator MacroStep(ScriptWord word) => new(None, word);

    public static implicit operator MacroStep(string text) => new(None, text);

    public static implicit operator MacroStep(double number) => new(None, number);

    public static implicit operator MacroStep(Point3d point) => new(None, point);

    public static implicit operator MacroStep(ScriptValue value) => new(None, value);
}

public sealed record Macro(string Command, Seq<MacroStep> Steps) {
    public MacroEntry Entry { get; init; } = MacroEntry.Cancelling;
    public bool Scripted { get; init; }
    public Option<Macro> Then { get; init; }
    public Option<CommandDefinition> Definition { get; private init; }

    public Seq<Macro> Chain => toSeq(SuperEnumerable.TraverseDepthFirst(this, static macro => macro.Then.ToSeq())).Strict();

    public Fin<string> Text => Chain.Traverse(static macro => macro.Phrase).As().Map(static phrases => string.Join(' ', phrases));

    private Fin<string> Phrase
        => (Definition.Traverse(command => command.Accepts(Steps)).As(), ScriptWord.Token(Command), Steps.Traverse(static step => step.Text).As())
            .Apply((_, command, steps) => string.Join(' ', (Entry.Prefix + (Scripted ? "_-" : "_") + command).Cons(steps))).As();

    public static Macro Of(CommandDefinition command, params Seq<MacroStep> steps) => new(command.EnglishName, steps) { Definition = command };

    public IO<Unit> Run(RhinoDoc doc, bool fromMenu = false, Option<string> display = default, bool echo = false)
        => from text in IO.lift(() => Text)
           from open in CommandInvocation.OpenDocument(doc)
           from accepted in fromMenu ? CommandInvocation.RunFromMenu(open, text) : Calls.Script(open, text, echo, display)
           select unit;

    public IO<Unit> Completed(RhinoDoc doc, Option<string> display = default, bool echo = false)
        => CommandInvocation.Completed(doc, this, display, echo).Bind(result => IO.lift(result.ToFin(Command)));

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

public sealed record Assignment<TState>(
    Property<TState> Property,
    MacroStep Step,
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
