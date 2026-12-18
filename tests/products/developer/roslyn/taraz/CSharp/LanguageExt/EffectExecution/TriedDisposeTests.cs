using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class TriedDisposeTests : CodeFixVerifier<TriedDisposeRule, CSharpCodeFix, CSharpCodeFixTest<TriedDisposeRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyAnImmediatelyRunUnconditionalReleaseCanMoveToTheResourceScope()
        => VerifyAnalyzerAsync(
            """
        using System;
        using System.IO;
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Released {
            internal static Fin<Unit> Disposed() {
                MemoryStream created = new();
                return {|TRZ1024:Try.lift(created.Dispose).Run()|};
            }
            internal static Fin<Unit> Closed() {
                MemoryStream created = new();
                return {|TRZ1024:Try.lift(() => created.Dispose()).Run()|};
            }
            internal static Fin<Unit> Passed(IDisposable resource) => Try.lift(resource.Dispose).Run();
            internal static Try<Unit> Deferred() {
                MemoryStream created = new();
                return Try.lift(() => created.Dispose());
            }
            internal static Fin<Unit> Conditional(bool owns) {
                MemoryStream created = new();
                return Try.lift(() => { if (owns) created.Dispose(); }).Run();
            }
            internal static Fin<Unit> Commit() {
                MemoryStream created = new();
                return Try.lift(() => { created.Flush(); created.Dispose(); }).Run();
            }
            internal static IO<MemoryStream> Scoped() => use(static () => new MemoryStream(), static stream => stream.Dispose());
        }
        """);
}
