using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Analyzers.LanguageExt;

namespace Taraz.Analyzers.Mapperly;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MemberPathMappingRule() : CompilationStartAnalyzer(Descriptors.MemberPathMapping) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static held => new MapperlySymbols(held));
        return [
            new AnalyzerAction.OperationBlock(block => {
                if (block.OwningSymbol is IMethodSymbol { IsPartialDefinition: false, PartialDefinitionPart: null, Parameters: [var source] } method
                    && mappers.Mapping(method).ReplacesMember
                    && block.OperationBlocks.Select(static held => held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation)
                        .OfType<IBlockOperation>().FirstOrDefault() is { } body
                    && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray()
                        is [.. var steps, IReturnOperation { ReturnedValue: { } returned }]
                    && SymbolEqualityComparer.IncludeNullability.Equals(Stripped(returned).Type, method.ReturnType)
                    && Projection(returned, steps, source) is { IsDefaultOrEmpty: false } path
                    && path.All(member => Marked(member, mappers.Ignore) is null) && mappers.Maps(method, path[0]))
                    block.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.MemberPathMapping, returned.Syntax.GetLocation(), string.Join(separator: ".", path.Select(static member => member.Name))));
            }),
        ];
    }

    private static (IOperation Instance, ISymbol Member)? Read(IOperation value)
        => Stripped(value) switch {
            IPropertyReferenceOperation { Property: { IsIndexer: false } property, Instance: { } instance } => (instance, property),
            IFieldReferenceOperation { Instance: { } instance, Field: var field } => (instance, field),
            _ => null,
        };

    private static ImmutableArray<ISymbol> Projection(IOperation value, ImmutableArray<IOperation> steps, IParameterSymbol source)
        => (Stripped(value), steps) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, []) when Same(parameter, source) => [],
            (ILocalReferenceOperation { Local: var local }, [.. var before, IVariableDeclarationGroupOperation {
                Declarations: [{ Declarators: [{ Symbol: var declared, Initializer.Value: var initial }] }],
            }]) when Same(local, declared) && SymbolEqualityComparer.IncludeNullability.Equals(Stripped(initial).Type, local.Type)
                => Projection(initial, before, source),
            (var member, _) when Read(member) is { } read
                && read.Instance.Type?.NullableAnnotation is not NullableAnnotation.Annotated
                && read.Instance.Type?.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T
                && !member.Syntax.DescendantNodesAndSelf().Any(static node => node.IsKind(SyntaxKind.SuppressNullableWarningExpression))
                && Projection(read.Instance, steps, source) is { IsDefault: false } parent => parent.Add(read.Member),
            _ => default,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WrappedMappingResultRule() : CompilationStartAnalyzer(Descriptors.WrappedMappingResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static held => new MapperlySymbols(held));
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol? unreachable = host.Type("T:System.Diagnostics.UnreachableException");
        bool Optional(ITypeSymbol type) => Same(type, package.Option);
        bool Carried(ITypeSymbol type)
            => package.Wrapper(type) && !type.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T);
        ImmutableArray<ISymbol> runs = [
            .. package.Runs,
            .. package.Methods("Run", "RunAsync", "RunSafe", "RunSafeAsync", "RunUnsafe", "RunUnsafeAsync")
                .Where(method => package.Effect(method.ContainingType) || (method.IsStatic && method.Parameters is [var input, ..] && package.Effect(input.Type))),
        ];
        bool Lowered(IInvocationOperation call)
            => Declaration(call.TargetMethod) is IMethodSymbol { ReturnType.NullableAnnotation: NullableAnnotation.Annotated }
            && Receiver(call) is { } receiver && Stripped(receiver) is IParameterReferenceOperation { Parameter.Type: var held } && Optional(held);
        bool Exhausted(IOperation thrown)
            => thrown is IThrowOperation {
                Exception: { } exception,
                Parent: ISwitchExpressionArmOperation { Pattern: IDiscardPatternOperation, Guard: null, Parent: ISwitchExpressionOperation switched }
            }
            && Stripped(exception) is IObjectCreationOperation { Type: { } created } && Same(created, unreachable)
            && switched.Arms.All(static arm
                => arm is { Guard: null, Pattern: IDiscardPatternOperation or ITypePatternOperation or IDeclarationPatternOperation or IConstantPatternOperation });
        SyntaxNode? Unwrapped(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var called } call
                    when ((Declaration(called) is IMethodSymbol method && package.Unwrap(method))
                        || Among(called, runs) || Overridden(called).Any(held => Among(held, package.Throws))) && !Lowered(call)
                    => call.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: var name } } ? name : call.Syntax,
                IThrowOperation thrown when !Exhausted(thrown) => thrown.Syntax,
                IConversionOperation { IsImplicit: false, OperatorMethod.Parameters: [{ Type: var source }] } conversion when Carried(source) => conversion.Syntax,
                _ => null,
            };
        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol method && mappers.Mapping(method).Discovered)
                    foreach (ITypeSymbol carried in method.Parameters.Select(parameter => (parameter.Type, Allowed: Optional(parameter.Type)))
                        .Prepend((Type: method.ReturnType, Allowed: !method.IsPartialDefinition && Optional(method.ReturnType)))
                        .Where(held => !held.Allowed && Carried(held.Type)).Select(static held => held.Type))
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.WrappedMappingResult, method.Locations.FirstOrDefault(), carried.Name));
            }),
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) => {
                if (analysis.ContainingSymbol is IMethodSymbol method && mappers.Mapping(method).Discovered && Unwrapped(operation) is { } unwrapped)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.WrappedMappingResult, operation.Syntax.GetLocation(), unwrapped));
            }),
        ];
    }
}
