using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Members;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DroppedOutcomeTests : CSharpAnalyzerVerifier<DroppedOutcomeRule> {
    [Fact]
    public Task RequiresAReadOfTheUntestedResult() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Collections.Generic;

        internal sealed class Curve {
            internal bool Locate(double length, out double parameter) => (parameter = length) > 0d;
            internal bool Frames(out int count) => (count = 1) > 0;
        }

        internal static class Sites {
            internal static double Discarded(Curve curve) {
                _ = {|TRZ3040:curve.Locate(1d, out double parameter)|};
                return parameter;
            }

            internal static double Stated(Curve curve) {
                {|TRZ3040:curve.Locate(1d, out double parameter)|};
                return parameter;
            }

            internal static double Tested(Curve curve) => curve.Locate(1d, out double parameter) ? parameter : double.NaN;

            internal static double Held(Curve curve) {
                bool found = curve.Locate(1d, out double parameter);
                return found ? parameter : 0d;
            }

            internal static void Unread(Curve curve) => curve.Frames(out _);

            internal static int Counted(Dictionary<string, int> counts, string key) {
                counts.TryGetValue(key, out int count);
                return count + 1;
            }

            internal static int Written(double value, Span<char> text) {
                _ = value.TryFormat(text, out int length);
                return length;
            }
        }
        """);
}
