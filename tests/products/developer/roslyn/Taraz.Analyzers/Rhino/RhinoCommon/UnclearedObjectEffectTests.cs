using Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnclearedObjectEffectTests : CSharpAnalyzerVerifier<UnclearedObjectEffectAnalyzer> {
    [Fact]
    public Task RequiresARestorationAcrossExitsOnTheSameAttributes()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Drawing;
        using Rhino.Display;

        internal static class Drawing {
            internal static void Partial(DrawEventArgs draw, bool hide) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                DisplayPipelineAttributes held = attributes;
                {|#0:attributes.SetDitherTransparencyEffect(1f)|};
                if (hide) return;
                held.SetDitherTransparencyEffect(0f);
            }

            internal static void Scoped(DrawEventArgs draw, bool hide) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                DisplayPipelineAttributes held = attributes;
                float cleared = 0f;
                try {
                    attributes.SetDitherTransparencyEffect(1f);
                    if (hide) return;
                } finally {
                    held.SetDitherTransparencyEffect(cleared);
                }
            }

            internal static void Distinct(DrawEventArgs draw, DrawEventArgs other) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#1:attributes.SetDitherTransparencyEffect(1f)|};
                attributes = other.Display.DisplayPipelineAttributes;
                attributes.SetDitherTransparencyEffect(0f);
            }

            internal static void Exceptional(DrawEventArgs draw, bool failed) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                try {
                    attributes.SetDitherTransparencyEffect(1f);
                    if (failed) throw new InvalidOperationException();
                } finally {
                    attributes.SetDitherTransparencyEffect(0f);
                }
            }

            internal static void Unhandled(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#2:attributes.SetDitherTransparencyEffect(1f)|};
                throw new InvalidOperationException();
            }

            internal static void Saved(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float previous = attributes.GetDitherTransparencyEffect();
                attributes.SetDitherTransparencyEffect(1f);
                attributes.SetDitherTransparencyEffect(previous);

                attributes.GetColorFadeEffect(out Color color, out float amount);
                attributes.SetColorFadeEffect(Color.White, 1f);
                attributes.SetColorFadeEffect(color, amount);
            }

            internal static void CapturedTooLate(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                {|#3:attributes.SetDitherTransparencyEffect(1f)|};
                float changed = attributes.GetDitherTransparencyEffect();
                attributes.SetDitherTransparencyEffect(changed);
            }

            internal static void ConditionalAmount(DrawEventArgs draw, bool translucent) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float amount = translucent ? 1f : 0f;
                attributes.SetDitherTransparencyEffect(amount);
                if (translucent) attributes.SetDitherTransparencyEffect(0f);
            }

            internal static void ConditionalLeak(DrawEventArgs draw, bool translucent) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                float amount = translucent ? 1f : 0f;
                {|#4:attributes.SetDitherTransparencyEffect(amount)|};
            }

            internal static void RestoresTheHatchPair(DrawEventArgs draw) {
                DisplayPipelineAttributes attributes = draw.Display.DisplayPipelineAttributes;
                attributes.GetDiagonalHatchEffect(out float strength, out float width);
                attributes.SetDiagonalHatchEffect(1f, 2f);
                attributes.SetDiagonalHatchEffect(strength, width);
                {|#5:attributes.SetDiagonalHatchEffect(1f, 2f)|};
                attributes.SetDiagonalHatchEffect(width, strength);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("attributes", "SetDitherTransparencyEffect", "1f"),
        Diagnostic().WithLocation(1).WithArguments("attributes", "SetDitherTransparencyEffect", "1f"),
        Diagnostic().WithLocation(2).WithArguments("attributes", "SetDitherTransparencyEffect", "1f"),
        Diagnostic().WithLocation(3).WithArguments("attributes", "SetDitherTransparencyEffect", "1f"),
        Diagnostic().WithLocation(4).WithArguments("attributes", "SetDitherTransparencyEffect", "amount"),
        Diagnostic().WithLocation(5).WithArguments("attributes", "SetDiagonalHatchEffect", "1f"));
}
