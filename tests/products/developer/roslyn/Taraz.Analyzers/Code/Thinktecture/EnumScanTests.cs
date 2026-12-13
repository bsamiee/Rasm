using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EnumScanTests : CSharpAnalyzerVerifier<EnumScanAnalyzer> {
    [Fact]
    public Task ReportsLookupsOnlyWithTheGeneratedKeyEquality() => VerifyThinktectureAnalyzerAsync(
        """
        using System;
        using System.Collections.Generic;
        using System.Linq;
        using Thinktecture;

        [SmartEnum<int>]
        internal sealed partial class Number {
            public static readonly Number One = new(1);
            public static readonly Number Two = new(2);
        }

        [SmartEnum<string>]
        internal sealed partial class Word {
            public static readonly Word One = new("one");
            public static readonly Word Two = new("two");
        }

        [KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
        [SmartEnum<string>]
        internal sealed partial class ExactWord {
            public static readonly ExactWord One = new("one");
            public static readonly ExactWord Two = new("two");
        }

        internal static class Reads {
            internal static Number? Numbered(int key) => {|#0:Number.Items.FirstOrDefault(item => item.Key == key)|};
            internal static Word? Folded(string key) =>
                {|#1:Word.Items.FirstOrDefault(item => string.Equals(item.Key, key, StringComparison.OrdinalIgnoreCase))|};
            internal static bool Known(string key) => {|#2:Word.Items.Any(item => StringComparer.OrdinalIgnoreCase.Equals(item.Key, key))|};
            internal static ExactWord? Exact(string key) => {|#3:ExactWord.Items.FirstOrDefault(item => item.Key == key)|};
            internal static Number? Equated(int key) => {|#4:Number.Items.FirstOrDefault(item => item.Key.Equals(key))|};

            internal static Word? CaseSensitive(string key) => Word.Items.FirstOrDefault(item => item.Key == key);
            internal static ExactWord? CaseInsensitive(string key) =>
                ExactWord.Items.FirstOrDefault(item => string.Equals(item.Key, key, StringComparison.OrdinalIgnoreCase));
            internal static bool Universal(int key) => Number.Items.All(item => item.Key == key);
            internal static IEnumerable<Number> Selected(int key) => Number.Items.Where(item => item.Key == key);
            internal static Number? Recomputed(Func<int> key) => Number.Items.FirstOrDefault(item => item.Key == key());
            internal static Number? Widened(long key) => Number.Items.FirstOrDefault(item => item.Key == key);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("FirstOrDefault", "Number"),
        Diagnostic().WithLocation(1).WithArguments("FirstOrDefault", "Word"),
        Diagnostic().WithLocation(2).WithArguments("Any", "Word"),
        Diagnostic().WithLocation(3).WithArguments("FirstOrDefault", "ExactWord"),
        Diagnostic().WithLocation(4).WithArguments("FirstOrDefault", "Number"));
}
