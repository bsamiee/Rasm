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
        MapperlySymbols mappers = host.Table(static start => new MapperlySymbols(start));
        return mappers.MapperAttribute is null ? [] : [new AnalyzerAction.NamedType(owner => mappers.FindMapper(owner) is null ? null : new Projections(owner, mappers))];
    }

    private sealed class Projections(INamedTypeSymbol owner, MapperlySymbols mappers) : ScopeAnalyzer<Diagnostic, SymbolAnalysisContext> {
        internal override bool ReadsBlocks => true;

        protected override IEnumerable<Diagnostic> Facts(OperationBlockAnalysisContext block)
            => block.OwningSymbol is IMethodSymbol { PartialDefinitionPart: null, Parameters: [var source] } method && IsSame(method.ContainingType, owner)
                && mappers.IsMemberProjection(method)
                && block.OperationBlocks.OfType<IMethodBodyOperation>().Select(static methodBody => methodBody.BlockBody ?? methodBody.ExpressionBody)
                    .Concat(block.OperationBlocks.OfType<IBlockOperation>()).OfType<IBlockOperation>().FirstOrDefault() is { } body
                && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray()
                    is [.. var steps, IReturnOperation { ReturnedValue: { SemanticModel: { } model } returned }]
                && SymbolEqualityComparer.IncludeNullability.Equals(SkipConversions(returned).Type, method.ReturnType)
                && MemberPath(returned, steps, source) is { IsDefaultOrEmpty: false } path && path.All(member => FindAttribute(member, mappers.Ignore) is null)
                && mappers.Uses(method).ToImmutableArray() is var uses && uses.All(use => FindAttribute(use.Mapping, mappers.IncludeConfiguration) is null
                    && !MapperlySymbols.IsIgnored(use.Mapping, mappers.IgnoreSource, path[0].Name, StringComparer.Ordinal))
                    ? [
                        Descriptors.MemberPathMapping.With(
                            returned.Syntax.GetLocation(), model, MapMemberPath(source, uses, path, block.CancellationToken), block.CancellationToken,
                            string.Join(separator: ".", path.Select(static member => member.Name))),
                    ]
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Diagnostic> facts, SymbolAnalysisContext end) => facts;
    }

    private static ImmutableArray<ISymbol> MemberPath(IOperation value, ImmutableArray<IOperation> steps, IParameterSymbol source)
        => (SkipConversions(value), steps) switch {
            (IParameterReferenceOperation { Parameter: var parameter }, []) when IsSame(parameter, source) => [],
            (ILocalReferenceOperation { Local: var local }, [.. var earlier, IVariableDeclarationGroupOperation {
                Declarations: [{ Declarators: [{ Symbol: var declared, Initializer.Value: var initial }] }],
            }]) when IsSame(local, declared) && SymbolEqualityComparer.IncludeNullability.Equals(SkipConversions(initial).Type, local.Type)
                => MemberPath(initial, earlier, source),
            (IMemberReferenceOperation { Instance: { } instance, Member: var member and (IFieldSymbol or IPropertySymbol { IsIndexer: false }) } read, _)
                when instance.Type is { NullableAnnotation: not NullableAnnotation.Annotated, OriginalDefinition.SpecialType: not SpecialType.System_Nullable_T }
                && !read.Syntax.DescendantNodesAndSelf().Any(static node => node.IsKind(SyntaxKind.SuppressNullableWarningExpression))
                && MemberPath(instance, steps, source) is { IsDefault: false } parent => parent.Add(member),
            _ => default,
        };

    private static ImmutableArray<Edit> MapMemberPath(
        IParameterSymbol source, ImmutableArray<(IMethodSymbol Mapping, AttributeData Attribute)> uses, ImmutableArray<ISymbol> path, CancellationToken token) {
        ISymbol projection = source.ContainingSymbol;
        ImmutableArray<AttributeSyntax> attributes = [
            .. uses.Select(use => use.Attribute.ApplicationSyntaxReference?.GetSyntax(token)).OfType<AttributeSyntax>()
                .Where(static attribute => attribute is { Name: IdentifierNameSyntax, ArgumentList.Arguments: [{ NameEquals: null }, { NameEquals: not null }] }),
        ];
        if (attributes.Length != uses.Length) return [];

        IEnumerable<IdentifierNameSyntax> otherNames =
            from part in projection.ContainingType.DeclaringSyntaxReferences
            where !uses.Any(use => use.Mapping.PartialImplementationPart?.DeclaringSyntaxReferences.Any(generated => generated.SyntaxTree == part.SyntaxTree) is true)
            from name in part.GetSyntax(token).DescendantNodes(descendIntoTrivia: true).OfType<IdentifierNameSyntax>()
            where string.Equals(name.Identifier.ValueText, projection.Name, StringComparison.Ordinal) && !attributes.Any(attribute => attribute.Contains(name))
            select name;
        return [
            .. attributes.Select(attribute => path.Length is 1
                ? Edits.Replace(attribute, $"MapProperty(nameof({source.Type}.{path:.}), {attribute.ArgumentList!.Arguments[0].Expression})")
                : Edits.Replace(attribute, $"MapProperty(nameof(@{source.Type}.{path:.}), {attribute.ArgumentList!.Arguments[0].Expression})")),
            .. projection.DeclaredAccessibility is Accessibility.Private && !otherNames.Any()
                ? projection.DeclaringSyntaxReferences.Select(part => Edits.Remove(part.GetSyntax(token), token)) : [],
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class WrappedMappingResultRule() : CompilationStartAnalyzer(Descriptors.WrappedMappingResult) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static start => new MapperlySymbols(start));
        if (mappers.MapperAttribute is null) return [];

        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol? unreachable = host.Type("T:System.Diagnostics.UnreachableException");
        string remedy = package.Kind is null
            ? "validate the source before the mapping"
            : "map success types and call that mapping inside `Map`, `Bind`, or a traversal at the boundary";
        return [new AnalyzerAction.NamedType(owner => mappers.FindMapper(owner) is null ? null : new WrappedMappings(owner, mappers, package, unreachable, remedy))];
    }

    private sealed class WrappedMappings(
        INamedTypeSymbol owner, MapperlySymbols mappers, LanguageExtSymbols package, INamedTypeSymbol? unreachable, string remedy) : ScopeAnalyzer<Diagnostic, SymbolAnalysisContext> {
        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion];

        protected override IEnumerable<Diagnostic> Facts(IOperation operation, OperationAnalysisContext analysis)
            => analysis.ContainingSymbol is IMethodSymbol method && IsSame(method.ContainingType, owner) && mappers.IsMapping(method)
                && (operation switch {
                    IInvocationOperation call
                        when ((OriginalDeclaration(call.TargetMethod) is IMethodSymbol declared && package.IsUnwrap(declared))
                            || IsOneOf(call.TargetMethod, package.Runs) || IsOneOf(call.TargetMethod, package.TryRuns)
                            || OverriddenMembersAndSelf(call.TargetMethod).Any(member => IsOneOf(member, package.ErrorThrows)))
                        && !(OriginalDeclaration(call.TargetMethod) is IMethodSymbol { ReturnType: var lowered }
                            && (lowered.NullableAnnotation is NullableAnnotation.Annotated || lowered.OriginalDefinition.SpecialType is SpecialType.System_Nullable_T)
                            && Receiver(call) is { } receiver && SkipConversions(receiver) is IParameterReferenceOperation { Parameter.Type: var parameterType }
                            && IsOption(parameterType))
                        => $"unwraps a result through `{call.TargetMethod.Name}`",
                    IThrowOperation { Exception: null } => "rethrows an exception",
                    IThrowOperation { Exception: { } exception } thrown
                        when !(thrown.Parent is ISwitchExpressionArmOperation { Pattern: IDiscardPatternOperation, Guard: null, Parent: ISwitchExpressionOperation { Arms: var arms } }
                            && SkipConversions(exception) is IObjectCreationOperation { Type: var type } && IsSame(type, unreachable)
                            && arms.All(static arm
                                => arm is { Guard: null, Pattern: IDiscardPatternOperation or ITypePatternOperation or IDeclarationPatternOperation or IConstantPatternOperation }))
                        => $"throws `{SkipConversions(exception).Type?.Name}`",
                    IConversionOperation { IsImplicit: false, OperatorMethod.Parameters: [{ Type: var source }] } conversion when IsWrapper(source)
                        => $"unwraps a result through `{conversion.Syntax}`",
                    _ => null,
                }) is { } finding
                    ? [Diagnostic.Create(Descriptors.WrappedMappingResult, operation.Syntax.GetLocation(), finding, remedy)]
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Diagnostic> facts, SymbolAnalysisContext end)
            => package.Kind is null ? facts : facts.Concat(
                from method in owner.GetMembers().OfType<IMethodSymbol>()
                where mappers.IsMapping(method)
                from declared in method.Parameters.Where(parameter => !IsOption(parameter.Type))
                    .Concat<ISymbol>(method.IsPartialDefinition || !IsOption(method.ReturnType) ? [method] : [])
                let type = MemberType(declared)
                where type is not null && IsWrapper(type)
                let name = type.ToDisplayString(s_displayFormat)
                from declaration in declared.DeclaringSyntaxReferences
                from finding in declaration.GetSyntax(end.CancellationToken) switch {
                    MethodDeclarationSyntax { ReturnType: var output } => [(Type: output, Text: $"returns `{name}`")],
                    ParameterSyntax { Type: { } input } => [(Type: input, Text: $"takes `{name}`")],
                    _ => Enumerable.Empty<(TypeSyntax Type, string Text)>(),
                }
                select Diagnostic.Create(Descriptors.WrappedMappingResult, finding.Type.GetLocation(), finding.Text, remedy));

        private bool IsOption(ITypeSymbol type) => IsSame(type, package.Option);

        private bool IsWrapper(ITypeSymbol type)
            => package.IsKind(type) && !type.AllInterfaces.Any(static contract => contract.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T);
    }
}
