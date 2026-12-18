using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.Rhino.Grasshopper;
using Taraz.Analyzers.Rhino.RhinoCommon;

namespace Taraz.Analyzers.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PlatformTwinRule() : CompilationStartAnalyzer(Descriptors.PlatformTwin) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        ImmutableArray<ISymbol> style = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)", "P:Eto.Widget.Style");
        IFieldSymbol? resolution = host.Members("F:Grasshopper2.Eto.Drawing.TextRendering.ResolutionIndependentStyle").OfType<IFieldSymbol>().SingleOrDefault();
        ImmutableArray<ISymbol> systemFonts = host.Members("T:Eto.Drawing.SystemFonts");
        ImmutableArray<ISymbol> cachedFonts = [.. systemFonts, .. host.Members("T:Eto.Drawing.Fonts")];
        ImmutableArray<ISymbol> osFonts = host.Members("T:Grasshopper2.Eto.Drawing.OsFonts");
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
            => Stripped(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => Modifiers(inner, negative, positive),
                var test => Among(Target(test), mac) && Among(Target(Stripped(positive)), command) && Among(Target(Stripped(negative)), control),
            };
        bool Selection(IOperation found)
            => Stripped(found) is IConditionalOperation { Condition: var test, WhenTrue: var onMac, WhenFalse: { } elsewhere }
            && Modifiers(test, onMac, elsewhere);
        bool LogicalFont(IOperation origin)
            => Target(origin) is IMethodSymbol method && Same(method.ReturnType, font)
            && (Same(method.ContainingType, standardFonts) || Among(method, style));

        return [
            new AnalyzerAction.MemberReference(style, (found, analysis) => {
                if ((found switch {
                    IInvocationOperation call => Receiver(call),
                    IPropertyReferenceOperation { Instance: var instance, Parent: ISimpleAssignmentOperation set } when set.Target == found
                        && resolution is { ConstantValue: string name } && set.Value.ConstantValue is { HasValue: true, Value: string requested }
                        && string.Equals(name, requested, StringComparison.Ordinal) => instance,
                    _ => null,
                }) is { } receiver
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver)
                        .Select(Target).FirstOrDefault(member => Among(member?.ContainingType, cachedFonts) && Among(member, sdk.SharedInstances)) is { } cached)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, receiver.Syntax.GetLocation(), receiver.Syntax,
                        Among(cached.ContainingType, systemFonts) && osFonts is [var owned] ? owned.Name : font?.Name ?? "Font",
                        "the resolution-independent style mutates a font shared by other callers"));
            }),
            new AnalyzerAction.MemberReference(lineHeights, (found, analysis) => {
                if (computeLineHeight is not null && found is IPropertyReferenceOperation { Instance: { } receiver }
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && origins.All(LogicalFont))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, found.Syntax.GetLocation(), found.Syntax, Label(computeLineHeight),
                        "the Grasshopper font is measured in logical pixels"));
            }),
            new AnalyzerAction.MemberReference(redraws, (found, analysis) => {
                if (redrawImmediately is not null && Overridden(analysis.ContainingSymbol).Any(member => Among(member, process))
                    && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, found.Syntax.GetLocation(), found.Syntax, Label(redrawImmediately),
                        "Grasshopper schedules viewport redraws"));
            }),
            new AnalyzerAction.MemberReference(flags, (found, analysis) => {
                if (includes is not null && found is IInvocationOperation { Instance: { } keys } call && Same(Stripped(keys).Type, command.FirstOrDefault()?.ContainingType)
                    && Argument(call, 0) is { } mask && Selection(mask))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, call.Syntax.GetLocation(), call.Syntax, Label(includes),
                        "the SDK tests the platform modifier while allowing additional modifiers"));
            }),
            new AnalyzerAction.Operation([OperationKind.Binary], (found, analysis) => {
                if (equals is not null && found is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } comparison
                    && (Selection(comparison.LeftOperand) || Selection(comparison.RightOperand)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.PlatformTwin, comparison.Syntax.GetLocation(), comparison.Syntax, Label(equals),
                        "the SDK tests for exactly the platform modifier"));
            }),
        ];
    }
}
