using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.RestatedDeclaration;

public sealed class SameNameEnumMappingTests : CodeFixVerifier<SameNameEnumMappingRule, CSharpCodeFix, CSharpCodeFixTest<SameNameEnumMappingRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAMappingBetweenTwoEnumsThroughMemberNames()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Linq;

            internal enum Source { Blue, Green }
            internal enum Destination { Green, Blue }

            internal static class Mapping {
                internal static Destination Parsed(Source shade) => {|TRZ3020:Enum.Parse<Destination>(shade.ToString())|};

                internal static Destination Formatted(Source shade) => {|TRZ3020:Enum.Parse<Destination>(string.Format(arg0: shade, format: "{0:G}"))|};

                internal static Destination Named() => {|TRZ3020:Enum.Parse<Destination>(nameof(Source.Blue))|};

                internal static Destination Search(Source shade) => {|TRZ3020:Enum.GetValues<Destination>().Single(value => value.ToString() == shade.ToString())|};

                internal static Destination Chosen(Source shade)
                    => {|TRZ3020:shade switch {
                        Source.Blue => Destination.Blue,
                        Source.Green => Destination.Green,
                        _ => throw new ArgumentOutOfRangeException(nameof(shade)),
                    }|};
            }
            """);

    [Fact]
    public Task KeepsOrdinaryNamesRoundTripsNumericTextAndReassignedText()
        => VerifyAnalyzerAsync(
            """
            using System;
            using System.Linq;

            internal enum Source { Blue, Green }
            internal enum Destination { Green, Blue }

            internal static class Mapping {
                internal static Destination Reversed(Source shade) => shade switch {
                    Source.Blue => Destination.Green,
                    Source.Green => Destination.Blue,
                    _ => throw new ArgumentOutOfRangeException(nameof(shade)),
                };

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
