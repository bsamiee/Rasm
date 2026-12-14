using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Switches;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatchAllArmTests : CSharpCodeFixVerifier<CatchAllArmRule> {

    // --- [TRZ3002]

    [Fact]
    public Task KeepsTheThrowingArmOfAValueDecodedFromANumber() => VerifyAnalyzerAsync(
        """
        using System;
        using System.IO;

        internal enum Mode { First, Second }

        internal static class Reads {
            internal static string Read(BinaryReader reader) {
                Mode mode = (Mode)reader.ReadByte();
                return mode switch {
                    Mode.First => "1",
                    Mode.Second => "2",
                    _ => throw new InvalidDataException($"mode {mode}"),
                };
            }

            internal static string Text(Mode mode) =>
                mode switch {
                    Mode.First => "1",
                    Mode.Second => "2",
                    {|TRZ3002:_ => throw new ArgumentOutOfRangeException(nameof(mode))|},
                };
        }
        """);

    [Fact]
    public Task PreservesOverloadBindingWhenTheCatchAllPreviouslySetTheSwitchType() => VerifyCodeFixAsync(
        """
        internal enum Mode { First, Second }

        internal static class Bindings {
            internal static string Select(Mode value) => Pick(value switch {
                Mode.First => 1,
                Mode.Second => 2,
                {|#0:_ => 3L|},
            });

            private static string Pick(int value) => "int";

            private static string Pick(long value) => "long";
        }
        """,
        [Diagnostic("TRZ3002").WithLocation(0).WithArguments("Mode")],
        """
        internal enum Mode { First, Second }

        internal static class Bindings {
            internal static string Select(Mode value) => Pick((long)(value {|CS8524:switch|} {
                Mode.First => 1,
                Mode.Second => 2,
            }));

            private static string Pick(int value) => "int";

            private static string Pick(long value) => "long";
        }
        """);

    [Fact]
    public Task DeletesCatchAllArmOverEnumWithEveryMemberNamed() => VerifyCodeFixAsync(
        """
        using System;

        internal enum Mode {
            First,
            Second,
        }

        internal static class CoveredEnum {
            internal static int Of(Mode mode) => mode switch {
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
            Second,
        }

        internal static class CoveredEnum {
            internal static int Of(Mode mode) => mode {|CS8524:switch|} {
                Mode.First => 1,
                Mode.Second => 2,
            };

            internal static int Combined(Mode mode) => mode {|CS8524:switch|} { Mode.First or Mode.Second => 1 };

            internal static int Negated(Mode mode) => mode {|CS8524:switch|} { Mode.First => 1, Mode.Second => 2 };
        }
        """);

    [Fact]
    public Task DeletesBothCatchAllArmsOfOneSwitchInOneFix() => VerifyAsync(
        new() {
            FixedState = { ExpectedDiagnostics = { DiagnosticResult.CompilerWarning("CS8524").WithLocation(1) } },
            TestCode = """
                internal enum Mode { First, Second }

                internal static class Sample {
                    internal static int Of(Mode value) => value switch {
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
                    internal static int Of(Mode value) => value {|#1:switch|} {
                        Mode.First => 1,
                        Mode.Second => 2,
                    };
                }
                """,
        },
        DiagnosticResult.CompilerError("CS8510").WithLocation(0),
        Diagnostic("TRZ3002").WithLocation(2).WithArguments("Mode"),
        Diagnostic("TRZ3002").WithLocation(3).WithArguments("Mode"));

    // --- [TRZ3004]

    [Fact]
    public Task DistinguishesDelegatedValuesFromAConstantFallback() => VerifyAnalyzerAsync(
        """
        internal enum State { Empty, Missing, Ready, Rejected }

        internal static class Readings {
            private static int Code(this State state) => (int)state;

            internal static int Of(State state) =>
                state is State.Empty ? 0 : state is State.Missing ? -1 : state.Code().CompareTo(0);

            internal static int Match(State state) => state switch {
                State.Empty => 0,
                State.Missing => -1,
                var other => other.Code(),
            };

            internal static int Separate(State state, State other) =>
                state is State.Empty ? 0 : state is State.Missing ? -1 : {|#0:other.Code()|};

            internal static int Printed(State state) {
                if (state is State.Empty) return 0;
                else if (state is State.Missing) return -1;
                else {|#1:{
                    System.Console.WriteLine(state);
                    return 2;
                }|}
            }
        }
        """,
        Diagnostic("TRZ3004").WithLocation(0).WithArguments("State", "`State.Ready`, `State.Rejected`"),
        Diagnostic("TRZ3004").WithLocation(1).WithArguments("State", "`State.Ready`, `State.Rejected`"));

    [Fact]
    public Task ReportsCatchAllArmListingUnnamedMembersAndIgnoresGuardedFlagsAndExternalEnums() => VerifyAnalyzerAsync(
        """
        using System;

        internal enum Mode {
            First,
            Second,
            Third,
        }

        [Flags]
        internal enum Marks {
            None = 0,
            Left = 1,
        }

        internal static class PartialEnum {
            internal static int Thrown(Mode mode) => mode switch {
                Mode.First => 1,
                {|#0:_ => throw new InvalidOperationException()|},
            };

            internal static int Excluded(Mode mode) => mode switch { Mode.First => 1, Mode.Second => 2, {|#1:not (Mode.First or Mode.Second) => 3|} };

            internal static int Guarded(Mode mode, bool held) => mode switch { Mode.First when held => 1, _ => 0 };

            internal static int Flagged(Marks marks) => marks switch { Marks.None => 0, Marks.Left => 1, _ => throw new InvalidOperationException() };

            internal static int External(DayOfWeek day) => day switch { DayOfWeek.Monday => 1, _ => 0 };
        }
        """,
        Diagnostic("TRZ3004").WithLocation(0).WithArguments("Mode", "`Mode.Second`, `Mode.Third`"),
        Diagnostic("TRZ3004").WithLocation(1).WithArguments("Mode", "`Mode.Third`"));

    [Fact]
    public Task ReportsFallbackBranchOfConditionalChainOverEnumAndIgnoresSingleTestOrMixedSubjects() => VerifyAnalyzerAsync(
        """
        using System;

        internal enum Mode {
            First,
            Second,
            Third,
        }

        [Flags]
        internal enum Marks {
            None = 0,
            Left = 1,
            Right = 2,
        }

        internal static class Chains {
            internal static int Ternary(Mode mode) => mode == Mode.First ? 1 : mode == Mode.Second ? 2 : {|#0:3|};

            internal static int Patterned(Mode mode) => mode is Mode.First or Mode.Second ? 1 : {|#3:0|};

            internal static int Branched(Mode mode) {
                if (mode == Mode.First) {
                    return 1;
                } else if (mode == Mode.Second) {
                    return 2;
                } else {|#1:{
                    return 3;
                }|}
            }

            internal static int Returned(Mode mode) {
                if (mode == Mode.First) return 1;
                if (mode == Mode.Second) return 2;
                {|#2:return 3;|}
            }

            internal static int Single(Mode mode) => mode == Mode.First ? 1 : 0;

            internal static int Mixed(Mode mode, Mode other) => mode == Mode.First ? 1 : other == Mode.Second ? 2 : 3;

            internal static int ReadSeparately(Func<Mode> read) => read() == Mode.First ? 1 : read() == Mode.Second ? 2 : 3;

            internal static int Unreturned(Mode mode, Func<int> act) {
                if (mode == Mode.First) act();
                if (mode == Mode.Second) act();
                return act();
            }

            internal static int Flagged(Marks marks) => marks == Marks.Left ? 1 : marks == Marks.Right ? 2 : 0;

            internal static int External(DayOfWeek day) => day == DayOfWeek.Monday ? 1 : day == DayOfWeek.Friday ? 5 : 0;
        }
        """,
        Diagnostic("TRZ3004").WithLocation(0).WithArguments("Mode", "`Mode.Third`"),
        Diagnostic("TRZ3004").WithLocation(1).WithArguments("Mode", "`Mode.Third`"),
        Diagnostic("TRZ3004").WithLocation(2).WithArguments("Mode", "`Mode.Third`"),
        Diagnostic("TRZ3004").WithLocation(3).WithArguments("Mode", "`Mode.Third`"));
}
