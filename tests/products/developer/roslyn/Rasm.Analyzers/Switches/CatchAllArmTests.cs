using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.CodeFixes;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Switches;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CatchAllArmTests : CSharpCodeFixVerifier<CatchAllArmAnalyzer, LanguageCodeFix> {

    // --- [RASM3002]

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
            Diagnostic("RASM3002").WithLocation(0).WithArguments("Mode"),
            Diagnostic("RASM3002").WithLocation(1).WithArguments("Mode"),
            Diagnostic("RASM3002").WithLocation(2).WithArguments("Mode"),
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
        Diagnostic("RASM3002").WithLocation(2).WithArguments("Mode"),
        Diagnostic("RASM3002").WithLocation(3).WithArguments("Mode"));

    // --- [RASM3004]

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
        Diagnostic("RASM3004").WithLocation(0).WithArguments("Mode", "`Mode.Second`, `Mode.Third`"),
        Diagnostic("RASM3004").WithLocation(1).WithArguments("Mode", "`Mode.Third`"));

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

            internal static int Patterned(Mode mode) => mode is Mode.First or Mode.Second ? 1 : 0;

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

            internal static int Unreturned(Mode mode, Func<int> act) {
                if (mode == Mode.First) act();
                if (mode == Mode.Second) act();
                return act();
            }

            internal static int Flagged(Marks marks) => marks == Marks.Left ? 1 : marks == Marks.Right ? 2 : 0;

            internal static int External(DayOfWeek day) => day == DayOfWeek.Monday ? 1 : day == DayOfWeek.Friday ? 5 : 0;
        }
        """,
        Diagnostic("RASM3004").WithLocation(0).WithArguments("Mode", "`Mode.Third`"),
        Diagnostic("RASM3004").WithLocation(1).WithArguments("Mode", "`Mode.Third`"),
        Diagnostic("RASM3004").WithLocation(2).WithArguments("Mode", "`Mode.Third`"));

    // --- [RASM1101]

    [Fact]
    public Task ReportsCatchAllOverRegularUnionSmartEnumKeyMemberAdHocUnionTuplesAndOpenPatterns() => VerifyThinktectureAnalyzerAsync(
        """
        using Thinktecture;

        [RegularUnion]
        internal abstract partial record Shape {
            internal sealed record Circle(double Radius) : Shape;
            internal sealed record Square(double Side) : Shape;
        }

        [SmartEnum]
        internal sealed partial class Tier {
            public static readonly Tier Basic = new();
            public static readonly Tier Gold = new();
        }

        [SmartEnum<string>]
        internal sealed partial class Channel {
            public static readonly Channel Email = new("email");
            public static readonly Channel Sms = new("sms");
        }

        [SmartEnum<string>(KeyMemberName = "Code")]
        internal sealed partial class Region {
            public static readonly Region North = new("N");
            public static readonly Region South = new("S");
        }

        [AdHocUnion<string, int>]
        internal sealed partial class TextOrCount;

        internal static class ClosedSwitches {
            internal static double Discarded(Shape shape) => shape switch { Shape.Circle circle => circle.Radius, {|#0:_ => 0d|} };

            internal static double Defaulted(Shape shape) {
                switch (shape) {
                    case Shape.Circle circle:
                        return circle.Radius;
                    {|#1:default:|}
                        return 0d;
                }
            }

            internal static int KeylessSmartEnum(Tier tier) => tier switch { var current when current == Tier.Basic => 1, {|#2:var other => 0|} };

            internal static int KeyedSmartEnum(Channel channel) => channel switch { var current when current == Channel.Email => 1, null => -1, {|#3:{ } => 0|} };

            internal static int SmartEnumKeyMember(Channel channel) => channel.Key switch { "email" => 1, {|#4:_ => 0|} };

            internal static int CustomKeyMember(Region region) => region.Code switch { "N" => 1, null => -1, {|#5:not null => 0|} };

            internal static int AdHocValue(TextOrCount value) => value.Value switch { string text => text.Length, {|#6:_ => 0|} };

            internal static double Tupled(Shape shape, bool active) => (shape, active) switch { (Shape.Circle circle, true) => circle.Radius, {|#7:_ => 0d|} };

            internal static bool Present(Shape? shape) => shape switch { null => false, _ => true };

            internal static double GuardedCatchAll(Shape shape, bool fallback) => shape switch { Shape.Circle circle => circle.Radius, _ when fallback => 1d, {|#8:_ => 0d|} };
        }
        """,
        Diagnostic("RASM1101").WithLocation(0).WithArguments("Shape"),
        Diagnostic("RASM1101").WithLocation(1).WithArguments("Shape"),
        Diagnostic("RASM1101").WithLocation(2).WithArguments("Tier"),
        Diagnostic("RASM1101").WithLocation(3).WithArguments("Channel"),
        Diagnostic("RASM1101").WithLocation(4).WithArguments("Channel"),
        Diagnostic("RASM1101").WithLocation(5).WithArguments("Region"),
        Diagnostic("RASM1101").WithLocation(6).WithArguments("TextOrCount"),
        Diagnostic("RASM1101").WithLocation(7).WithArguments("Shape"),
        Diagnostic("RASM1101").WithLocation(8).WithArguments("Shape"));
}
