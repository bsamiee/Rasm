using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Mapperly;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MemberPathMappingRule() : CompilationStartAnalyzer(Descriptors.MemberPathMapping) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static held => new MapperlySymbols(held));
        return !mappers.Present ? [] : [
            new AnalyzerAction.OperationBlock(block => {
                if (block.OwningSymbol is IMethodSymbol { IsPartialDefinition: false, PartialDefinitionPart: null, Parameters: [var source] } method
                    && mappers.Mapping(method).ReplacesMember
                    && block.OperationBlocks.Select(static held => held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation)
                        .OfType<IBlockOperation>().FirstOrDefault() is { } body
                    && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray()
                        is [.. var steps, IReturnOperation { ReturnedValue: { } returned }]
                    && SymbolEqualityComparer.IncludeNullability.Equals(SkipConversions(returned).Type, method.ReturnType)
                    && Projection(returned, steps, source) is { IsDefaultOrEmpty: false } path
                    && path.All(member => FindAttribute(member, mappers.Ignore) is null) && mappers.Maps(method, path[0]))
                    block.ReportDiagnostic(Descriptors.MemberPathMapping.With(
                        returned.Syntax.GetLocation(), returned.SemanticModel!, Mapped(source, [.. mappers.Uses(method)], path, block.CancellationToken), block.CancellationToken,
                        string.Join(separator: ".", path.Select(static member => member.Name))));
            }),
        ];
    }

    private static ImmutableArray<Edit> Mapped(
        IParameterSymbol source, ImmutableArray<(IMethodSymbol Mapping, AttributeData Attribute)> uses, ImmutableArray<ISymbol> path, CancellationToken token) {
        ISymbol projection = source.ContainingSymbol;
        ImmutableArray<AttributeSyntax> attributes = [
            .. uses.Select(use => use.Attribute.ApplicationSyntaxReference?.GetSyntax(token)).OfType<AttributeSyntax>()
                .Where(static written => written is { Name: IdentifierNameSyntax, ArgumentList.Arguments: [{ NameEquals: null }, { NameEquals: not null }] }),
        ];
        ImmutableHashSet<SyntaxTree> generated = [
            .. uses.SelectMany(static use => use.Mapping.PartialImplementationPart?.DeclaringSyntaxReferences ?? []).Select(static part => part.SyntaxTree),
        ];
        bool NameLocation(SyntaxReference declaration)
            => declaration.GetSyntax(token).DescendantNodes(descendIntoTrivia: true).OfType<IdentifierNameSyntax>()
                .Any(name => string.Equals(name.Identifier.ValueText, projection.Name, StringComparison.Ordinal) && !attributes.Any(written => written.Contains(name)));
        return attributes.Length != uses.Length ? [] : [
            .. attributes.Select(written => path.Length is 1
                ? Edits.Replace(written, $"MapProperty(nameof({source.Type}.{path:.}), {written.ArgumentList!.Arguments[0].Expression})")
                : Edits.Replace(written, $"MapProperty(nameof(@{source.Type}.{path:.}), {written.ArgumentList!.Arguments[0].Expression})")),
            .. projection.DeclaredAccessibility is Accessibility.Private
                && !projection.ContainingType.DeclaringSyntaxReferences.Where(part => !generated.Contains(part.SyntaxTree)).Any(NameLocation)
                    ? projection.DeclaringSyntaxReferences.Select(part => Edits.Remove(part.GetSyntax(token), token)) : [],
        ];
    }

    private static (IOperation Instance, ISymbol Member)? Read(IOperation value)
        => SkipConversions(value) switch {
            IPropertyReferenceOperation { Property: { IsIndexer: false } property, Instance: { } instance } => (instance, property),
            IFieldReferenceOperation { Instance: { } instance, Field: var field } => (instance, field),
            _ => null,
        };

    private static ImmutableArray<ISymbol> Projection(IOperation value, ImmutableArray<IOperation> steps, IParameterSymbol source)
        => (SkipConversions(value), steps) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, []) when IsSame(parameter, source) => [],
            (ILocalReferenceOperation { Local: var local }, [.. var before, IVariableDeclarationGroupOperation {
                Declarations: [{ Declarators: [{ Symbol: var declared, Initializer.Value: var initial }] }],
            }]) when IsSame(local, declared) && SymbolEqualityComparer.IncludeNullability.Equals(SkipConversions(initial).Type, local.Type)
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
        bool Optional(ITypeSymbol type) => IsSame(type, package.Option);
        bool Carried(ITypeSymbol type) => package.Wrapper(type) && !type.AllInterfaces.Any(static face => face.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T);
        string remedy = package.Kind is null
            ? "validate the source before the mapping"
            : "map success types and call that mapping inside `Map`, `Bind`, or a traversal at the boundary";
        ImmutableArray<IMethodSymbol> runs = [
            .. package.Methods("Run", "RunAsync", "RunSafe", "RunSafeAsync", "RunUnsafe", "RunUnsafeAsync")
                .Where(method => package.Effect(method.ContainingType) || (method.IsStatic && method.Parameters is [var input, ..] && package.Effect(input.Type))),
        ];
        bool Lowered(IInvocationOperation call)
            => OriginalDeclaration(call.TargetMethod) is IMethodSymbol { ReturnType.NullableAnnotation: NullableAnnotation.Annotated }
            && Receiver(call) is { } receiver && SkipConversions(receiver) is IParameterReferenceOperation { Parameter.Type: var held } && Optional(held);
        bool Exhausted(IOperation thrown)
            => thrown is IThrowOperation {
                Exception: { } exception,
                Parent: ISwitchExpressionArmOperation { Pattern: IDiscardPatternOperation, Guard: null, Parent: ISwitchExpressionOperation switched },
            }
            && SkipConversions(exception) is IObjectCreationOperation { Type: { } created } && IsSame(created, unreachable)
            && switched.Arms.All(static arm
                => arm is { Guard: null, Pattern: IDiscardPatternOperation or ITypePatternOperation or IDeclarationPatternOperation or IConstantPatternOperation });
        string? Failed(IOperation operation)
            => operation switch {
                IInvocationOperation { TargetMethod: var called } call
                    when ((OriginalDeclaration(called) is IMethodSymbol method && package.Unwrap(method))
                        || IsOneOf(called, runs) || OverriddenMembersAndSelf(called).Any(held => IsOneOf(held, package.Throws))) && !Lowered(call)
                    => $"unwraps a result through `{called.Name}`",
                IThrowOperation { Exception: { } exception } thrown when !Exhausted(thrown) => $"throws `{SkipConversions(exception).Type?.Name}`",
                IThrowOperation { Exception: null } => "rethrows an exception",
                IConversionOperation { IsImplicit: false, OperatorMethod.Parameters: [{ Type: var source }] } conversion when Carried(source)
                    => $"unwraps a result through `{conversion.Syntax}`",
                _ => null,
            };
        return !mappers.Present ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, analysis) => {
                foreach ((TypeSyntax written, string finding) in
                    from method in mappers.Mapper(symbol) is null ? [] : ((INamedTypeSymbol)symbol).GetMembers().OfType<IMethodSymbol>()
                    where mappers.Mapping(method).Discovered
                    from held in method.Parameters.Where(parameter => !Optional(parameter.Type))
                        .Concat<ISymbol>(method.IsPartialDefinition || !Optional(method.ReturnType) ? [method] : [])
                    from type in new[] { MemberType(held) }.OfType<ITypeSymbol>()
                    where Carried(type)
                    from written in held.DeclaringSyntaxReferences.Select(part => part.GetSyntax(analysis.CancellationToken) switch {
                        MethodDeclarationSyntax { ReturnType: var output } => output,
                        ParameterSyntax { Type: var input } => input,
                        _ => null,
                    }).OfType<TypeSyntax>()
                    select (written, $"{(held is IMethodSymbol ? "returns" : "takes")} `{type.ToDisplayString(s_displayFormat)}`"))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.WrappedMappingResult, written.GetLocation(), finding, remedy));
            }),
            new AnalyzerAction.Operation([OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion], (operation, analysis) => {
                if (analysis.ContainingSymbol is IMethodSymbol method && mappers.Mapping(method).Discovered && Failed(operation) is { } finding)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.WrappedMappingResult, operation.Syntax.GetLocation(), finding, remedy));
            }),
        ];
    }
}
