using System.Collections.Generic;

namespace Rasm.Drafting.Issues;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class RevisionAlphabet {
    public static readonly RevisionAlphabet Asme = new(symbols: "ABCDEFGHJKLMNPRTUVWY", maxLetters: 3);
    public static readonly RevisionAlphabet Iso = new(symbols: "ABCDEFGHJKLMNPQRSTUVWXYZ", maxLetters: 3);

    public string Symbols { get; }
    public int MaxLetters { get; }
    public int Count => Capacity(Symbols.Length, MaxLetters, 0);

    private static int Capacity(int radix, int remaining, int total)
        => remaining <= 0 ? total : Capacity(radix, remaining - 1, (total + 1) * radix);
}

[ComplexValueObject(SkipToString = true)]
[ValidationError<DraftingReason>]
public sealed partial class RevisionIndex : IComparable<RevisionIndex> {
    public RevisionAlphabet Alphabet { get; }
    public int Ordinal { get; }

    public static Fin<RevisionIndex> First(RevisionAlphabet alphabet) => Validated(alphabet, 1);

    [MethodShape]
    public static Fin<RevisionIndex> Validated(RevisionAlphabet alphabet, int ordinal) => TryCreate(alphabet, ordinal, out RevisionIndex? index, out DraftingReason? fault) ? index : fault;

    static partial void ValidateFactoryArguments(ref DraftingReason? validationError, ref RevisionAlphabet alphabet, ref int ordinal)
        => validationError = ordinal >= 1 && ordinal <= alphabet.Count ? null : new DraftingReason.RevisionOrdinal(alphabet, ordinal);

    public static Fin<RevisionIndex> FromLetters(RevisionAlphabet alphabet, string text)
        => text.Length >= 1 && text.Length <= alphabet.MaxLetters
            && ParseOrdinal(alphabet.Symbols.AsSpan(), text.AsSpan(), 0, 0) is > 0 and var ordinal
                ? Validated(alphabet, ordinal)
                : new DraftingReason.RevisionLetters(alphabet, text);

    private static int ParseOrdinal(ReadOnlySpan<char> symbols, ReadOnlySpan<char> text, int index, int ordinal)
        => index == text.Length ? ordinal
        : symbols.IndexOf(char.ToUpperInvariant(text[index])) is >= 0 and var digit
            ? ParseOrdinal(symbols, text, index + 1, ordinal * symbols.Length + digit + 1)
            : 0;

    public Fin<RevisionIndex> Next() => Advance(1);
    public Fin<RevisionIndex> Previous() => Advance(-1);

    public Fin<RevisionIndex> Advance(int steps) => Validated(Alphabet, int.CreateSaturating((long)Ordinal + steps));

    public int CompareTo(RevisionIndex? other)
        => other is null ? 1
        : ReferenceEquals(Alphabet, other.Alphabet) ? Ordinal.CompareTo(other.Ordinal)
        : string.CompareOrdinal(Alphabet.Symbols, other.Alphabet.Symbols) is var alphabet and not 0 ? alphabet
        : Ordinal.CompareTo(other.Ordinal);

    public static bool operator <(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) < 0;
    public static bool operator <=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) <= 0;
    public static bool operator >(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) > 0;
    public static bool operator >=(RevisionIndex? left, RevisionIndex? right) => Comparer<RevisionIndex>.Default.Compare(left, right) >= 0;

    public override string ToString() => Format(Alphabet.Symbols, Ordinal);

    private static string Format(string symbols, int remaining)
        => int.DivRem(remaining - 1, symbols.Length) switch {
            ( > 0 and var next, var letter) => Format(symbols, next) + symbols[letter],
            (_, var letter) => symbols[letter].ToString(),
        };
}
