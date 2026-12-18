using Microsoft.CodeAnalysis.Testing;
using Taraz.Analyzers.CSharp;
using Xunit;

namespace Taraz.Analyzers.Tests.CSharp;

public sealed class StaticAppKitStateTests : CodeFixVerifier<StaticAppKitStateRule, CSharpCodeFix, CSharpCodeFixTest<StaticAppKitStateRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AStaticInitializerTouchesAppKitOnlyWhenItEvaluatesTheColor()
        => VerifyAnalyzerAsync(
            """
            using System;
            using AppKit;

            internal static class Palette {
                internal static NSColor Accent { get; } = {|TRZ3128:NSColor.Red|};
                internal const string Property = nameof(NSColor.Red);
                internal static readonly Func<NSColor> Factory = static () => NSColor.Red;
                internal static readonly Lazy<NSColor> Later = new(() => NSColor.Red);
                internal static NSColor Current => NSColor.Red;
                internal static readonly NSColor Eager = {|TRZ3128:NSColor.Red|};
            }
            """);
}
