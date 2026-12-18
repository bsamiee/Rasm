using Taraz.CSharp.Thinktecture;
using Xunit;

namespace Taraz.Tests.CSharp.Thinktecture.KeyLookup;

public sealed class EnumScanTests {
    [Fact]
    public Task ReportsLookupsOnlyWithTheGeneratedKeyEquality()
        => new CSharpCodeFixTest<EnumScanRule, CSharpCodeFix> {
            TestCode = """
        using System;
        using System.Collections.Generic;
        using System.Linq;
        using LanguageExt;
        using Thinktecture;
        using static LanguageExt.Prelude;

        [SmartEnum<int>]
        internal sealed partial class Number {
            internal int Group => Key % 2;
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

        internal sealed class Cursor {
            private int _index;
            internal int Current => ++_index;
            internal int this[int index] => index + ++_index;
        }

        internal static class Reads {
            internal static bool Moving(Cursor cursor) => Number.Items.Any(item => item.Key == cursor.Current);
            internal static bool Indexed(Cursor cursor) => Number.Items.Any(item => item.Key == cursor[0]);
            internal static Number? Numbered(int key) => {|TRZ1108:Number.Items.FirstOrDefault(item => item.Key == key)|};
            internal static Word? Folded(string key) =>
                {|TRZ1108:Word.Items.FirstOrDefault(item => string.Equals(comparisonType: StringComparison.OrdinalIgnoreCase, a: item.Key, b: key))|};
            internal static bool Known(string key) => {|TRZ1108:Word.Items.Any(item => StringComparer.OrdinalIgnoreCase.Equals(item.Key, key))|};
            internal static ExactWord? Exact(string key) => {|TRZ1108:ExactWord.Items.FirstOrDefault(item => item.Key == key)|};
            internal static Number? Equated(int key) => {|TRZ1108:Number.Items.FirstOrDefault(item => item.Key.Equals(key))|};
            internal static Number? Filtered(int key) => {|TRZ1108:Number.Items.Where(item => item.Key == key).FirstOrDefault()|};
            internal static bool FilteredMembership(int key) => {|TRZ1108:Number.Items.Where(item => ((IConvertible<int>)item).ToValue() == key).Any()|};
            internal static Option<Number> Sequence(int key) => {|TRZ1108:toSeq(Number.Items).Find(item => item.Key == key)|};

            internal static Word? CaseSensitive(string key) => Word.Items.FirstOrDefault(item => item.Key == key);
            internal static ExactWord? CaseInsensitive(string key) =>
                ExactWord.Items.FirstOrDefault(item => string.Equals(item.Key, key, StringComparison.OrdinalIgnoreCase));
            internal static Number? ByGroup(int group) => Number.Items.FirstOrDefault(item => item.Group == group);
            internal static bool Universal(int key) => Number.Items.All(item => item.Key == key);
            internal static IEnumerable<Number> Selected(int key) => Number.Items.Where(item => item.Key == key);
            internal static Number? Recomputed(Func<int> key) => Number.Items.FirstOrDefault(item => item.Key == key());
            internal static Number? Widened(long key) => Number.Items.FirstOrDefault(item => item.Key == key);
            internal static Number? FilteredTwice(int key) => Number.Items.Where(item => item.Key == key).FirstOrDefault(item => item == Number.Two);
            internal static Number? Defaulted(int key) => Number.Items.Where(item => item.Key == key).FirstOrDefault(Number.One);
            internal static bool DistinctScan(int key) => Number.Items.Where(item => item.Key == key).Distinct().Any();
        }
        """,
            Generators = MetadataReferences.Generators,
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task TheRequiredLookupAndTheMembershipTestKeepDifferentFailureBehavior()
        => new CSharpCodeFixTest<EnumScanRule, CSharpCodeFix> {
            Generators = MetadataReferences.Generators,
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
                internal static Number Required(int key) => {|TRZ1108:Number.Items.First(item => item.Key == key)|};
                internal static bool Known(int key) => {|TRZ1108:Number.Items.Any(item => item.Key == key)|};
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
        }.RunAsync(TestContext.Current.CancellationToken);
}
