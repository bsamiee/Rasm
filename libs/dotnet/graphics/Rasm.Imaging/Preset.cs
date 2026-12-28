using System.ComponentModel;
using Rasm.Editing.Properties;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PresetChoices {
    extension<T>(Seq<Preset<T>> presets) where T : notnull {
        [Description("Values to choose between, with the one in use and any other among them")]
        public Seq<T> Offered(params Seq<T> held) => (presets.Map(static preset => preset.Value) + held).Distinct();

        [Description("Title of the preset a value is, None for the one that does nothing, or the name of its type for any other")]
        public string Titled(T value, Option<T> idle = default)
            => (presets.Find(preset => preset.Value.Equals(value)).Map(static preset => preset.Title) || idle.Filter(held => held.Equals(value)).Map(static _ => nameof(None)))
                .IfNone(static () => StateShape.Worded(typeof(T).Name));
    }
}
