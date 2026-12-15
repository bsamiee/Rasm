using System.Collections.Generic;
using System.Globalization;
using System.Reflection;
using System.Text.Json;
using Jeffijoe.MessageFormat;
using SuperLinq;

namespace Rasm.UI.Interfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Messages(Func<CultureInfo, string, Option<string>> Pattern) {
    private const string Folder = "messages/";
    private const string Extension = ".json";

    private static readonly CultureInfo s_keys = CultureInfo.GetCultureInfo("en");
    private static readonly AtomHashMap<Assembly, Messages> s_read = AtomHashMap<Assembly, Messages>();
    private static readonly Messages s_library = Read(typeof(Messages).Assembly);

    public static Messages Of(Assembly assembly) => s_read.FindOrAdd(assembly, () => assembly == typeof(Messages).Assembly ? s_library : Read(assembly) | s_library);

    public static Messages operator |(Messages first, Messages then) => new((culture, text) => first.Pattern(culture, text) || then.Pattern(culture, text));

    public string Write(CultureInfo culture, string text, params Seq<(string Name, double Count)> counts)
        => MessageFormatter.Instance.FormatMessage(
            Pattern(culture, text).IfNone(text),
            counts.ToFrozenDictionary(static count => count.Name, static object? (count) => count.Count, StringComparer.Ordinal),
            culture);

    private static Messages Read(Assembly assembly) {
        FrozenDictionary<string, FrozenDictionary<string, string>> tables = assembly.GetManifestResourceNames()
            .Where(static name => name.StartsWith(Folder, StringComparison.Ordinal) && name.EndsWith(Extension, StringComparison.Ordinal))
            .ToFrozenDictionary(static name => name[Folder.Length..^Extension.Length], name => Table(assembly, name), StringComparer.OrdinalIgnoreCase);
        return new((culture, text) => toSeq(SuperEnumerable.Generate(culture, static held => held.Parent).TakeWhile(static held => !held.Equals(CultureInfo.InvariantCulture)).Append(s_keys))
            .Choose(held => Optional(tables.GetValueOrDefault(held.Name)))
            .Choose(table => Optional(table.GetValueOrDefault(text)))
            .Head);
    }

    private static FrozenDictionary<string, string> Table(Assembly assembly, string name) {
        using Stream? stream = assembly.GetManifestResourceStream(name);
        return Optional(stream)
            .Bind(static held => Optional(JsonSerializer.Deserialize<IReadOnlyDictionary<string, string>>(held)))
            .Map(static held => held.ToFrozenDictionary(StringComparer.Ordinal))
            .IfNone(FrozenDictionary<string, string>.Empty);
    }
}
