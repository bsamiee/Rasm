using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PlatformTwinRule() : CompilationStartAnalyzer(Descriptors.PlatformTwin) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> logical = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)");
        INamedTypeSymbol? standardFonts = host.Type("T:Grasshopper2.Eto.Drawing.StandardFonts");
        INamedTypeSymbol? font = host.Type("T:Eto.Drawing.Font");
        ImmutableArray<ISymbol> lineHeights = host.Members("P:Eto.Drawing.Font.LineHeight");
        ISymbol? computeLineHeight = host.Members("M:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.ComputeLineHeight(Eto.Drawing.Font)").FirstOrDefault();
        ImmutableArray<ISymbol> redraws = host.Members("M:Rhino.DocObjects.Tables.ViewTable.Redraw");
        ISymbol? redrawImmediately = host.Members("M:Grasshopper2.Extensions.RhinoCommonExtensionMethods.RedrawAndReturnImmediately(Rhino.RhinoDoc)").FirstOrDefault();
        ImmutableArray<ISymbol> process = host.Table(static held => new GrasshopperSymbols(held)).Processes;
        ImmutableArray<ISymbol> mac = host.Members("P:Rhino.Runtime.HostUtils.RunningOnOSX", "M:System.OperatingSystem.IsMacOS");
        ImmutableArray<ISymbol> command = host.Members("F:Eto.Forms.Keys.Application");
        ImmutableArray<ISymbol> control = host.Members("F:Eto.Forms.Keys.Control");
        ImmutableArray<ISymbol> flags = host.Members($"M:{typeof(Enum).FullName}.{nameof(Enum.HasFlag)}(System.Enum)");
        ISymbol? includes = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.HasCommand(Eto.Forms.Keys)").FirstOrDefault();
        ISymbol? equals = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.IsControl(Eto.Forms.Keys)").FirstOrDefault();

        bool Modifiers(IOperation condition, IOperation positive, IOperation negative)
            => SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => Modifiers(inner, negative, positive),
                var test => IsOneOf(TargetSymbol(test), mac) && IsOneOf(TargetSymbol(SkipConversions(positive)), command) && IsOneOf(TargetSymbol(SkipConversions(negative)), control),
            };
        bool LogicalFont(IOperation origin)
            => TargetSymbol(origin) is IMethodSymbol method && IsSame(method.ReturnType, font)
            && (IsSame(method.ContainingType, standardFonts) || IsOneOf(method, logical));

        return [
            new AnalyzerAction.MemberReference(lineHeights, (found, analysis) => {
                if (computeLineHeight is not null && found is IPropertyReferenceOperation { Instance: { } receiver }
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && origins.All(LogicalFont))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, found.Syntax.GetLocation(), found.Syntax, DisplayName(computeLineHeight),
                        "the Grasshopper font is measured in logical pixels"));
            }),
            new AnalyzerAction.MemberReference(redraws, (found, analysis) => {
                if (redrawImmediately is not null && found is IInvocationOperation && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(member => IsOneOf(member, process))
                    && !IsInside<IAnonymousFunctionOperation>(found) && !IsInside<ILocalFunctionOperation>(found))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, found.Syntax.GetLocation(), found.Syntax, DisplayName(redrawImmediately),
                        "Grasshopper schedules viewport redraws"));
            }),
            new AnalyzerAction.MemberReference(command, (found, analysis) => {
                if (ExplicitParent(found) is IConditionalOperation { Condition: var test, WhenTrue: var onMac, WhenFalse: { } elsewhere } selection && Modifiers(test, onMac, elsewhere)
                    && ((IOperation Site, ISymbol Member, string Reason)?)(ExplicitParent(selection) switch {
                        IArgumentOperation { Parent: IInvocationOperation { Instance: { } keys } call }
                            when includes is not null && IsOneOf(call.TargetMethod, flags) && IsSame(SkipConversions(keys).Type, TargetSymbol(found)?.ContainingType)
                            => (call, includes, "the SDK tests the platform modifier while allowing additional modifiers"),
                        IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } comparison when equals is not null
                            => (comparison, equals, "the SDK tests for exactly the platform modifier"),
                        _ => null,
                    }) is var (site, member, reason))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, site.Syntax.GetLocation(), site.Syntax, DisplayName(member), reason));
            }),
        ];
    }
}
