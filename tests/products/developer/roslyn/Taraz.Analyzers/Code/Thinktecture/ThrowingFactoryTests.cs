using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ThrowingFactoryTests : CSharpAnalyzerVerifier<ThrowingFactoryRule> {
    [Fact]
    public Task ReportsGeneratedThrowingFactoriesOnCallerData() => VerifyThinktectureAnalyzerAsync(
        """
        using LanguageExt;
        using Thinktecture;
        using static LanguageExt.Prelude;

        [ComplexValueObject]
        internal sealed partial class Progress {
            internal long Done { get; }

            internal long Total { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref long done, ref long total) =>
                validationError = total > 0 && done <= total ? null : new ValidationError("progress is out of range");
        }

        [ValueObject<int>(CreateFactoryMethodName = "Make")]
        internal sealed partial class CustomAmount {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int value) =>
                validationError = value >= 0 ? null : new ValidationError("negative");
        }

        [ValueObject<int>]
        internal sealed partial class UnvalidatedTag;

        [ValueObject<int>(SkipFactoryMethods = true)]
        internal sealed partial class Saturated {
            internal static Saturated Create(int value) => new(int.Max(value, 0));
            internal static ValidationError? Validate(int value, out Saturated result) {
                result = Create(value);
                return null;
            }
            internal static int ValidateFactoryArguments(string text) => int.Parse(text, System.Globalization.CultureInfo.InvariantCulture);
        }

        internal sealed class Meter(long total) {
            internal static readonly Seq<Progress> Units;

            static Meter() {
                Seq<int> range = Seq(0, 1);
                Units = range.Map(x => Progress.Create(x, range.Count));
            }

            internal Progress Reported(int value) => {|#0:Progress.Create(value, total)|};

            internal Seq<Progress> Totals(Seq<long> dones, Seq<long> totals) => dones.Zip(totals, {|#1:Progress.Create|});

            internal CustomAmount CustomNamed(int amount) => {|#2:CustomAmount.Make(amount)|};

            internal static Progress LiteralsOnly() {
                const long done = 1;
                return Progress.Create(done, 2);
            }

            internal static UnvalidatedTag Unvalidated(int raw) => UnvalidatedTag.Create(raw);

            internal static Saturated LowerBounded(int raw) => Saturated.Create(raw);

            internal static Seq<Progress> Whole => Seq(0, 1).Map(x => Progress.Create(x, 1));

            internal static Option<Progress> Checked(long value, long total) => Progress.Validate(value, total, out Progress? item) is null ? Optional(item) : None;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Progress.Create", "`value` from the caller", "return `Fin<Progress>` through `Validate`"),
        Diagnostic().WithLocation(1).WithArguments("Progress.Create", "`dones` from the caller", "return `Fin<Progress>` through `Validate`"),
        Diagnostic().WithLocation(2).WithArguments("CustomAmount.Make", "`amount` from the caller", "return `Fin<CustomAmount>` through `Validate`"));

    [Fact]
    public Task ReportsThrowingOperationsInsideFactoryValidation() => VerifyThinktectureAnalyzerAsync(
        """
        using System;
        using System.Globalization;
        using Thinktecture;

        [ValueObject<int>]
        internal sealed partial class Cents {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int value) =>
                validationError = value >= 0 ? null : new ValidationError("cents are negative");
        }

        [SmartEnum<string>]
        internal sealed partial class Kind {
            public static readonly Kind Standard = new("standard");

            static partial void ValidateConstructorArguments(ref string key) {
                if (key.Length is 0) throw new ArgumentException("key is blank", nameof(key));
            }
        }

        [ValueObject<string>]
        [KeyMemberEqualityComparer<ComparerAccessors.StringOrdinal, string>]
        internal sealed partial class Code {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string value) {
                {|#0:ArgumentException.ThrowIfNullOrWhiteSpace(value)|};
                Kind looked = {|#1:Kind.Get(value)|};
                Kind castKind = {|#2:(Kind)value|};
                int parsed = {|#3:int.Parse(value, CultureInfo.InvariantCulture)|};
                DateTime exact = {|#4:DateTime.ParseExact(value, "O", CultureInfo.InvariantCulture)|};
                value = value.Length > 8 + parsed + exact.Year + looked.Key.Length + castKind.Key.Length
                    ? {|#5:throw new ArgumentOutOfRangeException(nameof(value))|}
                    : value.Trim();
            }
        }

        internal sealed class FormatFailure : Exception {
            internal static string Describe(string input) => input.Trim();
        }

        [ValueObject<string>]
        internal sealed partial class ParsedCode {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref string value) =>
                validationError = value.Length > 0 ? null : new ValidationError(FormatFailure.Describe(value));
        }

        [ComplexValueObject]
        internal sealed partial class Price {
            internal int Amount { get; }

            internal int Tax { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int amount, ref int tax) {
                Cents created = {|#6:Cents.Create(amount)|};
                Cents cast = {|#7:(Cents)tax|};
                validationError = created.CompareTo(cast) >= 0 ? null : new ValidationError("tax exceeds amount");
            }
        }

        [ComplexValueObject]
        internal sealed partial class Checked {
            internal int Amount { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int amount) =>
                validationError = Cents.Validate(amount, null, out Cents? _);
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("ArgumentException.ThrowIfNullOrWhiteSpace", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(1).WithArguments("Kind.Get", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(2).WithArguments("(Kind)", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(3).WithArguments("Int32.Parse", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(4).WithArguments("DateTime.ParseExact", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(5).WithArguments("throw", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(6).WithArguments("Cents.Create", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"),
        Diagnostic().WithLocation(7).WithArguments("(Cents)", "caller data inside `ValidateFactoryArguments`", "assign `validationError` and return"));

    [Fact]
    public Task IgnoresCreateOnCallerDataWithoutALanguageExtReference() => VerifyAsync(new() {
        Generators = AdditionalMetadataReferences.Generators,
        PackageReferences = AdditionalMetadataReferences.Without(typeof(Fin<>).Assembly),
        TestCode = """
            using Thinktecture;

            [ValueObject<int>]
            internal sealed partial class Cents {
                static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int value) =>
                    validationError = value >= 0 ? null : new ValidationError("cents are negative");
            }

            internal static class Priced {
                internal static Cents Of(int amount) => Cents.Create(amount);
            }
            """,
    });
}
