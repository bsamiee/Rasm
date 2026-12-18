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
        RhinoCommonSymbols sdk = host.Table(static host => new RhinoCommonSymbols(host));
        ImmutableArray<ISymbol> fontCaches = host.Members("T:Eto.Drawing.SystemFonts", "T:Eto.Drawing.Fonts");
        object? logicalStyle = host.Members("F:Grasshopper2.Eto.Drawing.TextRendering.ResolutionIndependentStyle").OfType<IFieldSymbol>().SingleOrDefault()?.ConstantValue;
        return sdk.SharedInstances.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference(sdk.Disposals, (operation, analysis) => Releases(operation, operation switch {
                IInvocationOperation { Instance: { } receiver } => [receiver],
                IMethodReferenceOperation { Instance: { } receiver } => [receiver],
                _ => [],
            }, isWrapped: false, analysis)),
            new AnalyzerAction.MemberReference([
                .. host.Table(static host => new EffectSdk(host)).Uses.Where(static use => use is IMethodSymbol { Parameters.Length: 1 }),
                .. host.Members("O:LanguageExt.Prelude.useMaybe", "O:LanguageExt.Prelude.useAsync"),
            ], (operation, analysis) => operation is IInvocationOperation call ? Releases(call, call.Arguments.Select(static argument => argument.Value), isWrapped: true, analysis) : []),
            new AnalyzerAction.Operation([OperationKind.Using, OperationKind.UsingDeclaration], (operation, analysis) => Releases(operation, operation switch {
                IUsingOperation { Resources: IVariableDeclarationGroupOperation group } => InitialValues(group),
                IUsingOperation { Resources: var resource } => [resource],
                IUsingDeclarationOperation { DeclarationGroup: var group } => InitialValues(group),
                _ => [],
            }, isWrapped: false, analysis)),
            new AnalyzerAction.MemberReference(
                host.Members("M:Grasshopper2.Eto.Drawing.TextRendering.WithResolutionIndependentText(Eto.Drawing.Font)", "P:Eto.Widget.Style"),
                (operation, analysis) => (operation switch {
                    IInvocationOperation call => Receiver(call),
                    IPropertyReferenceOperation { Instance: var instance, Parent: ISimpleAssignmentOperation assignment } when assignment.Target == operation
                        && assignment.Value.ConstantValue.Value is { } style && style.Equals(logicalStyle) => instance,
                    _ => null,
                }) is { } font && host.Flow(font, analysis.GetControlFlowGraph(), analysis.CancellationToken).ReachingDefinitions(font).Select(TargetSymbol)
                    .FirstOrDefault(member => IsOneOf(member?.ContainingType, fontCaches) && IsShared(member)) is { } shared
                    ? [Diagnostic.Create(Descriptors.CachedInstance, font.Syntax.GetLocation(), font.Syntax, DisplayName(shared))]
                    : []),
        ];

        bool IsShared(ISymbol? member) => IsOneOf(member, sdk.SharedInstances);

        IEnumerable<Diagnostic> Releases(IOperation release, IEnumerable<IOperation> resources, bool isWrapped, OperationAnalysisContext analysis)
            => release.SemanticModel is not { } model ? [] :
               from resource in resources
               let flow = host.Flow(resource, analysis.GetControlFlowGraph(), analysis.CancellationToken)
               let origins = TraverseBreadthFirst(
                       flow.ReachingDefinitions(resource).Select(value => (Value: value, IsWrapped: isWrapped)),
                       row => Sources(row.Value, row.IsWrapped).SelectMany(source => flow.ReachingDefinitions(source)).Select(static value => (Value: value, IsWrapped: true)))
                   .Where(static row => !Sources(row.Value, row.IsWrapped).Any())
                   .Select(static row => TargetSymbol(row.Value)).ToImmutableArray()
               from shared in origins.OfType<ISymbol>().Where(IsShared).Take(1)
               let edits = release switch {
                   _ when !origins.All(IsShared) => ImmutableArray<Edit>.Empty,
                   IUsingDeclarationOperation { Syntax: LocalDeclarationStatementSyntax { AwaitKeyword.RawKind: 0, Declaration: { Variables.Count: 1 } declaration } statement }
                       when statement.UsingKeyword.TrailingTrivia.All(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia))
                       => [Edits.Replace(statement, $"{declaration}{statement.SemicolonToken}")],
                   IInvocationOperation when SkipConversions(resource) is ILocalReferenceOperation or IParameterReferenceOperation
                       && resource is not IConversionOperation { IsImplicit: false }
                       && ExplicitParent(release) is IExpressionStatementOperation { Parent: IBlockOperation, Syntax: ExpressionStatementSyntax statement }
                       => [Edits.Remove(statement, analysis.CancellationToken)],
                   _ => [],
               }
               select Descriptors.CachedInstance.With(resource.Syntax.GetLocation(), model, edits, analysis.CancellationToken, resource.Syntax, DisplayName(shared));
    }

    private static IEnumerable<IOperation> InitialValues(IVariableDeclarationGroupOperation declarations)
        => from declaration in declarations.Declarations
           from declarator in declaration.Declarators
           let initializer = declarator.Initializer ?? declaration.Initializer
           where initializer is not null
           select initializer.Value;

    private static IEnumerable<IOperation> Sources(IOperation origin, bool isWrapped)
        => origin switch {
            IInvocationOperation { TargetMethod.OriginalDefinition: { ReturnType: var returnType, ContainingType: var containingType } method } call
                => from parameter in method.TypeParameters.Concat(containingType.TypeParameters)
                   where !parameter.HasConstructorConstraint && parameter.ConstraintTypes.All(static type => type.SpecialType is SpecialType.System_IDisposable)
                       && (SymbolEqualityComparer.Default.Equals(returnType, parameter) || (isWrapped && ContainsTypeParameter(returnType, parameter)))
                   let inputs = call.Arguments.Where(argument => argument.Parameter is { OriginalDefinition.Type: var type }
                           && ContainsTypeParameter((type as INamedTypeSymbol)?.DelegateInvokeMethod?.ReturnType ?? type, parameter))
                       .Select(static argument => argument.Value)
                       .Concat(call.Instance is { } receiver && parameter.TypeParameterKind is TypeParameterKind.Type ? [receiver] : []).ToImmutableArray()
                   where inputs.Length is 1
                   select inputs[0],
            IAwaitOperation { Operation: var awaited } => [awaited],
            IAnonymousFunctionOperation { Body: var body } => body.Descendants(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<IReturnOperation>().Select(static exit => exit.ReturnedValue).OfType<IOperation>(),
            _ => [],
        };
}
