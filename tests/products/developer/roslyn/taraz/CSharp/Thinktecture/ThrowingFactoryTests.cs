using Taraz.CSharp.Thinktecture;
using Xunit;

namespace Taraz.Tests.CSharp.Thinktecture;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThrowingFactoryTests : CSharpRuleTest<ThrowingFactoryRule> {
    [Fact]
    public Task ReportsGeneratedThrowingFactoriesOnCallerData()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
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

        [ValueObject<uint>]
        internal sealed partial class Quantity {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref uint value) =>
                validationError = value > 0u ? null : new ValidationError("zero");

            internal static Quantity Parsed(string text, uint fallback) =>
                uint.TryParse(text, out uint number) && number > 0u ? Create(number) : Create(uint.Max(1u, fallback));

            internal static Quantity TooLow(uint value) => {|TNET1101:Create(uint.Max(0u, value))|};

            internal static Quantity Changed(uint value, uint other) {
                if (value == 0u) return Create(1u);
                value = other;
                return {|TNET1101:Create(value)|};
            }
        }

        [ValueObject<int>]
        internal sealed partial class UnvalidatedTag {
            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int value) => value = int.Max(value, 0);
        }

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

            internal Progress Reported(int value) => {|TNET1101:Progress.Create(total: total, done: value)|};

            internal Seq<Progress> Totals(Seq<long> dones, Seq<long> totals) => dones.Zip(totals, {|TNET1101:Progress.Create|});

            internal CustomAmount CustomNamed(int amount) => {|TNET1101:CustomAmount.Make(amount)|};

            internal CustomAmount Guarded(int amount) => amount >= 0 ? CustomAmount.Make(amount) : CustomAmount.Make(0);

            internal Progress Incomplete(int value) => {|TNET1101:Progress.Create(value, long.Max(total, 1))|};

            internal static Progress LiteralsOnly() {
                const long done = 1;
                return Progress.Create(done, 2);
            }

            internal static UnvalidatedTag Unvalidated(int raw) => UnvalidatedTag.Create(raw);

            internal static Saturated LowerBounded(int raw) => Saturated.Create(raw);

            internal static Seq<Progress> Whole => Seq(0, 1).Map(x => Progress.Create(x, 1));

            internal static Option<Progress> Checked(long value, long total) => Progress.Validate(value, total, out Progress? item) is null ? Optional(item) : None;
        }
        """);

    [Fact]
    public Task ReportsThrowingOperationsInsideFactoryValidation()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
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
                {|TNET1101:ArgumentException.ThrowIfNullOrWhiteSpace(value)|};
                Kind looked = {|TNET1101:Kind.Get(value)|};
                Kind castKind = {|TNET1101:(Kind)value|};
                int parsed = {|TNET1101:int.Parse(value, CultureInfo.InvariantCulture)|};
                DateTime exact = {|TNET1101:DateTime.ParseExact(value, "O", CultureInfo.InvariantCulture)|};
                value = value.Length > 8 + parsed + exact.Year + looked.Key.Length + castKind.Key.Length
                    ? {|TNET1101:throw new ArgumentOutOfRangeException(nameof(value))|}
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
                Cents created = {|TNET1101:Cents.Create(amount)|};
                Cents cast = {|TNET1101:(Cents)tax|};
                validationError = created.CompareTo(cast) >= 0 ? null : new ValidationError("tax exceeds amount");
            }
        }

        [ComplexValueObject]
        internal sealed partial class Checked {
            internal int Amount { get; }

            static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int amount) =>
                validationError = Cents.Validate(amount, null, out Cents? _);
        }
        """);

    [Fact]
    public Task AThrowHelperIsRecognizedByItsContractAndNotByItsDeclaringType()
        => VerifyGeneratedAsync(
            MetadataReferences.Generators,
            """
            using System;
            using System.Diagnostics.CodeAnalysis;
            using Thinktecture;

            internal sealed class Rejection : Exception {
                internal static void Describe(int value) => Console.WriteLine(value);
            }

            internal static class Guard {
                [DoesNotReturn]
                internal static void Reject() => throw new Rejection();
            }

            [ValueObject<int>]
            internal sealed partial class Amount {
                static partial void ValidateFactoryArguments(ref ValidationError? validationError, ref int value) {
                    Rejection.Describe(value);
                    if (value < 0) {|TNET1101:Guard.Reject()|};
                }
            }
            """);
}
