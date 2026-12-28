using System.ComponentModel;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Named settings of an operation, with where a measured value comes from and the other words people search by")]
public sealed record Preset<T>(string Key, string Title, T Value) where T : notnull {
    public Option<string> Source { get; init; }
    public Seq<string> Synonyms { get; init; }
}
