using Microsoft.CodeAnalysis.CSharp;
using Taraz.CSharp.Numerics;
using Xunit;

namespace Taraz.Tests.CSharp.Numerics;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SaturatingConversionTests : CSharpRuleTest<SaturatingConversionRule> {
    private static readonly ImmutableArray<(SyntaxKind Type, decimal Minimum, decimal Maximum)> s_ranges = [
        (SyntaxKind.SByteKeyword, sbyte.MinValue, sbyte.MaxValue),
        (SyntaxKind.ByteKeyword, byte.MinValue, byte.MaxValue),
        (SyntaxKind.ShortKeyword, short.MinValue, short.MaxValue),
        (SyntaxKind.UShortKeyword, ushort.MinValue, ushort.MaxValue),
        (SyntaxKind.IntKeyword, int.MinValue, int.MaxValue),
        (SyntaxKind.UIntKeyword, uint.MinValue, uint.MaxValue),
        (SyntaxKind.LongKeyword, long.MinValue, long.MaxValue),
        (SyntaxKind.ULongKeyword, ulong.MinValue, ulong.MaxValue),
    ];

    public static TheoryData<SyntaxKind, SyntaxKind> Narrowings
        => [..
            from source in s_ranges
            from target in s_ranges
            where source.Type != target.Type && source.Minimum <= target.Minimum && source.Maximum >= target.Maximum
            select (source.Type, target.Type)];

    [Theory]
    [MemberData(nameof(Narrowings))]
    public Task SaturationReplacesBothClampOverloadsOnlyWhenTheWholeTargetRangeSurvives(SyntaxKind source, SyntaxKind target) {
        string wide = SyntaxFacts.GetText(source);
        string narrow = SyntaxFacts.GetText(target);
        return VerifyCodeFixAsync(
            $$"""
            using System;

            internal static class Conversion {
                internal static {{narrow}} Bounded({{wide}} value) => {|TNET0608:({{narrow}})Math.Clamp(max: {{narrow}}.MaxValue, value: value, min: {{narrow}}.MinValue)|};
                internal static {{narrow}} Numeric({{wide}} value) => {|TNET0608:({{narrow}}){{wide}}.Clamp(value, {{narrow}}.MinValue, {{narrow}}.MaxValue)|};
                internal static {{narrow}} Reserved({{wide}} value) => ({{narrow}})Math.Clamp(value, {{narrow}}.MinValue, ({{narrow}})({{narrow}}.MaxValue - 1));
                internal static {{narrow}} Raised({{wide}} value) => ({{narrow}}){{wide}}.Clamp(value, ({{narrow}})({{narrow}}.MinValue + 1), {{narrow}}.MaxValue);
            }
            """,
            $$"""
            using System;

            internal static class Conversion {
                internal static {{narrow}} Bounded({{wide}} value) => {{narrow}}.CreateSaturating(value);
                internal static {{narrow}} Numeric({{wide}} value) => {{narrow}}.CreateSaturating(value);
                internal static {{narrow}} Reserved({{wide}} value) => ({{narrow}})Math.Clamp(value, {{narrow}}.MinValue, ({{narrow}})({{narrow}}.MaxValue - 1));
                internal static {{narrow}} Raised({{wide}} value) => ({{narrow}}){{wide}}.Clamp(value, ({{narrow}})({{narrow}}.MinValue + 1), {{narrow}}.MaxValue);
            }
            """);
    }
}
