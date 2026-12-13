using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MemberPathMappingAnalyzer() : RuleAnalyzer(Descriptors.s_memberPathMapping) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Mappers mappers = Mappers.For(compilation);
        static IOperation? ReceiverOf(IOperation value)
            => Stripped(value) switch {
                IPropertyReferenceOperation { Property.IsIndexer: false, Instance: { } instance } => Stripped(instance),
                IFieldReferenceOperation { Instance: { } instance } => Stripped(instance),
                _ => null,
            };
        static bool Projection(IOperation value, ImmutableArray<IOperation> steps, IParameterSymbol source, bool readsMember)
            => (Stripped(value), Chain(Stripped(value), ReceiverOf).Last(), steps) switch {
                (var read, IParameterReferenceOperation { Parameter: var parameter } root, []) =>
                    Same(parameter, source) && (readsMember || read != root),
                (var read, ILocalReferenceOperation { Local: var local } root, [.. var before, IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Symbol: var declared, Initializer.Value: var initial }] }] }])
                    when Same(local, declared) => Projection(initial, before, source, readsMember || read != root),
                _ => false,
            };
        return mappers.Present
            ? [new Rule.Blocks(block =>
                block.OwningSymbol is IMethodSymbol { IsPartialDefinition: false, PartialDefinitionPart: null, Parameters: [var source] } method
                && mappers.Mapping(method, block.Options.AnalyzerConfigOptionsProvider.GlobalOptions).ReplacesMember
                && block.OperationBlocks.Select(static held => held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation).OfType<IBlockOperation>().FirstOrDefault() is { } body
                && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray() is [.. var steps, IReturnOperation { ReturnedValue: { } returned }]
                && SymbolEqualityComparer.Default.Equals(Stripped(returned).Type, method.ReturnType)
                && Projection(returned, steps, source, readsMember: false)
                    ? [Diagnostic.Create(Descriptors.s_memberPathMapping, returned.Syntax.GetLocation(), returned.Syntax)]
                    : [])]
            : [];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WrappedMappingResultAnalyzer() : RuleAnalyzer(Descriptors.s_wrappedMappingResult) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Mappers mappers = Mappers.For(compilation);
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<ISymbol> raisers = Declared(compilation, "M:LanguageExt.Common.Error.Throw", "M:LanguageExt.Common.Error.Throw``1");
        INamedTypeSymbol? unreachable = compilation.GetTypeByMetadataName("System.Diagnostics.UnreachableException");
        bool Optional(ITypeSymbol type) => Same(type, package.Option);
        bool Carried(ITypeSymbol type)
            => package.Wrapper(type) && !type.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T);
        bool Ran(IInvocationOperation call)
            => Same(call.TargetMethod.ContainingAssembly, package.Prelude?.ContainingAssembly) && Receiver(call)?.Type is { } source && package.Effect(source) && !package.Effect(call.TargetMethod.ReturnType);
        static IMethodSymbol Definition(IMethodSymbol called) => (called.AssociatedExtensionImplementation ?? called.ReducedFrom ?? called).OriginalDefinition;
        bool Lowered(IInvocationOperation call)
            => Definition(call.TargetMethod).ReturnType.NullableAnnotation is NullableAnnotation.Annotated
            && Receiver(call) is { } receiver && Stripped(receiver) is IParameterReferenceOperation { Parameter.Type: var held } && Optional(held);
        bool Exhausted(IOperation thrown)
            => thrown is IThrowOperation { Exception: { } exception, Parent: ISwitchExpressionArmOperation { Pattern: IDiscardPatternOperation, Guard: null, Parent: ISwitchExpressionOperation switched } }
            && Stripped(exception) is IObjectCreationOperation { Type: { } created } && Same(created, unreachable)
            && switched.Arms.All(static arm => arm is { Guard: null, Pattern: IDiscardPatternOperation or ITypePatternOperation or IDeclarationPatternOperation or IConstantPatternOperation });
        SyntaxNode? Unwrapped(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var called } call when (package.Unwrap(Definition(called)) || Ran(call) || Overridden(called).Any(held => Among(held, raisers))) && !Lowered(call) =>
                    call.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax { Name: var name } } ? name : call.Syntax,
                IThrowOperation thrown when !Exhausted(thrown) => thrown.Syntax,
                IConversionOperation { IsImplicit: false, OperatorMethod.Parameters: [{ Type: var source }] } conversion when Carried(source) => conversion.Syntax,
                _ => null,
            };
        return mappers.Present && package.Kind is not null
            ? [
                new Rule.Symbols([SymbolKind.Method], (symbol, analysis) =>
                    symbol is IMethodSymbol method && mappers.Mapping(method, analysis.Options.AnalyzerConfigOptionsProvider.GlobalOptions).Discovered
                        ? new[] { (Type: method.ReturnType, Allowed: !method.IsPartialDefinition && Optional(method.ReturnType)) }
                            .Concat(method.Parameters.Select(parameter => (Type: parameter.Type, Allowed: Optional(parameter.Type))))
                            .Where(held => !held.Allowed && Carried(held.Type))
                            .Select(held => Diagnostic.Create(Descriptors.s_wrappedMappingResult, method.Locations.FirstOrDefault(), held.Type.Name))
                        : []),
                new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) =>
                    analysis.ContainingSymbol is IMethodSymbol method && mappers.Mapping(method, analysis.Options.AnalyzerConfigOptionsProvider.GlobalOptions).Discovered
                        && Unwrapped(operation) is { } unwrapped
                        ? [Diagnostic.Create(Descriptors.s_wrappedMappingResult, operation.Syntax.GetLocation(), unwrapped)]
                        : []),
            ]
            : [];
    }
}
