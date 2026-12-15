using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Declarations;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SameNameEnumMappingTests : CSharpAnalyzerVerifier<SameNameEnumMappingRule> {
    [Fact]
    public Task ReportsAMappingBetweenTwoEnumsThroughMemberNames()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Linq;

            internal enum Source { Blue, Green }
            internal enum Destination { Green, Blue }

            internal static class Mapping {
                internal static Destination Parsed(Source shade) => {|#0:Enum.Parse<Destination>(shade.ToString())|};

                internal static Destination Formatted(Source shade) => {|#1:Enum.Parse<Destination>(string.Format(arg0: shade, format: "{0:G}"))|};

                internal static Destination Named() => {|#2:Enum.Parse<Destination>(nameof(Source.Blue))|};

                internal static Destination Search(Source shade) => {|#3:Enum.GetValues<Destination>().Single(value => value.ToString() == shade.ToString())|};

                internal static Destination Chosen(Source shade)
                    => {|#4:shade switch {
                        Source.Blue => Destination.Blue,
                        Source.Green => Destination.Green,
                        _ => throw new ArgumentOutOfRangeException(nameof(shade)),
                    }|};
            }
            """,
            Diagnostic().WithLocation(0).WithArguments("Source", "Destination"),
            Diagnostic().WithLocation(1).WithArguments("Source", "Destination"),
            Diagnostic().WithLocation(2).WithArguments("Source", "Destination"),
            Diagnostic().WithLocation(3).WithArguments("Source", "Destination"),
            Diagnostic().WithLocation(4).WithArguments("Source", "Destination"));

    [Fact]
    public Task KeepsOrdinaryNamesRoundTripsNumericTextAndReassignedText()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Linq;

            internal enum Source { Blue, Green }
            internal enum Destination { Green, Blue }

            internal static class Mapping {
                internal static Destination Blue() => Enum.Parse<Destination>(nameof(Blue));

                internal static Destination RemovePrefix(Source shade) => Enum.Parse<Destination>(shade.ToString().AsSpan(1));

                internal static Source RoundTrip(Source shade) => Enum.Parse<Source>(shade.ToString());

                internal static Destination Numeric(Source shade) => Enum.Parse<Destination>($"{shade:D}");

                internal static bool IsNamed(Source shade) => Enum.GetValues<Destination>().Any(value => value.ToString() == shade.ToString());

                internal static Destination Arbitrary(object value) => Enum.GetValues<Destination>().Single(shade => shade.ToString() == value.ToString());

                internal static Destination Replaced(Source shade, string incoming) {
                    string name = shade.ToString();
                    name = incoming;
                    return Enum.Parse<Destination>(name);
                }
            }
            """);
}
