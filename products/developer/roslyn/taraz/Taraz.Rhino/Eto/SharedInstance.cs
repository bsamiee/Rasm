using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceRule() : CompilationStartAnalyzer(Descriptors.CachedInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> fontCaches = host.Members("T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts");
        object? logicalStyle = host.Members("F:Grasshopper2.Eto.Drawing.TextRendering.ResolutionIndependentStyle").OfType<IFieldSymbol>().SingleOrDefault()?.ConstantValue;
        return [
            new AnalyzerAction.MemberReference(
                host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)", "P:Eto.Widget.Style"),
                (operation, analysis) => (operation switch {
                    IInvocationOperation call => Receiver(call),
                    IPropertyReferenceOperation { Instance: var instance, Parent: ISimpleAssignmentOperation assignment } when assignment.Target == operation
                        && assignment.Value.ConstantValue.Value is { } style && style.Equals(logicalStyle) => instance,
                    _ => null,
                }) is { } font && host.Flow(font, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(font).Select(TargetSymbol)
                    .FirstOrDefault(member => IsOneOf(member?.ContainingType, fontCaches)) is { } cached
                    ? [Diagnostic.Create(Descriptors.CachedInstance, font.Syntax.GetLocation(), font.Syntax, DisplayName(cached))]
                    : []),
        ];
    }
}
