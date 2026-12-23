using Taraz.CSharp.ControlFlow;
using Xunit;

namespace Taraz.Tests.CSharp.ClosedDispatch;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FallbackCatchAllTests : CSharpRuleTest<CatchAllArmRule> {
    [Fact]
    public Task ReportsACatchAllArmHidingMembersOfAProjectEnum()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal enum Mode {
                First,
                Second,
                Third,
            }

            internal static class PartialEnum {
                internal static int Thrown(Mode mode) => Enum.IsDefined(mode) ? mode switch { Mode.First => 1, {|#0:_ => throw new InvalidOperationException()|} } : 0;

                internal static int Excluded(Mode mode) => Enum.IsDefined(mode) ? mode switch { Mode.First => 1, Mode.Second => 2, {|#1:not (Mode.First or Mode.Second) => 3|} } : 0;
            }
            """,
            Diagnostic("TNET0202").WithLocation(0).WithArguments("Catch-all arm", "Mode", "name `Mode.Second` and `Mode.Third` in arms of their own"),
            Diagnostic("TNET0202").WithLocation(1).WithArguments("Catch-all arm", "Mode", "name `Mode.Third` in an arm of its own"));

    [Fact]
    public Task ReportsTheFallbackBranchOfAConditionalChainOverAProjectEnum()
        => VerifyAnalyzerAsync(
            """
            internal enum Mode {
                First,
                Second,
                Third,
            }

            internal static class Chains {
                internal static int Ternary(Mode mode) => System.Enum.IsDefined(mode) ? mode == Mode.First ? 1 : mode == Mode.Second ? 2 : {|#0:3|} : 0;

                internal static int Patterned(Mode mode) => System.Enum.IsDefined(mode) ? mode is Mode.First or Mode.Second ? 1 : {|#1:0|} : -1;

                internal static int Branched(Mode mode) {
                    if (!System.Enum.IsDefined(mode)) return 0;
                    if (mode == Mode.First) {
                        return 1;
                    } else if (mode == Mode.Second) {
                        return 2;
                    } else {|#2:{
                        return 3;
                    }|}
                }

                internal static int Returned(Mode mode) {
                    if (!System.Enum.IsDefined(mode)) return 0;
                    if (mode == Mode.First) return 1;
                    if (mode == Mode.Second) return 2;
                    {|#3:return 3;|}
                }

                internal static int Separate(Mode mode, Mode other) => System.Enum.IsDefined(mode) ? mode is Mode.First ? 0 : mode is Mode.Second ? -1 : {|#4:(int)other|} : -2;
            }
            """,
            Diagnostic("TNET0202").WithLocation(0).WithArguments("Fallback branch", "Mode", "name `Mode.Third` in an arm of its own"),
            Diagnostic("TNET0202").WithLocation(1).WithArguments("Fallback branch", "Mode", "name `Mode.Third` in an arm of its own"),
            Diagnostic("TNET0202").WithLocation(2).WithArguments("Fallback branch", "Mode", "name `Mode.Third` in an arm of its own"),
            Diagnostic("TNET0202").WithLocation(3).WithArguments("Fallback branch", "Mode", "name `Mode.Third` in an arm of its own"),
            Diagnostic("TNET0202").WithLocation(4).WithArguments("Fallback branch", "Mode", "name `Mode.Third` in an arm of its own"));

    [Fact]
    public Task OnlyOneUncoveredSdkValueCanBeNamedUnambiguously()
        => VerifyAnalyzerAsync(
            """
            using System.IO;

            internal static class Seeks {
                internal static int Several(SeekOrigin origin) => origin switch { SeekOrigin.Begin => 0, _ => -1 };

                internal static int Arm(SeekOrigin origin) => System.Enum.IsDefined(origin) ? origin switch { SeekOrigin.Begin => 0, SeekOrigin.Current => 1, {|#0:_ => 2|} } : -1;

                internal static int Chain(SeekOrigin origin) => System.Enum.IsDefined(origin) ? origin == SeekOrigin.Begin ? 0 : origin == SeekOrigin.Current ? 1 : {|#1:2|} : -1;
            }
            """,
            Diagnostic("TNET0202").WithLocation(0).WithArguments("Catch-all arm", "SeekOrigin", "name `SeekOrigin.End` in an arm of its own"),
            Diagnostic("TNET0202").WithLocation(1).WithArguments("Fallback branch", "SeekOrigin", "name `SeekOrigin.End` in an arm of its own"));

    [Fact]
    public Task AWeekdayChainCanGroupSeveralUnlistedDays()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal static class Days {
                internal static int Chain(DayOfWeek day) => day == DayOfWeek.Monday ? 1 : day == DayOfWeek.Friday ? 5 : 0;
            }
            """);

    [Fact]
    public Task KeepsAGuardedArmAFlagsEnumAndASingleTest()
        => VerifyAnalyzerAsync(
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

            internal static class Kept {
                internal static int Guarded(Mode mode, bool held) => mode switch { Mode.First when held => 1, _ => 0 };

                internal static int Flagged(Marks marks) => marks == Marks.Left ? 1 : marks == Marks.Right ? 2 : 0;

                internal static int Single(Mode mode) => mode == Mode.First ? 1 : 0;
            }
            """);

    [Fact]
    public Task KeepsAFallbackThatProjectsTheTestedValueOrTestsAnotherValue()
        => VerifyAnalyzerAsync(
            """
            using System;

            internal enum State { Empty, Missing, Ready, Rejected }

            internal static class Readings {
                private static int Code(this State state) => (int)state;

                internal static int Of(State state) => state is State.Empty ? 0 : state is State.Missing ? -1 : state.Code().CompareTo(0);

                internal static int Match(State state)
                    => state switch {
                        State.Empty => 0,
                        State.Missing => -1,
                        var other => other.Code(),
                    };

                internal static int Mixed(State state, State other) => state == State.Empty ? 1 : other == State.Missing ? 2 : 3;

                internal static int ReadSeparately(Func<State> read) => read() == State.Empty ? 1 : read() == State.Missing ? 2 : 3;

                internal static int Unreturned(State state, Func<int> act) {
                    if (state == State.Empty) act();
                    if (state == State.Missing) act();
                    return act();
                }
            }
            """);

    [Fact]
    public Task AliasesLeaveOneUncoveredValueAndCapturedSourceKeepsItsFallback()
        => VerifyAnalyzerAsync(
            """
        using System.Runtime.CompilerServices;

        internal enum ProgressStage { Start, Ready, Complete, Finished = Complete }

        internal static class Progress {
                internal static int Code(ProgressStage phase) => System.Enum.IsDefined(phase) ? phase switch { ProgressStage.Start => 0, ProgressStage.Ready => 1, {|#0:_ => 2|} } : -1;
            internal static string Caption(ProgressStage phase) =>
                Describe(phase == ProgressStage.Start ? 0 : phase == ProgressStage.Ready ? 1 : 2);

            private static string Describe(int code, [CallerArgumentExpression(nameof(code))] string text = "") => text;
        }
        """, Diagnostic("TNET0202").WithLocation(0).WithArguments("Catch-all arm", "ProgressStage", "name `ProgressStage.Complete` in an arm of its own"));
}
