using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp.SymbolText;

public sealed class MissingAccessorTargetTests : CodeFixVerifier<MissingAccessorTargetRule, CSharpCodeFix, CSharpCodeFixTest<MissingAccessorTargetRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task ReportsAccessorsWhoseNameKindParametersOrResultMatchNoMember()
        => VerifyAnalyzerAsync(
            """
            using System.Runtime.CompilerServices;
            using MathNet.Numerics.Random;

            internal static class Accessors {
                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_position")]
                internal static extern ref int {|TRZ3041:Position|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_mti")]
                internal static extern ref long {|TRZ3041:Widened|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "DoSample")]
                internal static extern double {|TRZ3041:Static|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
                internal static extern double {|TRZ3041:Sampled|}(MersenneTwister source, int count);

                [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "DoSample")]
                internal static extern float {|TRZ3041:Narrowed|}(MersenneTwister source);

                [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
                internal static extern MersenneTwister {|TRZ3041:Made|}(int a, int b, int c, int d, int e);

                [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "Missing")]
                internal static extern void {|TRZ3041:Named|}([UnsafeAccessorType("MathNet.Numerics.Random.MersenneTwister, MathNet.Numerics")] object? owner);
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
                internal static extern int {|TRZ3041:ByValue|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Method)]
                internal static extern int {|TRZ3041:Read|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_other")]
                internal static extern ref int {|TRZ3041:Missing|}(Local source);

                [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_held")]
                internal static extern ref int Sourced(Local source);
            }
            """);
}
