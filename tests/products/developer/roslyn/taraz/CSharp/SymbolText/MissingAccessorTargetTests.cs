using Taraz.CSharp.Reflection;
using Xunit;

namespace Taraz.Tests.CSharp.SymbolText;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MissingAccessorTargetTests : CSharpRuleTest<MissingAccessorTargetRule> {
    [Fact]
    public Task ReportsAccessorsWhoseNameKindParametersOrResultMatchNoMember()
        => VerifyAnalyzerAsync(
            """
            using System.Runtime.CompilerServices;
            using MathNet.Numerics.Random;

            internal static class Accessors {
                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_position")]
                internal static extern ref int {|TNET0701:Position|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_mti")]
                internal static extern ref long {|TNET0701:Widened|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "DoSample")]
                internal static extern double {|TNET0701:Static|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
                internal static extern double {|TNET0701:Sampled|}(MersenneTwister source, int count);

                [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
                internal static extern float {|TNET0701:Narrowed|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
                internal static extern MersenneTwister {|TNET0701:Made|}(int a, int b, int c, int d, int e);

                [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "Missing")]
                internal static extern void {|TNET0701:Named|}([UnsafeAccessorType("MathNet.Numerics.Random.MersenneTwister, MathNet.Numerics")] object? owner);
            }
            """);

    [Fact]
    public Task AReferenceAssemblyMayOmitPrivateFieldsButSourceDeclaresThemAll()
        => VerifyAnalyzerAsync(
            """
            using System.Runtime.CompilerServices;
            using MathNet.Numerics.Random;

            internal sealed class Local {
                private int _held = 1;

                internal int Held => _held;
                private ref int Slot() => ref _held;
                private int Read<T>() => _held;
            }

            internal static class Accessors {
                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_mti")]
                internal static extern ref int Index(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Method)]
                internal static extern double DoSample(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_size")]
                internal static extern ref int Reference(System.Collections.Generic.List<int> source);

                [UnsafeAccessor(UnsafeAccessorKind.Method)]
                internal static extern ref int Slot(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "Slot")]
                internal static extern int {|TNET0701:ByValue|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Method)]
                internal static extern int {|TNET0701:Read|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_other")]
                internal static extern ref int {|TNET0701:Missing|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_held")]
                internal static extern ref int Sourced(Local source);
            }
            """);
}
