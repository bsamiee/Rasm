using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantMemberMappingAnalyzer() : RuleAnalyzer(Descriptors.s_redundantMemberMapping) {
    protected override GeneratedCodeAnalysisFlags GeneratedCode => GeneratedCodeAnalysisFlags.Analyze;

    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Mappers mappers = Mappers.For(compilation);
        INamedTypeSymbol? obsolete = WellKnownTypeProvider.GetOrCreate(compilation).Resolved(typeof(ObsoleteAttribute));
        ISymbol? MemberOf(INamedTypeSymbol owner, string name, StringComparer comparer, bool written)
            => owner.GetMembers().Where(member => comparer.Equals(member.Name, name)).ToImmutableArray() switch {
                [var member] when Marked(member, mappers.Ignore) is null && Marked(member, obsolete) is null && (member, written) is
                    (IFieldSymbol { IsStatic: false, DeclaredAccessibility: Accessibility.Public }, false)
                    or (IFieldSymbol { IsStatic: false, DeclaredAccessibility: Accessibility.Public, IsReadOnly: false }, true)
                    or (IPropertySymbol { IsStatic: false, IsIndexer: false, GetMethod.DeclaredAccessibility: Accessibility.Public }, false)
                    or (IPropertySymbol { IsStatic: false, IsIndexer: false, SetMethod.DeclaredAccessibility: Accessibility.Public }, true) => member,
                _ => null,
            };

        static bool Names(IOperation operation, ISymbol member)
            => operation is not INameOfOperation name || name.Argument switch {
                IPropertyReferenceOperation property => Same(member, property.Property),
                IFieldReferenceOperation field => Same(member, field.Field),
                _ => false,
            };

        static bool Snake(INamedTypeSymbol owner, string input, string output, string? strategy)
            => strategy is "SnakeCase" or "UpperSnakeCase"
            && output.Split('_') is { Length: > 1 } words
            && words.All(word => word.Length > 0 && word.All(c => strategy is "SnakeCase" ? c is >= 'a' and <= 'z' : c is >= 'A' and <= 'Z'))
            && input.SequenceEqual(words.SelectMany(static word => word.Select(static (c, at) => at is 0 ? char.ToUpperInvariant(c) : char.ToLowerInvariant(c))))
            && owner.GetMembers().All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                || (!string.Equals(member.Name, output, StringComparison.Ordinal)
                    && !output.StartsWith(member.Name + "_", StringComparison.Ordinal)
                    && !input.StartsWith(member.Name, StringComparison.Ordinal)));

        return mappers.Property is null ? [] : [new SyntaxRule([SyntaxKind.Attribute], (node, analysis) =>
            node.Parent?.Parent is MethodDeclarationSyntax method
            && analysis.SemanticModel.GetOperation(node, analysis.CancellationToken) is IAttributeOperation {
                Operation: IObjectCreationOperation {
                    Constructor.ContainingType: var attribute, Initializer: null,
                    Arguments: [var first, var second],
                },
            } && Same(attribute, mappers.Property)
            && (first.Parameter?.Ordinal is 0 ? (first.Value, second.Value) : (second.Value, first.Value)) is
                ({ ConstantValue.Value: string fromName } left, { ConstantValue.Value: string toName } right)
            && analysis.SemanticModel.GetDeclaredSymbol(method, analysis.CancellationToken) is IMethodSymbol {
                IsPartialDefinition: true, IsGenericMethod: false,
                ContainingType: var owner, Parameters: [{ RefKind: RefKind.None, Type: INamedTypeSymbol source }],
                ReturnType: INamedTypeSymbol target,
            } symbol
            && mappers.Mapper(owner) is { } mapper
            && source.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
            && target.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
            && target.InstanceConstructors is [{ Parameters.IsEmpty: true }]
            && !Same(source, target)
            && Marked(symbol, mappers.Include) is null
            && mappers.Preference(mapper, "IncludedMembers").Value is null
            && analysis.Options.AnalyzerConfigOptionsProvider.GlobalOptions is var options
            && (!options.TryGetValue("build_property.MapperlyIncludedMembers", out string? visibility) || string.IsNullOrWhiteSpace(visibility))
            && mappers.Preference(mapper, "PropertyNameMappingStrategy") is var strategy
            && (strategy.Type is INamedTypeSymbol values
                ? values.GetMembers().OfType<IFieldSymbol>().FirstOrDefault(item => Equals(item.ConstantValue, strategy.Value))?.Name
                : options.TryGetValue("build_property.MapperlyPropertyNameMappingStrategy", out string? value) ? value : null) is var convention
            && (string.Equals(convention, "CaseInsensitive", StringComparison.OrdinalIgnoreCase) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal) is var comparer
            && (comparer.Equals(fromName, toName) || Snake(source, fromName, toName, convention))
            && !symbol.GetAttributes().Any(other => other.ConstructorArguments is [{ Value: string ignored }, ..]
                && ((Same(other.AttributeClass, mappers.IgnoreSource) && comparer.Equals(ignored, fromName))
                    || (Same(other.AttributeClass, mappers.IgnoreTarget) && comparer.Equals(ignored, toName))))
            && MemberOf(source, fromName, comparer, written: false) is { } input
            && MemberOf(target, toName, StringComparer.Ordinal, written: true) is { } output
            && string.Equals(input.Name, fromName, StringComparison.Ordinal)
            && Names(left, input) && Names(right, output)
                ? [Diagnostic.Create(Descriptors.s_redundantMemberMapping, node.GetLocation(), fromName, toName)]
                : [])];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MemberPathMappingAnalyzer() : RuleAnalyzer(Descriptors.s_memberPathMapping) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        Mappers mappers = Mappers.For(compilation);
        static (IOperation Instance, string Name)? Read(IOperation value)
            => Stripped(value) switch {
                IPropertyReferenceOperation { Property: { IsIndexer: false } property, Instance: { } instance } => (instance, property.Name),
                IFieldReferenceOperation { Instance: { } instance, Field: var field } => (instance, field.Name),
                _ => null,
            };
        static ImmutableArray<string> Projection(IOperation value, ImmutableArray<IOperation> steps, IParameterSymbol source)
            => (Stripped(value), steps) switch {
                (IParameterReferenceOperation { Parameter: var parameter }, []) when Same(parameter, source) => [],
                (ILocalReferenceOperation { Local: var local }, [.. var before, IVariableDeclarationGroupOperation {
                    Declarations: [{ Declarators: [{ Symbol: var declared, Initializer.Value: var initial }] }],
                }]) when Same(local, declared) && SymbolEqualityComparer.IncludeNullability.Equals(Stripped(initial).Type, local.Type) =>
                    Projection(initial, before, source),
                (var member, _) when Read(member) is { } read
                    && (read.Instance.Type?.NullableAnnotation is not NullableAnnotation.Annotated)
                    && read.Instance.Type?.OriginalDefinition.SpecialType is not SpecialType.System_Nullable_T
                    && !member.Syntax.DescendantNodesAndSelf().Any(static node => node.IsKind(SyntaxKind.SuppressNullableWarningExpression))
                    && Projection(read.Instance, steps, source) is { IsDefault: false } parent => parent.Add(read.Name),
                _ => default,
            };
        return mappers.Present
            ? [new BlockRule(block =>
                block.OwningSymbol is IMethodSymbol { IsPartialDefinition: false, PartialDefinitionPart: null, Parameters: [var source] } method
                && mappers.Mapping(method, block.Options.AnalyzerConfigOptionsProvider.GlobalOptions).ReplacesMember
                && block.OperationBlocks.Select(static held => held is IMethodBodyOperation body ? body.BlockBody ?? body.ExpressionBody : held as IBlockOperation).OfType<IBlockOperation>().FirstOrDefault() is { } body
                && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray() is [.. var steps, IReturnOperation { ReturnedValue: { } returned }]
                && SymbolEqualityComparer.IncludeNullability.Equals(Stripped(returned).Type, method.ReturnType)
                && Projection(returned, steps, source) is { IsDefaultOrEmpty: false } path
                    ? [Diagnostic.Create(Descriptors.s_memberPathMapping, returned.Syntax.GetLocation(), string.Join(".", path))]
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
                new SymbolRule([SymbolKind.Method], (symbol, analysis) =>
                    symbol is IMethodSymbol method && mappers.Mapping(method, analysis.Options.AnalyzerConfigOptionsProvider.GlobalOptions).Discovered
                        ? new[] { (Type: method.ReturnType, Allowed: !method.IsPartialDefinition && Optional(method.ReturnType)) }
                            .Concat(method.Parameters.Select(parameter => (parameter.Type, Allowed: Optional(parameter.Type))))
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
