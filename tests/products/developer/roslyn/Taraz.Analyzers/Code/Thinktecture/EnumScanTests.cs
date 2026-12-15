using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class EnumScanTests : CSharpCodeFixVerifier<EnumScanRule> {
    [Fact]
    public Task ReportsLookupsOnlyWithTheGeneratedKeyEquality() => VerifyThinktectureAnalyzerAsync(
        """
        using System;
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;
        using Thinktecture;
        using static LanguageExt.Prelude;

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
                {|#1:Word.Items.FirstOrDefault(item => string.Equals(comparisonType: StringComparison.OrdinalIgnoreCase, a: item.Key, b: key))|};
            internal static bool Known(string key) => {|#2:Word.Items.Any(item => StringComparer.OrdinalIgnoreCase.Equals(item.Key, key))|};
            internal static ExactWord? Exact(string key) => {|#3:ExactWord.Items.FirstOrDefault(item => item.Key == key)|};
            internal static Number? Equated(int key) => {|#4:Number.Items.FirstOrDefault(item => item.Key.Equals(key))|};
            internal static Number? Filtered(int key) => {|#5:Number.Items.Where(item => item.Key == key).FirstOrDefault()|};
            internal static bool FilteredMembership(int key) => {|#6:Number.Items.Where(item => ((IConvertible<int>)item).ToValue() == key).Any()|};
            internal static Option<Number> Sequence(int key) => {|#7:toSeq(Number.Items).Find(item => item.Key == key)|};

            internal static Word? CaseSensitive(string key) => Word.Items.FirstOrDefault(item => item.Key == key);
            internal static ExactWord? CaseInsensitive(string key) =>
                ExactWord.Items.FirstOrDefault(item => string.Equals(item.Key, key, StringComparison.OrdinalIgnoreCase));
            internal static bool Universal(int key) => Number.Items.All(item => item.Key == key);
            internal static IEnumerable<Number> Selected(int key) => Number.Items.Where(item => item.Key == key);
            internal static Number? Recomputed(Func<int> key) => Number.Items.FirstOrDefault(item => item.Key == key());
            internal static Number? Widened(long key) => Number.Items.FirstOrDefault(item => item.Key == key);
            internal static Number? FilteredTwice(int key) => Number.Items.Where(item => item.Key == key).FirstOrDefault(item => item == Number.Two);
            internal static Number? Defaulted(int key) => Number.Items.Where(item => item.Key == key).FirstOrDefault(Number.One);
            internal static bool DistinctScan(int key) => Number.Items.Where(item => item.Key == key).Distinct().Any();
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("FirstOrDefault", "Number"),
        Diagnostic().WithLocation(1).WithArguments("FirstOrDefault", "Word"),
        Diagnostic().WithLocation(2).WithArguments("Any", "Word"),
        Diagnostic().WithLocation(3).WithArguments("FirstOrDefault", "ExactWord"),
        Diagnostic().WithLocation(4).WithArguments("FirstOrDefault", "Number"),
        Diagnostic().WithLocation(5).WithArguments("FirstOrDefault", "Number"),
        Diagnostic().WithLocation(6).WithArguments("Any", "Number"),
        Diagnostic().WithLocation(7).WithArguments("Find", "Number"));

    [Fact]
    public Task WritesTheGeneratedLookupForARequiredOrPresentKey() => VerifyAsync(new() {
        Generators = AdditionalMetadataReferences.Generators,
        TestCode =
            """
            using System.Linq;
            using Thinktecture;

            [SmartEnum<int>]
            internal sealed partial class Number {
                public static readonly Number One = new(1);
                public static readonly Number Two = new(2);
            }

            internal static class Reads {
                internal static Number Required(int key) => {|#0:Number.Items.First(item => item.Key == key)|};
                internal static bool Known(int key) => {|#1:Number.Items.Any(item => item.Key == key)|};
            }
            """,
        FixedCode =
            """
            using System.Linq;
            using Thinktecture;

            [SmartEnum<int>]
            internal sealed partial class Number {
                public static readonly Number One = new(1);
                public static readonly Number Two = new(2);
            }

            internal static class Reads {
                internal static Number Required(int key) => Number.Get(key);
                internal static bool Known(int key) => Number.TryGet(key, out _);
            }
            """,
    }, Diagnostic().WithLocation(0).WithArguments("First", "Number"), Diagnostic().WithLocation(1).WithArguments("Any", "Number"));
}
