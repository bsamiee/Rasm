using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Thinktecture;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ClosedCatchAllTests : CSharpAnalyzerVerifier<ClosedCatchAllAnalyzer> {
    [Fact]
    public Task ReportsCatchAllWhenGeneratedSwitchCoversTheCases() => VerifyThinktectureAnalyzerAsync(
        """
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

            internal static bool Present(Shape? shape) => shape switch { null => false, _ => true };

            internal static double GuardedCatchAll(Shape shape, bool fallback) => shape switch { Shape.Circle circle => circle.Radius, _ when fallback => 1d, {|#8:_ => 0d|} };

            internal static int Constructed(RowsOrCount<string> value) => value.Payload switch { IReadOnlyList<string> rows => rows.Count, {|#9:_ => 0|} };

            internal static int UnrelatedGeneric(RowsOrCount<string> value) => value.Payload switch { IReadOnlyList<decimal> rows => rows.Count, _ => 0 };

            internal static int UnrelatedValue(RowsOrCount<string> value) => value.Display switch { int count => count, _ => 0 };
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("Catch-all arm", "Shape", "Switch"),
        Diagnostic().WithLocation(1).WithArguments("Catch-all arm", "Shape", "Switch"),
        Diagnostic().WithLocation(2).WithArguments("Catch-all arm", "Tier", "Switch"),
        Diagnostic().WithLocation(3).WithArguments("Catch-all arm", "Channel", "Switch"),
        Diagnostic().WithLocation(4).WithArguments("Catch-all arm", "Channel", "Switch"),
        Diagnostic().WithLocation(5).WithArguments("Catch-all arm", "Region", "Switch"),
        Diagnostic().WithLocation(6).WithArguments("Catch-all arm", "TextOrCount", "Switch"),
        Diagnostic().WithLocation(7).WithArguments("Catch-all arm", "Shape", "Switch"),
        Diagnostic().WithLocation(8).WithArguments("Catch-all arm", "Shape", "Switch"),
        Diagnostic().WithLocation(9).WithArguments("Catch-all arm", "RowsOrCount", "Switch"));

    [Fact]
    public Task ReportsDistinctCasesOfTheSameValue() => VerifyThinktectureAnalyzerAsync(
        """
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
        Diagnostic().WithLocation(0).WithArguments("Conditional dispatch", "Shape", "Switch"),
        Diagnostic().WithLocation(1).WithArguments("Conditional dispatch", "Shape", "Switch"),
        Diagnostic().WithLocation(2).WithArguments("Conditional dispatch", "Scalar", "Switch"));
}
