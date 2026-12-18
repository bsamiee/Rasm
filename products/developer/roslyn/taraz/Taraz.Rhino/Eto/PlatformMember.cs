using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PlatformTwinRule() : CompilationStartAnalyzer(Descriptors.PlatformTwin) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> computeLineHeight = host.Members("M:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.ComputeLineHeight(Eto.Drawing.Font)");
        ImmutableArray<ISymbol> redrawImmediately = host.Members("M:Grasshopper2.Extensions.RhinoCommonExtensionMethods.RedrawAndReturnImmediately(Rhino.RhinoDoc)");
        ImmutableArray<ISymbol> hasCommand = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.HasCommand(Eto.Forms.Keys)");
        ImmutableArray<ISymbol> isControl = host.Members("M:Grasshopper2.Extensions.KeyboardExtensionMethods.IsControl(Eto.Forms.Keys)");
        if (computeLineHeight.IsEmpty && redrawImmediately.IsEmpty && hasCommand.IsEmpty && isControl.IsEmpty) return [];

        INamedTypeSymbol? font = computeLineHeight.IsEmpty ? null : host.Type("T:Eto.Drawing.Font");
        ImmutableArray<ISymbol> fontFactories = computeLineHeight.IsEmpty
            ? [] : host.Members("T:Grasshopper2.Eto.Drawing.StandardFonts", "T:Grasshopper2.Eto.Drawing.OsFonts");
        ImmutableArray<ISymbol> logicalText = computeLineHeight.IsEmpty
            ? [] : host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)");
        ImmutableArray<ISymbol> processes = redrawImmediately.IsEmpty ? [] : host.Table(static host => new GrasshopperSymbols(host)).Processes;
        ImmutableArray<ISymbol> macTests = hasCommand.IsEmpty && isControl.IsEmpty ? [] : host.Table(static host => new RhinoCommonSymbols(host)).MacTests;
        ImmutableArray<ISymbol> command = hasCommand.IsEmpty && isControl.IsEmpty ? [] : host.Members("F:Eto.Forms.Keys.Application");
        ImmutableArray<ISymbol> control = hasCommand.IsEmpty && isControl.IsEmpty ? [] : host.Members("F:Eto.Forms.Keys.Control");
        ImmutableArray<ISymbol> flagTests = hasCommand.IsEmpty ? [] : host.Members($"M:{typeof(Enum).FullName}.{nameof(Enum.HasFlag)}(System.Enum)");
        (string Member, ImmutableArray<ISymbol> Replacement, string Reason, Func<IOperation, OperationAnalysisContext, IOperation?> Site)[] rows = [
            ("P:Eto.Drawing.Font.LineHeight", computeLineHeight,
                "the Grasshopper font is measured in logical pixels",
                (operation, analysis) => operation is IPropertyReferenceOperation { Instance: { } receiver }
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver) is { IsEmpty: false } origins
                    && origins.All(origin => TargetSymbol(origin) is IMethodSymbol method && IsSame(method.ReturnType, font)
                        && (IsOneOf(method.ContainingType, fontFactories) || IsOneOf(method, logicalText))) ? operation : null),
            ("M:Rhino.DocObjects.Tables.ViewTable.Redraw", redrawImmediately,
                "Grasshopper schedules viewport redraws",
                (operation, analysis) => operation is IInvocationOperation && ContainingBody(operation) == Root(operation)
                    && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(member => IsOneOf(member, processes)) ? operation : null),
            ("F:Eto.Forms.Keys.Application", hasCommand,
                "the SDK tests the platform modifier while allowing additional modifiers",
                (operation, _) => ModifierTest(operation) is IArgumentOperation { Parent: IInvocationOperation { Instance: { } keys } call }
                    && IsOneOf(call.TargetMethod, flagTests) && IsSame(SkipConversions(keys).Type, operation.Type) ? call : null),
            ("F:Eto.Forms.Keys.Application", isControl,
                "the SDK tests for exactly the platform modifier",
                (operation, _) => ModifierTest(operation) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } comparison ? comparison : null),
        ];

        return from row in rows
               from replacement in row.Replacement
               select new AnalyzerAction.MemberReference(host.Members(row.Member), (operation, analysis) => row.Site(operation, analysis) is { } site
                   ? [Diagnostic.Create(Descriptors.PlatformTwin, site.Syntax.GetLocation(), site.Syntax, DisplayName(replacement), row.Reason)]
                   : []);

        IOperation? ModifierTest(IOperation modifier)
            => ExplicitParent(modifier) is IConditionalOperation { Condition: var condition, WhenTrue: var onMac, WhenFalse: { } elsewhere } choice
                && SelectsPlatformModifier(condition, onMac, elsewhere) ? ExplicitParent(choice) : null;

        bool SelectsPlatformModifier(IOperation condition, IOperation onMac, IOperation elsewhere)
            => SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated } => SelectsPlatformModifier(negated, elsewhere, onMac),
                var test => IsOneOf(TargetSymbol(test), macTests) && IsOneOf(TargetSymbol(SkipConversions(onMac)), command) && IsOneOf(TargetSymbol(SkipConversions(elsewhere)), control),
            };
    }
}
