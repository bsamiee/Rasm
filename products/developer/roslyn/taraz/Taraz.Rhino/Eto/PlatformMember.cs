using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Grasshopper;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class PlatformMemberRule() : CompilationStartAnalyzer(Descriptors.PlatformTwin, Descriptors.CachedInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? font = host.Type("T:Eto.Drawing.Font");
        ImmutableArray<ISymbol> mac = host.Table(static start => new RhinoCommonSymbols(start)).MacTests;
        ImmutableArray<ISymbol> processes = host.Table(static start => new GrasshopperSymbols(start)).Processes;
        ImmutableArray<ISymbol> application = host.Members("F:Eto.Forms.Keys.Application");
        ImmutableArray<ISymbol> control = host.Members("F:Eto.Forms.Keys.Control");
        ImmutableArray<ISymbol> flagTests = host.Members($"M:{typeof(Enum).FullName}.{nameof(Enum.HasFlag)}(System.Enum)");
        INamedTypeSymbol? keyboard = host.Type("T:Grasshopper2.Extensions.KeyboardExtensionMethods");
        ImmutableArray<IMethodSymbol> includes = GetMethods(keyboard, "HasCommand");
        ImmutableArray<IMethodSymbol> exact = GetMethods(keyboard, "IsControl");
        ImmutableArray<ISymbol> heights = host.Members("M:Grasshopper2.Extensions.EtoFormsMenuExtensionMethods.ComputeLineHeight(Eto.Drawing.Font)");
        ImmutableArray<ISymbol> redraw = host.Members("M:Grasshopper2.Extensions.RhinoCommonExtensionMethods.RedrawAndReturnImmediately(Rhino.RhinoDoc)");
        ImmutableArray<ISymbol> fonts = host.Members("T:Grasshopper2.Eto.Drawing.StandardFonts", "T:Grasshopper2.Eto.Drawing.OsFonts");
        ImmutableArray<ISymbol> logical = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)");
        ImmutableArray<ISymbol> copies = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithStyleOf(Eto.Drawing.Font,Eto.Drawing.Font)");
        ImmutableHashSet<ISymbol> shared = [
            with(DeclarationComparer.s_shared), .. host.Members(MemberRole.SharedInstance),
            .. host.Members("T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts"),
            .. GetMethods(host.Type("T:Grasshopper2.Eto.Drawing.StandardFonts"), "Sans", "Mono").Where(static method => method.Parameters.Length is 2),
        ];

        bool IsCached(ISymbol? member)
            => member is { ContainingType: { } owner } && IsSame(MemberType(member), font) && (shared.Contains(owner) || shared.Contains(member));

        bool UsesLogicalPixels(IOperation receiver, DataFlow flow)
            => flow.ReachingDefinitions(receiver, step => step is IInvocationOperation call && IsOneOf(call.TargetMethod, copies) ? Argument(call, 1) : null)
                is { IsEmpty: false } origins && origins.All(origin => TargetSymbol(origin) is IMethodSymbol method && IsSame(method.ReturnType, font)
                    && (IsOneOf(method.ContainingType, fonts) || IsOneOf(method, logical)));

        bool SelectsModifier(IOperation condition, IOperation onMac, IOperation elsewhere)
            => SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var negated } => SelectsModifier(negated, elsewhere, onMac),
                var test => IsOneOf(TargetSymbol(test), mac) && IsOneOf(TargetSymbol(SkipConversions(onMac)), application) && IsOneOf(TargetSymbol(SkipConversions(elsewhere)), control),
            };

        static Diagnostic Twin(IOperation site, ISymbol replacement, string reason)
            => Diagnostic.Create(Descriptors.PlatformTwin, site.Syntax.GetLocation(), site.Syntax, DisplayName(replacement), reason);

        return [
            new AnalyzerAction.MemberReference([.. logical, .. copies, .. host.Members("P:Eto.Widget.Style")], (operation, analysis)
                => (operation switch {
                    IInvocationOperation call when call.Arguments.All(static argument => !IsNullConstant(argument.Value)) => Receiver(call),
                    IPropertyReferenceOperation { Instance: { } owner } when IsWrite(operation) && InheritsFrom(owner.Type, font) => owner,
                    _ => null,
                }) is { } receiver && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver)
                    .Select(TargetSymbol).FirstOrDefault(IsCached) is { } cached
                    ? [Diagnostic.Create(Descriptors.CachedInstance, receiver.Syntax.GetLocation(), receiver.Syntax, DisplayName(cached))] : []),
            new AnalyzerAction.MemberReference(host.Members("P:Eto.Drawing.Font.LineHeight"), (operation, analysis)
                => heights is [var replacement] && operation is IPropertyReferenceOperation { Instance: { } receiver }
                    && UsesLogicalPixels(receiver, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [Twin(operation, replacement, "the Grasshopper font is measured in logical pixels")] : []),
            new AnalyzerAction.MemberReference(host.Members("M:Rhino.DocObjects.Tables.ViewTable.Redraw"), (operation, analysis)
                => redraw is [var replacement] && operation is IInvocationOperation && ContainingBody(operation) == Root(operation)
                    && OverriddenMembersAndSelf(analysis.ContainingSymbol).Any(member => IsOneOf(member, processes))
                    ? [Twin(operation, replacement, "Grasshopper schedules viewport redraws")] : []),
            new AnalyzerAction.MemberReference(application, (modifier, _)
                => ExplicitParent(modifier) is IConditionalOperation { WhenFalse: { } otherwise } choice && SelectsModifier(choice.Condition, choice.WhenTrue, otherwise)
                    ? ExplicitParent(choice) switch {
                        IArgumentOperation { Parent: IInvocationOperation { Instance: { } keys } call } when includes is [var test]
                            && IsOneOf(call.TargetMethod, flagTests) && IsSame(SkipConversions(keys).Type, modifier.Type)
                            => [Twin(call, test, "the SDK tests the platform modifier while allowing additional modifiers")],
                        IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: null } comparison when exact is [var test]
                            => [Twin(comparison, test, "the SDK tests for exactly the platform modifier")],
                        _ => [],
                    } : []),
        ];
    }
}
