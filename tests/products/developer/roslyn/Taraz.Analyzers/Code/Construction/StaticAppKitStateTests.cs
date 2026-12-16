using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Construction;

public sealed class StaticAppKitStateTests : CSharpAnalyzerVerifier<StaticAppKitStateRule> {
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
