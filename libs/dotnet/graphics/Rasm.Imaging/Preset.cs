
namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Preset<T>(string Key, string Title, T Value) where T : notnull {
    public Option<string> Family { get; init; }
    public Option<string> Source { get; init; }
    public Seq<string> Synonyms { get; init; }

    public Preset<TWhole> Map<TWhole>(Func<T, TWhole> whole) where TWhole : notnull => new(Key, Title, whole(Value)) { Family = Family, Source = Source, Synonyms = Synonyms };
}
