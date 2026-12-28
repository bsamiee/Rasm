using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Jeffijoe.MessageFormat;
using Jeffijoe.MessageFormat.Formatting;
using Jeffijoe.MessageFormat.Formatting.Formatters;
using Jeffijoe.MessageFormat.Parsing;
using SuperLinq;

namespace Rasm.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union MessageValue(double, int, long, string, DateTimeOffset);

public sealed partial record Messages(Func<CultureInfo, string, Option<string>> Pattern) : Monoid<Messages> {
    private sealed class Formatter : IMessageFormatter {
        public sealed record Template((string Before, FormatterRequest Request)[] Parts, string End) {
            public Option<string> Literal => Parts.Length is 0 ? Some(End) : None;
        }

        private static readonly PatternParser s_parser = new();
        private static readonly FormatterLibrary s_formats = [];
        private static readonly MessageFormatter s_literals = new(useCache: false);
        private static readonly ICache<string, Template> s_templates = new ConcurrentLruBuilder<string, Template>()
            .WithKeyComparer(StringComparer.Ordinal).WithAtomicGetOrAdd().Build();

        CustomValueFormatter? IMessageFormatter.CustomValueFormatter => null;

        public static Template Parsed(string pattern) => s_templates.GetOrAdd(pattern, static text => {
            IFormatterRequestCollection requests = s_parser.Parse(new StringBuilder(text));
            return new Template([.. requests.Select((request, index) => (
                Decode(text[(index is 0 ? 0 : requests[index - 1].SourceLiteral.EndIndex + 1)..request.SourceLiteral.StartIndex]), request))],
                Decode(text[(requests.Count is 0 ? 0 : requests[^1].SourceLiteral.EndIndex + 1)..]));
        });

        string IMessageFormatter.FormatMessage(string pattern, IReadOnlyDictionary<string, object?> argsMap, CultureInfo? culture) {
            Template template = Parsed(pattern);
            CultureInfo language = culture ?? CultureInfo.CurrentCulture;
            return string.Concat(template.Parts.SelectMany(part => new[] { part.Before, Formatted(part.Request, argsMap, language) }).Append(template.End));
        }

        private string Formatted(FormatterRequest request, IReadOnlyDictionary<string, object?> arguments, CultureInfo culture) {
            IFormatter format = s_formats.GetFormatter(request);
            string rendered = arguments.TryGetValue(request.Variable, out object? value) || !format.VariableMustExist
                ? format.Format(culture, request, arguments, value, this)
                : throw new VariableNotFoundException(request.Variable);
            return value is not string && format is BaseValueFormatter or VariableFormatter ? culture.WithDigits(rendered) : rendered;
        }

        private static string Decode(string literal)
            => literal.Contains('\'', StringComparison.Ordinal) ? s_literals.FormatMessage(literal, FrozenDictionary<string, object?>.Empty, CultureInfo.InvariantCulture) : literal;
    }

    public static Messages Empty { get; } = new(static (_, _) => None);

    private static readonly ConditionalWeakTable<Assembly, Messages> s_catalogs = [];
    private static readonly ConditionalWeakTable<CultureInfo, CultureInfo[]> s_cultures = [];
    private static readonly Messages s_library = Read(typeof(Messages).Assembly);
    private static readonly IMessageFormatter s_formatter = new Formatter();

    public static Messages Of(Assembly assembly) => s_catalogs.GetValue(assembly, static held => held == typeof(Messages).Assembly ? s_library : Read(held) | s_library);

    [Description("Languages an assembly has words of its own in")]
    public static Seq<CultureInfo> Languages(Assembly assembly)
        => toSeq(assembly.GetManifestResourceNames().Select(static name => Resource.Match(name)).Where(static match => match.Success)
            .Select(static match => CultureInfo.GetCultureInfo(match.Groups["culture"].Value)).Distinct()).Strict();

    public Messages Combine(Messages rhs) => this | rhs;

    public static Messages operator |(Messages first, Messages then)
        => ReferenceEquals(first, Empty) ? then
            : ReferenceEquals(then, Empty) || ReferenceEquals(first, then) ? first
            : new((culture, text) => first.Pattern(culture, text) || then.Pattern(culture, text));

    public Messages Scoped(string prefix) => new((culture, text) => Pattern(culture, $"{prefix}.{text}"));

    public Option<string> Resolve(CultureInfo culture, string text) => Matched(culture, text).Map(static hit => hit.Pattern);

    public string Localized(CultureInfo culture, string text, string? fallback = null)
        => Resolve(culture, text).Bind(static pattern => IsPlain(pattern) ? Some(pattern) : Formatter.Parsed(pattern).Literal).IfNone(fallback ?? text);

    public string Write(CultureInfo culture, string text, params Seq<(string Name, MessageValue Value)> arguments) {
        (CultureInfo language, string pattern) = Matched(culture, text).IfNone((culture, text));
        return IsPlain(pattern) ? pattern : s_formatter.FormatMessage(pattern,
            arguments.IsEmpty ? FrozenDictionary<string, object?>.Empty
                : arguments.Rev().DistinctBy(static argument => argument.Name, StringComparer.Ordinal)
                    .ToDictionary(static argument => argument.Name, static object? ((string Name, MessageValue Value) argument) => argument.Value.Value, StringComparer.Ordinal),
            language.Equals(CultureInfo.InvariantCulture)
                || string.Equals(language.TwoLetterISOLanguageName, culture.TwoLetterISOLanguageName, StringComparison.Ordinal) ? culture
                : new CultureInfo(language.Name, useUserOverride: false) { NumberFormat = culture.NumberFormat, DateTimeFormat = culture.DateTimeFormat });
    }

    private static bool IsPlain(string pattern) => pattern.AsSpan().IndexOfAny('{', '}', '\'') < 0;

    private Option<(CultureInfo Language, string Pattern)> Matched(CultureInfo culture, string text)
        => toSeq(s_cultures.GetValue(culture, static target => [.. SuperEnumerable.Generate(target.Parent, static held => held.Parent)
            .TakeWhile(static held => !held.Equals(CultureInfo.InvariantCulture)).Prepend(target)
            .Append(CultureInfo.GetCultureInfo("en")).Append(CultureInfo.InvariantCulture).Distinct()]))
            .Choose(language => Pattern(language, text).Map(pattern => (language, Pattern: pattern))).Head;

    [GeneratedRegex(@"(?:^|[./])messages[./](?<culture>[\w-]+)\.json$", RegexOptions.CultureInvariant)]
    private static partial Regex Resource { get; }

    private static Messages Read(Assembly assembly) {
        FrozenDictionary<string, FrozenDictionary<string, string?>> catalogs = assembly.GetManifestResourceNames()
            .Select(static name => (Name: name, Match: Resource.Match(name))).Where(static entry => entry.Match.Success)
            .GroupBy(static entry => entry.Match.Groups["culture"].Value, StringComparer.OrdinalIgnoreCase)
            .ToFrozenDictionary(static group => group.Key, group => group.SelectMany(entry => Entries(entry.Name))
                .DistinctBy(static entry => entry.Name, StringComparer.Ordinal)
                .ToFrozenDictionary(static entry => entry.Name, static entry => entry.Value, StringComparer.Ordinal), StringComparer.OrdinalIgnoreCase);
        return catalogs.Count is 0 ? Empty
            : new((culture, text) => Optional(catalogs.GetValueOrDefault(culture.Name)).Bind(catalog => Optional(catalog.GetValueOrDefault(text))));

        (string Name, string? Value)[] Entries(string name) {
            using Stream? stream = assembly.GetManifestResourceStream(name);
            using JsonDocument? document = stream is null ? null : JsonDocument.Parse(stream);
            return document is null || document.RootElement.ValueKind is JsonValueKind.Null ? []
                : [.. document.RootElement.EnumerateObject().Reverse().Select(static entry => (entry.Name, entry.Value.GetString()))];
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class NativeDigits {
    private static readonly string[] s_plain = NumberFormatInfo.InvariantInfo.NativeDigits;

    extension(CultureInfo culture) {
        [Description("Writes a number or a date in the digits of the culture, as ۳ for 3. The runtime takes its separators from a culture and never its digits")]
        public string Figure(IFormattable value, string? format = null) => culture.WithDigits(value.ToString(format, culture));

        [Description("Puts the digits of the culture in place of plain ones")]
        public string WithDigits(string text) {
            string[] digits = culture.NumberFormat.NativeDigits;
            return digits.AsSpan().SequenceEqual(s_plain) ? text
                : string.Concat(text.Select(character => char.IsAsciiDigit(character) ? digits[character - '0'] : char.ToString(character)));
        }
    }
}
