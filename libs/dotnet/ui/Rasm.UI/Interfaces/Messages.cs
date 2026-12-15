using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Text.Json;
using System.Text.RegularExpressions;
using Jeffijoe.MessageFormat;
using Rasm.UI.Rendering;
using SuperLinq;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed partial record Messages(Func<CultureInfo, string, Option<string>> Pattern) {

    // --- [READING]

    private static readonly CultureInfo s_keys = CultureInfo.GetCultureInfo("en");
    private static readonly AtomHashMap<Assembly, Messages> s_read = AtomHashMap<Assembly, Messages>();
    private static readonly Messages s_library = Read(typeof(Messages).Assembly);

    public static Messages Of(Assembly assembly) => s_read.FindOrAdd(assembly, () => assembly == typeof(Messages).Assembly ? s_library : Read(assembly) | s_library);

    public static Messages operator |(Messages first, Messages then) => new((culture, text) => first.Pattern(culture, text) || then.Pattern(culture, text));

    [GeneratedRegex(@"(?:^|[./])messages[./](?<culture>[\w-]+)\.json$", RegexOptions.CultureInvariant)]
    private static partial Regex Resource();

    private static Messages Read(Assembly assembly) {
        FrozenDictionary<string, FrozenDictionary<string, string>> tables = toSeq(assembly.GetManifestResourceNames())
            .Choose(static name => Resource().Match(name) switch {
                { Success: true } found => Some((Name: name, Culture: found.Groups["culture"].Value)),
                _ => None,
            })
            .ToFrozenDictionary(
                static held => held.Culture,
                held => Optional(assembly.GetManifestResourceStream(held.Name))
                    .Bind(static stream => stream.Using(static owned => Optional(JsonSerializer.Deserialize<Dictionary<string, string>>(owned))))
                    .Map(static words => words.ToFrozenDictionary(StringComparer.Ordinal))
                    .IfNone(FrozenDictionary<string, string>.Empty),
                StringComparer.OrdinalIgnoreCase);
        return new((culture, text) => Optional(tables.GetValueOrDefault(culture.Name)).Bind(table => Optional(table.GetValueOrDefault(text))));
    }

    // --- [WRITING]

    public string Write(CultureInfo culture, string text, params Seq<(string Name, double Count)> counts)
        => MessageFormatter.Instance.FormatMessage(
            toSeq(SuperEnumerable.Generate(culture, static held => held.Parent).TakeWhile(static held => !held.Equals(CultureInfo.InvariantCulture)).Append(s_keys))
                .Choose(held => Pattern(held, text))
                .Head
                .IfNone(text),
            counts.ToDictionary(static count => count.Name, static object? (count) => count.Count, StringComparer.Ordinal),
            culture);
}
