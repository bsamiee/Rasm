using System.ComponentModel;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Named settings of an operation, with the group they are offered in, where a measured value comes from and the other words people search by")]
public sealed record Preset<T>(string Key, string Title, T Value) where T : notnull {
    public Option<string> Family { get; init; }
    public Option<string> Source { get; init; }
    public Seq<string> Synonyms { get; init; }

    [Description("The same preset of something its value is a part of")]
    public Preset<TWhole> Map<TWhole>(Func<T, TWhole> whole) where TWhole : notnull => new(Key, Title, whole(Value)) { Family = Family, Source = Source, Synonyms = Synonyms };
}
