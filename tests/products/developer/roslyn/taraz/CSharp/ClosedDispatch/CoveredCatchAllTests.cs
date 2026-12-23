using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ClosedDispatch;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class CoveredCatchAllTests : CSharpRuleTest<CatchAllArmRule> {
    [Fact]
    public Task AliasesOfCoveredValuesDoNotNeedAnotherSwitchArm()
        => VerifyCodeFixAsync(
            """
            using System;

            internal enum Mode {
                First,
                Alias = First,
                Second,
            }

            internal static class CoveredEnum {
                internal static int Of(Mode mode)
                    => Enum.IsDefined(mode) ? mode switch {
                        Mode.First => 1,
                        Mode.Second => 2,
                        {|TNET0201:_ => throw new InvalidOperationException()|},
                    } : throw new ArgumentOutOfRangeException(nameof(mode));

                internal static int Combined(Mode mode) => Enum.IsDefined(mode) ? mode switch { Mode.First or Mode.Second => 1, {|TNET0201:_ => throw new InvalidOperationException()|} } : throw new ArgumentOutOfRangeException(nameof(mode));

                internal static int Negated(Mode mode) => Enum.IsDefined(mode) ? mode switch { Mode.First => 1, Mode.Second => 2, {|TNET0201:not Mode.First => 3|} } : throw new ArgumentOutOfRangeException(nameof(mode));
            }
            """,
            """
            using System;

            internal enum Mode {
                First,
                Alias = First,
                Second,
            }

            internal static class CoveredEnum {
                internal static int Of(Mode mode)
                    => Enum.IsDefined(mode) ? mode {|CS8524:switch|} {
                        Mode.First => 1,
                        Mode.Second => 2,
                    } : throw new ArgumentOutOfRangeException(nameof(mode));

                internal static int Combined(Mode mode) => Enum.IsDefined(mode) ? mode {|CS8524:switch|} { Mode.First or Mode.Second => 1 } : throw new ArgumentOutOfRangeException(nameof(mode));

                internal static int Negated(Mode mode) => Enum.IsDefined(mode) ? mode {|CS8524:switch|} { Mode.First => 1, Mode.Second => 2 } : throw new ArgumentOutOfRangeException(nameof(mode));
            }
            """);

    [Fact]
    public Task KeepsACatchAllArmOverAnSdkEnumWithEveryMemberNamed()
        => VerifyAnalyzerAsync(
            """
            using System.IO;

            internal static class Seeks {
                internal static int Of(SeekOrigin origin) => origin switch { SeekOrigin.Begin => 0, SeekOrigin.Current => 1, SeekOrigin.End => 2, _ => 3 };
            }
            """);

    [Fact]
    public Task TheCompilerOwnsUnreachableFallbacksWhenTheInputCanBeUnnamed()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            TestCode = """
                    internal enum Mode { First, Second }

                    internal static class Sample {
                        internal static int Of(Mode value)
                            => value switch {
                                Mode.First => 1,
                                Mode.Second => 2,
                                not Mode.First => 3,
                                {|#0:_|} => 4,
                            };
                    }
                    """,
            ExpectedDiagnostics = { DiagnosticResult.CompilerError("CS8510").WithLocation(0) },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsWithoutAFixAnArmWhoseRemovalChangesTheSwitchType()
        => VerifyUnfixedAsync(
            """
            internal enum Mode { First, Second }

            internal static class Bindings {
                internal static string Select(Mode value) => System.Enum.IsDefined(value)
                    ? Pick(value switch { Mode.First => 1, Mode.Second => 2, {|TNET0201:_ => 3L|} })
                    : throw new System.ArgumentOutOfRangeException(nameof(value));

                private static string Pick(int value) => "int";

                private static string Pick(long value) => "long";
            }
            """);

    [Fact]
    public Task RemovingAFallbackMustPreserveObservableSourceAndDecodeFailures()
        => VerifyAnalyzerAsync(
            """
            using System.IO;

            internal enum Mode { First, Second }

            internal static class Reads {
                internal static string Explain(Mode value) =>
                    Describe(value switch { Mode.First => 1, Mode.Second => 2, _ => 0 });

                private static string Describe(int code, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(code))] string text = "") => text;

                internal static string Read(BinaryReader reader) {
                    Mode mode = (Mode)reader.ReadByte();
                    return mode switch {
                        Mode.First => "1",
                        Mode.Second => "2",
                        _ => throw new InvalidDataException($"mode {mode}"),
                    };
                }
            }
            """);

    [Fact]
    public Task KeepsACatchAllArmOverAFlagsEnum()
        => VerifyAnalyzerAsync(
            """
            using System;

            [Flags]
            internal enum Marks {
                None = 0,
                Left = 1,
            }

            internal static class Flagged {
                internal static int Of(Marks marks) => marks switch { Marks.None => 0, Marks.Left => 1, _ => throw new InvalidOperationException() };
            }
            """);
}
