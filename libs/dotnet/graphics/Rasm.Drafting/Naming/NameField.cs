using System.Buffers;
using System.Globalization;

namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FieldRole {
    Code,
    Designator,
    Sequence,
}

public sealed record NameRefusal(Option<NameField> Field, string Found, DraftingReason Reason) {
    internal Fault<DraftingReason> In(string text) => Fault.Of(Reason, Field.Map(field => $"{field.Key} '{Found}' in {text}").IfNone($"'{Found}' in {text}"));
}

public sealed record NameField(string Key, string Characters, int MinWidth = 1, Option<int> MaxWidth = default, bool Required = true, FieldRole Role = FieldRole.Code) {
    private static readonly FrozenDictionary<char, int> s_disciplines = Discipline.Items.Index().ToFrozenDictionary(static row => row.Item.Key[0], static row => row.Index);

    public int FirstNumber { get; init; }

    public bool Fits(int length) => length >= MinWidth && MaxWidth.ForAll(max => length <= max);

    public Option<int> Rank(ReadOnlySpan<char> value) => Rank(value, allowed: null);

    internal Option<int> Rank(ReadOnlySpan<char> value, SearchValues<char>? allowed)
        => !Fits(value.Length) || (allowed is null ? value.ContainsAnyExcept(Characters) : value.ContainsAnyExcept(allowed)) ? None : Role switch {
            FieldRole.Code => Some(0),
            FieldRole.Designator => value is [var letter, ..] && s_disciplines.TryGetValue(letter, out int rank) ? Some(rank) : None,
            FieldRole.Sequence => int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number >= FirstNumber ? Some(number) : None,
        };

    internal Option<DraftingReason> Refusal(ReadOnlySpan<char> value)
        => (Fits(value.Length), value.ContainsAnyExcept(Characters), Role, Rank(value).IsSome) switch {
            (false, _, _, _) => DraftingReason.Width,
            (true, true, _, _) => DraftingReason.Characters,
            (true, false, FieldRole.Designator, false) => DraftingReason.Unlisted,
            (true, false, FieldRole.Sequence, false) => DraftingReason.Range,
            _ => None,
        };

    internal int CompareTo(NameField other)
        => string.CompareOrdinal(Key, other.Key) is var key and not 0 ? key
        : (MinWidth, MaxWidth, Required, Role, FirstNumber).CompareTo((other.MinWidth, other.MaxWidth, other.Required, other.Role, other.FirstNumber)) is var bounds and not 0
            ? bounds : string.CompareOrdinal(Characters, other.Characters);
}
