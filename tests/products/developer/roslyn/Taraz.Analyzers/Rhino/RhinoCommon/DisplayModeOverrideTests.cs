extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class DisplayModeOverrideTests : CSharpAnalyzerVerifier<DisplayModeOverrideRule> {
    [Fact]
    public Task DiscardingTheResultCannotMakeANullModeClearAnOverride()
        => VerifyAnalyzerAsync("""
        using System;
        using Rhino.Display;
        using Rhino.DocObjects;

        internal static class Overrides {
            internal static bool Apply(ObjectAttributes target, Guid viewport, DisplayModeDescription mode) {
                DisplayModeDescription selected = default!;
                _ = {|TRZ2007:target.SetDisplayModeOverride(rhinoViewportId: viewport, mode: selected)|};
                selected = mode;
                return target.SetDisplayModeOverride(selected, viewport);
            }

            internal static void Clear(ObjectAttributes target) {
                {|TRZ2007:target.SetDisplayModeOverride(null)|};
                target.RemoveDisplayModeOverride();
            }

            internal static bool Apply(ObjectAttributes? target, DisplayModeDescription mode)
                => target?.SetDisplayModeOverride(mode) ?? false;
        }
        """);
}
