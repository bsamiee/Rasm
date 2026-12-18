using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceRule() : CompilationStartAnalyzer(Descriptors.CachedInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:Eto.Drawing.Font") is not { } fontType) return [];

        ImmutableArray<ISymbol> fontCaches = host.Members("T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts");
        ImmutableArray<ISymbol> standardCaches = host.Members(
            "M:Grasshopper2.Eto.Drawing.StandardFonts.Sans(Grasshopper2.Eto.Drawing.FontSize,Eto.Drawing.FontStyle)",
            "M:Grasshopper2.Eto.Drawing.StandardFonts.Mono(Grasshopper2.Eto.Drawing.FontSize,Eto.Drawing.FontStyle)");
        return fontCaches.IsEmpty && standardCaches.IsEmpty
            ? []
            : [
                new AnalyzerAction.MemberReference(
                    host.Members(
                        "M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)",
                        "M:Grasshopper2.Eto.Drawing.TextRendering.WithStyleOf(Eto.Drawing.Font,Eto.Drawing.Font)",
                        "P:Eto.Widget.Style"),
                    (operation, analysis) => (operation switch {
                        IInvocationOperation call => Receiver(call),
                        IPropertyReferenceOperation { Instance: { } instance, Parent: ISimpleAssignmentOperation assignment }
                            when assignment.Target == operation && InheritsFrom(instance.Type, fontType) => instance,
                        _ => null,
                    }) is { } font && host.Flow(font, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(font).Select(TargetSymbol)
                        .FirstOrDefault(member => (IsOneOf(member?.ContainingType, fontCaches) && IsSame(MemberType(member), fontType)) || IsOneOf(member, standardCaches)) is { } cached
                        ? [Diagnostic.Create(Descriptors.CachedInstance, font.Syntax.GetLocation(), font.Syntax, DisplayName(cached))]
                        : []),
            ];
    }
}
