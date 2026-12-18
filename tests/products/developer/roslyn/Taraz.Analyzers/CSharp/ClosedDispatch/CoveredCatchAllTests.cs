using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.ClosedDispatch;

public sealed class CoveredCatchAllTests : CodeFixVerifier<CatchAllArmRule, CSharpCodeFix, CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix>, DefaultVerifier> {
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
                    => mode switch {
                        Mode.First => 1,
                        Mode.Second => 2,
                        {|#0:_ => throw new InvalidOperationException()|},
                    };

                internal static int Combined(Mode mode) => mode switch { Mode.First or Mode.Second => 1, {|#1:_ => throw new InvalidOperationException()|} };

                internal static int Negated(Mode mode) => mode switch { Mode.First => 1, Mode.Second => 2, {|#2:not Mode.First => 3|} };
            }
            """,
            [
                Diagnostic("TRZ3002").WithLocation(0).WithArguments("Mode"),
                Diagnostic("TRZ3002").WithLocation(1).WithArguments("Mode"),
                Diagnostic("TRZ3002").WithLocation(2).WithArguments("Mode"),
            ],
            """
            using System;

            internal enum Mode {
                First,
                Alias = First,
                Second,
            }

            internal static class CoveredEnum {
                internal static int Of(Mode mode)
                    => mode {|CS8524:switch|} {
                        Mode.First => 1,
                        Mode.Second => 2,
                    };

                internal static int Combined(Mode mode) => mode {|CS8524:switch|} { Mode.First or Mode.Second => 1 };

                internal static int Negated(Mode mode) => mode {|CS8524:switch|} { Mode.First => 1, Mode.Second => 2 };
            }
            """);

    [Fact]
    public Task ReportsACatchAllArmOverAnSdkEnumWithEveryMemberNamed()
        => VerifyCodeFixAsync(
            """
            using System.IO;

            internal static class Seeks {
                internal static int Of(SeekOrigin origin) => origin switch { SeekOrigin.Begin => 0, SeekOrigin.Current => 1, SeekOrigin.End => 2, {|#0:_ => 3|} };
            }
            """,
            [Diagnostic("TRZ3002").WithLocation(0).WithArguments("SeekOrigin")],
            """
            using System.IO;

            internal static class Seeks {
                internal static int Of(SeekOrigin origin) => origin {|CS8524:switch|} { SeekOrigin.Begin => 0, SeekOrigin.Current => 1, SeekOrigin.End => 2 };
            }
            """);

    [Fact]
    public Task RemovingOverlappingFallbacksResolvesTheCompilerUnreachableArmError()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            FixedState = { ExpectedDiagnostics = { DiagnosticResult.CompilerWarning("CS8524").WithLocation(1) } },
            TestCode = """
                    internal enum Mode { First, Second }

                    internal static class Sample {
                        internal static int Of(Mode value)
                            => value switch {
                                Mode.First => 1,
                                Mode.Second => 2,
                                {|#2:not Mode.First => 3|},
                                {|#3:{|#0:_|} => 4|},
                            };
                    }
                    """,
            FixedCode = """
                    internal enum Mode { First, Second }

                    internal static class Sample {
                        internal static int Of(Mode value)
                            => value {|#1:switch|} {
                                Mode.First => 1,
                                Mode.Second => 2,
                            };
                    }
                    """,
            ExpectedDiagnostics = {
                    DiagnosticResult.CompilerError("CS8510").WithLocation(0),
                    Diagnostic("TRZ3002").WithLocation(2).WithArguments("Mode"),
                    Diagnostic("TRZ3002").WithLocation(3).WithArguments("Mode"),
                },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsWithoutAFixAnArmWhoseRemovalChangesTheSwitchType()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            TestCode = """
            internal enum Mode { First, Second }

            internal static class Bindings {
                internal static string Select(Mode value) => Pick(value switch { Mode.First => 1, Mode.Second => 2, {|#0:_ => 3L|} });

                private static string Pick(int value) => "int";

                private static string Pick(long value) => "long";
            }
            """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            ExpectedDiagnostics = {
                Diagnostic("TRZ3002").WithLocation(0).WithArguments("Mode"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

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
