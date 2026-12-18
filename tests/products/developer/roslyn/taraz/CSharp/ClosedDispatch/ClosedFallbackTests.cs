using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp;
using Xunit;

namespace Taraz.Tests.CSharp.ClosedDispatch;

public sealed class ClosedFallbackTests : CodeFixVerifier<CatchAllArmRule, CSharpCodeFix, CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsCatchAllWhenGeneratedSwitchCoversTheCases()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            TestCode = """
        using System.Collections.Generic;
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

        internal static class Preferences {
            internal static readonly Shape Placeholder = new Shape.Circle(1d);
        }

        [SmartEnum<string>(KeyMemberName = "Code")]
        internal sealed partial class Region {
            public static readonly Region North = new("N");
            public static readonly Region South = new("S");
        }

        [AdHocUnion<string, int>]
        internal sealed partial class TextOrCount;

        [AdHocUnion<IReadOnlyList<TypeParamRef1>, int>(T1Name = "Rows", ValueMemberName = "Payload")]
        internal sealed partial class RowsOrCount<T> where T : notnull {
            internal object Display => "rows";
        }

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

            internal static int UserField(Shape shape) => shape switch { var current when current == Preferences.Placeholder => 1, _ => 0 };

            internal static int KeyedSmartEnum(Channel channel) => channel switch { var current when current == Channel.Email => 1, null => -1, {|#3:{ } => 0|} };

            internal static int SmartEnumKeyMember(Channel channel) => channel.Key switch { "email" => 1, {|#4:_ => 0|} };

            internal static int CustomKeyMember(Region region) => region.Code switch { "N" => 1, null => -1, {|#5:not null => 0|} };

            internal static int AdHocValue(TextOrCount value) => value.Value switch { string text => text.Length, {|#6:_ => 0|} };

            internal static double Tupled(Shape shape, bool active) => (shape, active) switch { (Shape.Circle circle, true) => circle.Radius, {|#7:_ => 0d|} };

            internal static double Paired(Shape first, Shape last) => (first, last) switch { (Shape.Circle from, Shape.Circle to) => to.Radius - from.Radius, _ => 0d };

            internal static bool Present(Shape? shape) => shape switch { null => false, _ => true };

            internal static double GuardedCatchAll(Shape shape, bool fallback) => shape switch { Shape.Circle circle => circle.Radius, _ when fallback => 1d, {|#8:_ => 0d|} };

            internal static int Constructed(RowsOrCount<string> value) => value.Payload switch { IReadOnlyList<string> rows => rows.Count, {|#9:_ => 0|} };

            internal static int UnrelatedGeneric(RowsOrCount<string> value) => value.Payload switch { IReadOnlyList<decimal> rows => rows.Count, _ => 0 };

            internal static int UnrelatedValue(RowsOrCount<string> value) => value.Display switch { int count => count, _ => 0 };
        }
        """,
            Generators = MetadataReferences.Generators,
            ExpectedDiagnostics = {
                Diagnostic("TRZ3004").WithLocation(0).WithArguments("Catch-all arm", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(1).WithArguments("Catch-all arm", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(2).WithArguments("Catch-all arm", "Tier", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(3).WithArguments("Catch-all arm", "Channel", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(4).WithArguments("Catch-all arm", "Channel", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(5).WithArguments("Catch-all arm", "Region", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(6).WithArguments("Catch-all arm", "TextOrCount", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(7).WithArguments("Catch-all arm", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(8).WithArguments("Catch-all arm", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(9).WithArguments("Catch-all arm", "RowsOrCount", "call generated `Switch`"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task ReportsDistinctCasesOfTheSameValue()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            TestCode = """
        using Thinktecture;

        [RegularUnion]
        internal abstract partial record Shape {
            internal sealed record Circle(double Radius) : Shape;
            internal sealed record Square(double Side) : Shape;
            internal sealed record Point : Shape;
        }

        [RegularUnion(SwitchMethods = SwitchMapMethodsGeneration.None)]
        internal abstract partial record Measure {
            internal sealed record Pixels(double Size) : Measure;
            internal sealed record Points(double Size) : Measure;

            internal bool Switch(bool enabled) => enabled;
        }

        [AdHocUnion<string, int, double>(ValueMemberName = "Payload")]
        internal sealed partial class Scalar;

        internal static class Choices {
            private static readonly Shape Current = new Shape.Point();
            internal static double Stored() =>
                {|#3:Current is Shape.Circle circle|} ? circle.Radius : Current is Shape.Square square ? square.Side : 0d;
            internal static double Conditional(Shape shape) =>
                {|#0:shape is Shape.Circle circle|} ? circle.Radius : shape is Shape.Square square ? square.Side : 0d;

            internal static Shape Coalesced(Shape shape) =>
                ({|#1:shape as Shape.Circle|}) ?? (shape as Shape.Square) ?? shape;

            internal static int Project(Scalar value) =>
                {|#2:value.Payload is string text|} ? text.Length : value.Payload is int count ? count : 0;

            internal static int Separate(Scalar first, Scalar last) =>
                first.Payload is string text ? text.Length : last.Payload is int count ? count : 0;

            internal static double? Radius(Shape shape) =>
                shape is Shape.Circle { Radius: > 0d } circle ? circle.Radius : null;

            internal static bool Matches(Shape shape) =>
                shape is Shape.Circle or Shape.Square ? true : false;

            internal static double? Pair(Shape from, Shape to) =>
                from is Shape.Circle first && to is Shape.Circle last ? last.Radius - first.Radius : null;

            internal static double Independent(Shape from, Shape to) =>
                from is Shape.Circle first ? first.Radius : to is Shape.Square last ? last.Side : 0d;

            internal static double Guarded(Shape shape) =>
                shape is Shape.Circle { Radius: > 0d } ? 1d : shape is Shape.Circle ? 2d : 0d;

            internal static double NoSwitch(Measure measure) =>
                measure is Measure.Pixels pixels ? pixels.Size : measure is Measure.Points points ? points.Size : 0d;
        }
        """,
            Generators = MetadataReferences.Generators,
            ExpectedDiagnostics = {
                Diagnostic("TRZ3004").WithLocation(0).WithArguments("Conditional dispatch", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(1).WithArguments("Conditional dispatch", "Shape", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(2).WithArguments("Conditional dispatch", "Scalar", "call generated `Switch`"),
                Diagnostic("TRZ3004").WithLocation(3).WithArguments("Conditional dispatch", "Shape", "call generated `Switch`"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task DeletesOrNullsACatchAllOverClosedTypesAndUnions()
        => VerifyCodeFixAsync(
            $$"""
        {{Closed}}
        internal static class Switches {
            internal static double Covered(Work work) => work switch { Work.Frame => 1d, Work.Supplied => 2d, Work.Data data => data.Size, {|#0:_ => 0d|} };

            internal static double Nested(Work work) => work switch {
                Work.Frame or Work.Guide => 1d,
                Work.Data { Size: var size } => size, // measured
                {|#1:_ => throw new System.InvalidOperationException()|},
            };

            internal static double Absent(Work? work) => work switch { Work.Supplied => 1d, Work.Data => 2d, {|#2:_ => 0d|} };

            internal static int Bound(Source source) => source switch { string text => text.Length, int count => count, {|#3:var other => other.GetHashCode()|} };

            internal static double Passed(Work work) => work switch { Work.Data data => data.Size, _ => Measured(work) };

            internal static double Rebound(Work work) => work switch { Work.Data data => data.Size, var other => Measured(other) };

            internal static double Filtered(Work work, bool fallback) => work switch { Work.Supplied => 1d, Work.Data => 2d, _ when fallback => 3d };

            internal static bool Open(object value) => value switch { Work.Data => true, _ => false };

            internal static double Paired(Work from, Work to) => (from, to) switch { (Work.Data first, Work.Data last) => last.Size - first.Size, _ => 0d };

            private static double Measured(Work work) => work is Work.Data ? 1d : 0d;
        }
        """,
            [
                Diagnostic("TRZ3004").WithLocation(0).WithArguments("Catch-all arm", "Work", "delete it, as every case has an arm"),
                Diagnostic("TRZ3004").WithLocation(1).WithArguments("Catch-all arm", "Work", "delete it, as every case has an arm"),
                Diagnostic("TRZ3004").WithLocation(2).WithArguments("Catch-all arm", "Work", "write `null` in its place"),
                Diagnostic("TRZ3004").WithLocation(3).WithArguments("Catch-all arm", "Source", "delete it, as every case has an arm"),
            ],
            $$"""
        {{Closed}}
        internal static class Switches {
            internal static double Covered(Work work) => work switch { Work.Frame => 1d, Work.Supplied => 2d, Work.Data data => data.Size };

            internal static double Nested(Work work) => work switch {
                Work.Frame or Work.Guide => 1d,
                Work.Data { Size: var size } => size, // measured
            };

            internal static double Absent(Work? work) => work switch { Work.Supplied => 1d, Work.Data => 2d, null => 0d };

            internal static int Bound(Source source) => source switch { string text => text.Length, int count => count };

            internal static double Passed(Work work) => work switch { Work.Data data => data.Size, _ => Measured(work) };

            internal static double Rebound(Work work) => work switch { Work.Data data => data.Size, var other => Measured(other) };

            internal static double Filtered(Work work, bool fallback) => work switch { Work.Supplied => 1d, Work.Data => 2d, _ when fallback => 3d };

            internal static bool Open(object value) => value switch { Work.Data => true, _ => false };

            internal static double Paired(Work from, Work to) => (from, to) switch { (Work.Data first, Work.Data last) => last.Size - first.Size, _ => 0d };

            private static double Measured(Work work) => work is Work.Data ? 1d : 0d;
        }
        """);

    [Fact]
    public Task OnlyUncoveredCasesAndPossibleNullBelongInTheReplacement()
        => VerifyCodeFixAsync(
            $$"""
        {{Closed}}
        internal static class Switches {
            internal static double Complete(Work work) => work switch {
                Work.Frame => 1d,
                Work.Guide => 2d,
                Work.Data { Size: > 0 } data => data.Size,
                Work.Data => 0d,
            };

            internal static double Missing(Work work) => work switch { Work.Frame => 1d, Work.Data { Size: > 1d } => 2d, {|#0:_ => 0d|} };

            internal static double MissingOrAbsent(Work? work) => work switch { Work.Supplied => 1d, {|#1:_ => 0d|} };
            internal static double Present(Work? work) => work switch { null => -1d, Work.Supplied => 1d, {|TRZ3004:_ => 0d|} };

            internal static int Wrapped(Source source) => source switch { int count => count, {|#2:_ => 0|} };
        }
        """,
            [
                Diagnostic("TRZ3004").WithLocation(0).WithArguments("Catch-all arm", "Work", "name `Work.Guide` and `Work.Data` in arms of their own"),
                Diagnostic("TRZ3004").WithLocation(1).WithArguments("Catch-all arm", "Work", "name `Work.Data` and `null` in arms of their own"),
                Diagnostic("TRZ3004").WithLocation(2).WithArguments("Catch-all arm", "Source", "name `string` in an arm of its own"),
            ],
            $$"""
        {{Closed}}
        internal static class Switches {
            internal static double Complete(Work work) => work switch {
                Work.Frame => 1d,
                Work.Guide => 2d,
                Work.Data { Size: > 0 } data => data.Size,
                Work.Data => 0d,
            };

            internal static double Missing(Work work) => work switch { Work.Frame => 1d, Work.Data { Size: > 1d } => 2d, Work.Guide or Work.Data => 0d };

            internal static double MissingOrAbsent(Work? work) => work switch { Work.Supplied => 1d, Work.Data or null => 0d };
            internal static double Present(Work? work) => work switch { null => -1d, Work.Supplied => 1d, Work.Data => 0d };

            internal static int Wrapped(Source source) => source switch { int count => count, string => 0 };
        }
        """);

    [Fact]
    public Task NamesTheCasesATypedCatchAllHidesWithoutAFix()
        => new CSharpCodeFixTest<CatchAllArmRule, CSharpCodeFix> {
            TestCode = $$"""
        {{Closed}}
        internal static class Switches {
            internal static double Typed(Work work) => work switch { Work.Frame => 1d, Work.Data => 2d, {|#0:Work => 0d|} };

            internal static double Handed(Work work) => work switch { Work.Data data => data.Size, Work other => Measured(other) };

            private static double Measured(Work work) => work is Work.Data ? 1d : 0d;
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
            ExpectedDiagnostics = {
                Diagnostic("TRZ3004").WithLocation(0).WithArguments("Catch-all arm", "Work", "name `Work.Guide` in an arm of its own"),
            },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task AsksForASwitchExpressionWhereTheCompilerChecksNoCoverage()
        => VerifyAnalyzerAsync(
            $$"""
        {{Closed}}
        internal static class Statements {
            internal static double Stated(Work work) {
                switch (work) {
                    case Work.Data data: return data.Size;
                    {|#0:default:|} return 0d;
                }
            }

            internal static double Chained(Work work) => {|#1:work is Work.Data data|} ? data.Size : work is Work.Frame ? 1d : 0d;

            internal static double Single(Work work) => work is Work.Data data ? data.Size : 0d;
        }
        """,
            Diagnostic("TRZ3004").WithLocation(0).WithArguments("Catch-all arm", "Work", "name every case in a `switch` expression over `work`"),
            Diagnostic("TRZ3004").WithLocation(1).WithArguments("Conditional dispatch", "Work", "name every case in a `switch` expression over `work`"));

    private const string Closed =
        """
        internal closed record Work {
            public closed record Supplied : Work;
            public sealed record Frame : Supplied;
            public sealed record Guide(int Role) : Supplied;
            public sealed record Data(double Size) : Work;
        }

        internal union Source(string, int);

        namespace System.Runtime.CompilerServices {
            [AttributeUsage(AttributeTargets.Class, Inherited = false)]
            internal sealed class IsClosedTypeAttribute : Attribute { public Type[] DerivedTypes { get; set; } = []; }

            [AttributeUsage(AttributeTargets.Class | AttributeTargets.Struct, Inherited = false)]
            internal sealed class UnionAttribute : Attribute;

            internal interface IUnion { object? Value { get; } }
        }
        """;
}
