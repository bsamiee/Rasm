using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.Eto;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CachedInstanceRule() : CompilationStartAnalyzer(Descriptors.CachedInstance) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static held => new RhinoCommonSymbols(held));
        if (sdk.SharedInstances.IsEmpty) return [];

        EffectSdk effects = host.Table(static held => new EffectSdk(held));
        ImmutableArray<ISymbol> uses = [
            .. effects.Uses.Where(static use => use is IMethodSymbol { Parameters.Length: 1 }),
            .. host.Members("O:LanguageExt.Prelude.useMaybe", "O:LanguageExt.Prelude.useAsync"),
        ];
        ImmutableArray<ISymbol> style = host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)", "P:Eto.Widget.Style");
        IFieldSymbol? resolution = host.Members("F:Grasshopper2.Eto.Drawing.TextRendering.ResolutionIndependentStyle").OfType<IFieldSymbol>().SingleOrDefault();
        ImmutableArray<ISymbol> plain = host.Members("T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts");

        void Release(IOperation found, OperationAnalysisContext analysis) {
            if (found.SemanticModel is not { } model) return;
            bool owning = IsOneOf(TargetSymbol(found), uses);
            IEnumerable<IOperation> resources = found switch {
                IInvocationOperation call when owning => call.Arguments.Select(static argument => argument.Value),
                IInvocationOperation { Instance: { } receiver } => [receiver],
                IMethodReferenceOperation { Instance: { } receiver } => [receiver],
                IUsingOperation { Resources: not IVariableDeclarationGroupOperation and var resource } => [resource],
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => Initializers(group),
                IUsingDeclarationOperation declaration => Initializers(declaration.DeclarationGroup),
                _ => [],
            };

            foreach (IOperation resource in resources) {
                DataFlow flow = host.Flow(resource, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                ImmutableArray<ISymbol?> origins = [
                    .. TraverseBreadthFirst(
                        [(Value: resource, Origin: false, Wrapped: owning)],
                        row => row.Origin
                            ? Sources(row.Value, row.Wrapped).Select(static value => (value, false, true))
                            : flow.ReachingDefinitions(row.Value).Select(value => (value, true, row.Wrapped)))
                        .Where(static row => row.Origin && !Sources(row.Value, row.Wrapped).Any())
                        .Select(static row => TargetSymbol(row.Value)),
                ];
                if (origins.FirstOrDefault(member => IsOneOf(member, sdk.SharedInstances)) is not { } cached) continue;
                ImmutableArray<Edit> edits = origins.All(member => IsOneOf(member, sdk.SharedInstances)) ? found switch {
                    IUsingDeclarationOperation { Syntax: LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, Declaration: { Variables.Count: 1 } declaration } statement }
                        when statement.UsingKeyword.TrailingTrivia.All(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia))
                        => [Edits.Replace(statement, $"{declaration}{statement.SemicolonToken}")],
                    IInvocationOperation when SkipConversions(resource) is ILocalReferenceOperation or IParameterReferenceOperation
                        && resource is not IConversionOperation { IsImplicit: false }
                        && ExplicitParent(found) is IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement }
                        => [Edits.Remove(statement, analysis.CancellationToken)],
                    _ => [],
                } : [];
                analysis.ReportDiagnostic(Descriptors.CachedInstance.With(
                    resource.Syntax.GetLocation(), model, edits, analysis.CancellationToken, resource.Syntax, DisplayName(cached)));
            }
        }

        return [
            new AnalyzerAction.MemberReference([
                .. sdk.Disposals,
                .. uses,
            ], Release),
            new AnalyzerAction.Operation([OperationKind.Using, OperationKind.UsingDeclaration], Release),
            new AnalyzerAction.MemberReference(style, (found, analysis) => {
                if ((found switch {
                    IInvocationOperation call => Receiver(call),
                    IPropertyReferenceOperation { Instance: var instance, Parent: ISimpleAssignmentOperation set } when set.Target == found
                        && resolution is { ConstantValue: string name } && set.Value.ConstantValue is { HasValue: true, Value: string requested }
                        && string.Equals(name, requested, StringComparison.Ordinal) => instance,
                    _ => null,
                }) is { } receiver
                    && host.Flow(receiver, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(receiver)
                        .Select(TargetSymbol).FirstOrDefault(member => IsOneOf(member?.ContainingType, plain) && IsOneOf(member, sdk.SharedInstances)) is { } cached)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.CachedInstance, receiver.Syntax.GetLocation(), receiver.Syntax, DisplayName(cached)));
            }),
        ];

        static IEnumerable<IOperation> Sources(IOperation origin, bool wrapped)
            => origin switch {
                IInvocationOperation call => Given(call, wrapped),
                IAwaitOperation { Operation: var awaited } => [awaited],
                IAnonymousFunctionOperation { Body: var body } => body.Descendants(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                    .OfType<IReturnOperation>().Select(static returned => returned.ReturnedValue).OfType<IOperation>(),
                _ => [],
            };

        static IEnumerable<IOperation> Given(IInvocationOperation call, bool wrapped)
            => from made in call.TargetMethod.OriginalDefinition.TypeParameters.Concat(call.TargetMethod.OriginalDefinition.ContainingType.TypeParameters)
               let returned = call.TargetMethod.OriginalDefinition.ReturnType
               where !made.HasConstructorConstraint && made.ConstraintTypes.All(static type => type.SpecialType is SpecialType.System_IDisposable)
                   && (wrapped ? ContainsTypeParameter(returned, made) : SymbolEqualityComparer.Default.Equals(returned, made))
               let sources = call.Arguments.Where(argument => argument.Parameter is { OriginalDefinition.Type: var taken }
                       && ContainsTypeParameter(taken is INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var produced } ? produced : taken, made))
                   .Select(static argument => argument.Value)
                   .Concat(call.Instance is { } receiver && made.TypeParameterKind is TypeParameterKind.Type ? [receiver] : []).ToImmutableArray()
               where sources.Length is 1
               select sources[0];

        static IEnumerable<IOperation> Initializers(IVariableDeclarationGroupOperation declared)
            => from declaration in declared.Declarations
               from declarator in declaration.Declarators
               let initializer = declarator.Initializer ?? declaration.Initializer
               where initializer is not null
               select initializer.Value;
    }
}
