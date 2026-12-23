using Taraz.CSharp.Thinktecture;
using Xunit;

namespace Taraz.Tests.CSharp.Thinktecture.KeyLookup;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SpanKeyLookupTests : CSharpRuleTest<SpanKeyLookupRule> {
    [Fact]
    public Task ReportsCopiesOnlyWhenTheGeneratedLookupUsesAnAlternateComparer()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
            """
        using System;
        using System.Collections.Generic;
        using Thinktecture;

        [SmartEnum<string>]
        internal sealed partial class Word {
            public static readonly Word One = new("one");
            public static readonly Word Empty = new("");
            public static bool TryGet(Span<char> key, out Word? item) => TryGet(string.Empty, out item);
        }

        [SmartEnum<string>(KeyMemberName = "Identifier")]
        [KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
        internal sealed partial class Exact {
            public static readonly Exact One = new("one");
        }

        [SmartEnum<string>]
        [KeyMemberEqualityComparer<Untrimmed, string>]
        internal sealed partial class Custom {
            public static readonly Custom One = new("one");
        }

        internal sealed class Untrimmed : IEqualityComparer<string>, IEqualityComparerAccessor<string> {
            public static IEqualityComparer<string> EqualityComparer { get; } = new Untrimmed();
            public bool Equals(string? left, string? right) => StringComparer.Ordinal.Equals(left?.Trim(), right?.Trim());
            public int GetHashCode(string value) => StringComparer.Ordinal.GetHashCode(value.Trim());
        }

        internal static class Reads {
            internal static Exact Required(Span<char> key) => Exact.Get(identifier: {|TNET1104:key.ToString()|});

            internal static bool Direct(ReadOnlySpan<char> key) => Word.TryGet(key, out _);
            internal static bool OtherOverload(Span<char> key) => Word.TryGet(key.ToString(), out var item) && item == Word.One;
            internal static bool CustomEquality(ReadOnlySpan<char> key) => Custom.TryGet(key.ToString(), out _);
            internal static bool OtherOwnership(ReadOnlySpan<char> key) => TryGet(key.ToString(), out _);
            internal static bool Written(System.Text.StringBuilder key) => Word.TryGet(key.ToString(), out _);
            private static bool TryGet(string key, out Word? item) => Word.TryGet(key, out item);
        }
        """);

    [Fact]
    public Task FixAllPreservesTheSliceAndTheGeneratedValidationOverload()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
            """
            using System;
            using Thinktecture;

            [SmartEnum<string>]
            internal sealed partial class Word {
                public static readonly Word One = new("one");
            }

            internal static class Reads {
                internal static Word Required(ReadOnlySpan<char> key) => Word.Get({|TNET1104:key.ToString()|});
                internal static bool Found(ReadOnlySpan<char> key) => Word.TryGet({|TNET1104:key[1..].ToString()|}, out _);
                internal static ValidationError? Read(ReadOnlySpan<char> key) => Word.Validate({|TNET1104:key.ToString()|}, provider: null, out _);
            }
            """,
            """
            using System;
            using Thinktecture;

            [SmartEnum<string>]
            internal sealed partial class Word {
                public static readonly Word One = new("one");
            }

            internal static class Reads {
                internal static Word Required(ReadOnlySpan<char> key) => Word.Get(key);
                internal static bool Found(ReadOnlySpan<char> key) => Word.TryGet(key[1..], out _);
                internal static ValidationError? Read(ReadOnlySpan<char> key) => Word.Validate(key, provider: null, out _);
            }
            """,
            fixAllIterations: 1);
}
