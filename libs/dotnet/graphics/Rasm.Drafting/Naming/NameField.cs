using System.Buffers;
using System.ComponentModel;
using System.Globalization;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NameRefusal(Option<NameField> Field, string Found, DraftingReason Reason) {
    internal Fault<DraftingReason> In(string text) => Fault.Of(Reason, Field.Map(field => $"{field.Key} '{Found}' in {text}").IfNone($"'{Found}' in {text}"));
}

public sealed record NameField(string Key, string Characters, int MinWidth = 1, Option<int> MaxWidth = default, bool Required = true) {
    [Description("Least number the field takes, which makes it the sequence a series counts by")]
    public Option<int> FirstNumber { get; init; }

    [Description("Codes a value opens with and what they mean, in the order names sort. Any value goes where there are none")]
    public Seq<(string Code, string Meaning)> Codes { get; init; }

    public Option<Clause> Source { get; init; }

    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);

    public Option<int> Rank(ReadOnlySpan<char> value) => Rank(value, allowed: null);

    internal Option<int> Rank(ReadOnlySpan<char> value, SearchValues<char>? allowed)
        => (Fits(value.Length) && !(allowed is null ? value.ContainsAnyExcept(Characters) : value.ContainsAnyExcept(allowed)), FirstNumber.IsSome, Codes.IsEmpty) switch {
            (false, _, _) => None,
            (true, true, _) => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber.IfNone(0) ? Some(number) : None,
            (true, false, true) => Some(0),
            (true, false, false) => Listed(value, 0),
        };

    private Option<int> Listed(ReadOnlySpan<char> value, int at)
        => at == Codes.Count ? None : value.StartsWith(Codes[at].Code, StringComparison.Ordinal) ? Some(at) : Listed(value, at + 1);

    internal Option<DraftingReason> Refusal(ReadOnlySpan<char> value)
        => (Fits(value.Length), value.ContainsAnyExcept(Characters), FirstNumber.IsSome, Rank(value).IsSome) switch {
            (false, _, _, _) => DraftingReason.Width,
            (true, true, _, _) => DraftingReason.Characters,
            (true, false, true, false) => DraftingReason.Range,
            (true, false, false, false) => DraftingReason.Unlisted,
            (true, false, _, true) => None,
        };
}
