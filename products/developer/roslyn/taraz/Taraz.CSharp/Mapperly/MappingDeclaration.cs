using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Mapperly;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MappingDeclarationRule() : CompilationStartAnalyzer(Descriptors.MemberPathMapping, Descriptors.WrappedMappingResult, Descriptors.RedundantMemberMapping) {
    private sealed class Mappings(
        CompilationStart host, INamedTypeSymbol owner, AttributeData mapper, MapperlySymbols mappers, LanguageExtSymbols package, INamedTypeSymbol? unreachable, string remedy)
        : ScopeAnalyzer<Diagnostic, SymbolAnalysisContext> {
        private readonly ImmutableHashSet<IMethodSymbol> _mappings = [
            with(DeclarationComparer.s_shared),
            .. owner.GetMembers().OfType<IMethodSymbol>().Where(method => mappers.IsMapping(method, mapper)),
        ];

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.Invocation, OperationKind.Throw, OperationKind.Conversion];

        internal override bool ReadsBlocks => true;

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<Diagnostic> facts, SymbolAnalysisContext end)
            => facts.Concat(WrappedTypes(end.CancellationToken)).Concat(mappers.HasIncludedMembers(mapper) ? [] : RedundantMembers(end.CancellationToken));

        // --- [RESULTS]

        protected override IEnumerable<Diagnostic> Facts(IOperation operation, OperationAnalysisContext analysis)
            => analysis.ContainingSymbol is IMethodSymbol method && _mappings.Contains(method) && !IsCapturedAsSyntax(operation, host)
                && (operation switch {
                    IInvocationOperation call
                        when OriginalDeclaration(call.TargetMethod) is IMethodSymbol declared && (package.IsUnwrap(declared)
                            || IsOneOf(call.TargetMethod, package.Runs) || IsOneOf(call.TargetMethod, package.TryRuns)
                            || OverriddenMembersAndSelf(call.TargetMethod).Any(member => IsOneOf(member, package.ErrorThrows)))
                        && !(declared.ReturnType is var lowered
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
                    IConversionOperation {
                        IsImplicit: false, Type: var result,
                        OperatorMethod.Parameters: [{ Type: INamedTypeSymbol { TypeArguments: [.., var element] } source }],
                    } conversion
                        when IsWrapper(source) && SymbolEqualityComparer.Default.Equals(result, element)
                        => $"unwraps a result through `{conversion.Syntax}`",
                    _ => null,
                }) is { } finding
                    ? [Diagnostic.Create(Descriptors.WrappedMappingResult, operation.Syntax.GetLocation(), finding, remedy)]
                    : [];

        private IEnumerable<Diagnostic> WrappedTypes(CancellationToken token)
            => package.Kind is null ? [] :
                from method in _mappings
                from declared in method.Parameters.Where(parameter => !IsOption(parameter.Type))
                    .Concat<ISymbol>(method.IsPartialDefinition || !IsOption(method.ReturnType) ? [method] : [])
                let type = MemberType(declared)
                where type is not null && IsWrapper(type)
                let name = type.ToDisplayString(s_displayFormat)
                from declaration in declared.DeclaringSyntaxReferences
                from finding in declaration.GetSyntax(token) switch {
                    MethodDeclarationSyntax { ReturnType: var output } => [(Type: output, Text: $"returns `{name}`")],
                    ParameterSyntax { Type: { } input } => [(Type: input, Text: $"takes `{name}`")],
                    _ => Enumerable.Empty<(TypeSyntax Type, string Text)>(),
                }
                select Diagnostic.Create(Descriptors.WrappedMappingResult, finding.Type.GetLocation(), finding.Text, remedy);

        private bool IsOption(ITypeSymbol type) => IsSame(type, package.Option);

        private bool IsWrapper(ITypeSymbol type)
            => package.IsKind(type) && !type.AllInterfaces.Any(static contract => contract.OriginalDefinition.SpecialType is SpecialType.System_Collections_Generic_IEnumerable_T);

        // --- [MEMBER_PATHS]

        protected override IEnumerable<Diagnostic> Facts(OperationBlockAnalysisContext block)
            => block.OwningSymbol is IMethodSymbol { PartialDefinitionPart: null, Parameters: [var source] } method && _mappings.Contains(method)
                && mappers.Projections(method, mapper) is { IsEmpty: false } uses
                && block.OperationBlocks.Select(DeclaredOperations.Block).OfType<IBlockOperation>().FirstOrDefault() is { } body
                && body.Operations.Where(static step => step is not IReturnOperation { IsImplicit: true, ReturnedValue: null }).ToImmutableArray()
                    is [.. var steps, IReturnOperation { ReturnedValue: { SemanticModel: { } model } returned }]
                && SymbolEqualityComparer.IncludeNullability.Equals(SkipConversions(returned).Type, method.ReturnType)
                && MemberPath(returned, steps, source) is { IsDefaultOrEmpty: false } path && path.All(member => FindAttribute(member, mappers.Ignore) is null)
                && uses.All(use => FindAttribute(use.Mapping, mappers.IncludeConfiguration) is null
                    && !MapperlySymbols.IsIgnored(use.Mapping, mappers.IgnoreSource, path[0].Name, StringComparer.Ordinal))
                    ? [
                        Descriptors.MemberPathMapping.With(
                            returned.Syntax.GetLocation(), model, MapMemberPath(source, uses, path, block.CancellationToken), block.CancellationToken,
                            string.Join(separator: ".", path.Select(static member => member.Name))),
                    ]
                    : [];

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

        private ImmutableArray<Edit> MapMemberPath(
            IParameterSymbol source, ImmutableArray<(IMethodSymbol Mapping, AttributeData Attribute)> uses, ImmutableArray<ISymbol> path, CancellationToken token) {
            ISymbol projection = source.ContainingSymbol;
            ImmutableArray<(AttributeSyntax Syntax, AttributeArgumentSyntax Target)> attributes = [
                .. uses.SelectMany(use => use.Attribute.ApplicationSyntaxReference?.GetSyntax(token) is AttributeSyntax attribute
                    && host.Operation(attribute, token) is IAttributeOperation {
                        Operation: IObjectCreationOperation { Arguments: [{ Parameter.Ordinal: 0, Syntax: AttributeArgumentSyntax target }] },
                    }
                        ? [(attribute, target)] : Enumerable.Empty<(AttributeSyntax, AttributeArgumentSyntax)>()),
            ];
            if (attributes.Length != uses.Length || mappers.MapProperty?.InstanceConstructors.FirstOrDefault(static constructor => constructor.Parameters is
                [{ Type.SpecialType: SpecialType.System_String }, { Type.SpecialType: SpecialType.System_String }]) is not
                { ContainingType.Name: var attributeName, Parameters: [_, var targetParameter] } constructor) return [];

            IEnumerable<IdentifierNameSyntax> otherNames =
                from part in projection.ContainingType.DeclaringSyntaxReferences
                where !uses.Any(use => use.Mapping.PartialImplementationPart?.DeclaringSyntaxReferences.Any(generated => generated.SyntaxTree == part.SyntaxTree) is true)
                from name in part.GetSyntax(token).DescendantNodes(descendIntoTrivia: true).OfType<IdentifierNameSyntax>()
                where string.Equals(name.Identifier.ValueText, projection.Name, StringComparison.Ordinal) && !attributes.Any(attribute => attribute.Syntax.Contains(name))
                let info = host.Model(name.SyntaxTree).GetSymbolInfo(name, token)
                where IsSame(info.Symbol, projection) || info.CandidateSymbols.Any(symbol => IsSame(symbol, projection))
                select name;
            return [
                .. attributes.Select(attribute => path.Length is 1
                    ? Edits.Replace(attribute.Syntax, $"{attribute.Syntax.Name}(nameof({source.Type}.{path:.}), {attribute.Target})")
                    : Edits.Replace(attribute.Syntax, $"{attribute.Syntax.Name}(nameof(@{source.Type}.{path:.}), {attribute.Target})")),
                .. attributes.Select(attribute => new Edit.Replacement((attribute.Syntax.Name switch {
                    QualifiedNameSyntax qualified => qualified.Right,
                    AliasQualifiedNameSyntax qualified => qualified.Name,
                    var name => name,
                }).GetLocation(), attributeName[..^nameof(Attribute).Length], []) { Members = [constructor] }),
                .. attributes.Select(static attribute => attribute.Target.NameColon?.Name).OfType<IdentifierNameSyntax>()
                    .Select(name => Edits.Replace(name, $"{targetParameter}")),
                .. projection.DeclaredAccessibility is Accessibility.Private && !otherNames.Any()
                    ? projection.DeclaringSyntaxReferences.Select(part => Edits.Remove(part.GetSyntax(token), token)) : [],
            ];
        }

        // --- [INFERRED_MAPPINGS]

        private IEnumerable<Diagnostic> RedundantMembers(CancellationToken token) {
            INamedTypeSymbol? obsolete = host.Type(typeof(ObsoleteAttribute));
            (StringComparer comparer, bool? snakeCase) = mappers.Naming(mapper);
            bool preferParameterless = mappers.PreferParameterlessConstructors(mapper);
            ImmutableArray<ISymbol> MappableMembers(INamedTypeSymbol type)
                => [
                    .. (type.TypeKind is TypeKind.Interface ? type.AllInterfaces.Prepend(type) : BaseTypesAndSelf(type))
                        .SelectMany(static current => current.GetMembers())
                        .Where(member => !member.IsStatic && member is IFieldSymbol { AssociatedSymbol: null } or IPropertySymbol { IsIndexer: false }
                            && host.Compilation.IsSymbolAccessibleWithin(member, owner))
                        .GroupBy(static member => member.Name, StringComparer.Ordinal).Select(static group => group.First()),
                ];
            ISymbol? OnlyMember(ImmutableArray<ISymbol> members, string name, StringComparer comparison)
                => members.Where(member => comparison.Equals(member.Name, name)).Take(2).ToImmutableArray() is [var member]
                    && FindAttribute(member, mappers.Ignore) is null && FindAttribute(member, obsolete) is null
                    ? member : null;
            bool MatchesName(ImmutableArray<ISymbol> members, string input, string output, StringComparison comparison)
                => comparer.Equals(input, output) || (snakeCase is { } lower && (IsSnakeCase(input, output, lower) || IsSnakeCase(output, input, lower))
                    && members.All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                        || (!output.StartsWith(member.Name, comparison) && !input.StartsWith(member.Name, comparison))));
            IEnumerable<Diagnostic> Redundant(
                IMethodSymbol mapping, ImmutableArray<ISymbol> sourceMembers, ImmutableArray<ISymbol> targetMembers,
                ImmutableArray<IParameterSymbol> parameters, AttributeData attribute)
                => attribute.ApplicationSyntaxReference?.GetSyntax(token) is AttributeSyntax syntax
                    && host.Operation(syntax, token) is IAttributeOperation { SemanticModel: { } model, Operation: IObjectCreationOperation { Arguments: var arguments } }
                    && arguments is [var first, var second] && (first.Parameter?.Ordinal is 0 ? (first.Value, second.Value) : (second.Value, first.Value))
                        is ( { ConstantValue.Value: string inputName } inputPath, { ConstantValue.Value: string outputName } outputPath)
                    && mapping.Parameters.Skip(1).All(parameter => !inputName.StartsWith(parameter.Name, StringComparison.OrdinalIgnoreCase)
                        && !outputName.StartsWith(parameter.Name, StringComparison.OrdinalIgnoreCase))
                    && MatchesName(sourceMembers, inputName, outputName, parameters.IsEmpty ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase)
                    && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreSource, inputName, comparer) && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreTarget, outputName, comparer)
                    && OnlyMember(sourceMembers, inputName, parameters.IsEmpty ? comparer : StringComparer.OrdinalIgnoreCase) is { } input && IsNamed(inputPath, inputName, input)
                    && (input is IFieldSymbol || (input is IPropertySymbol { GetMethod: { } getter } && host.Compilation.IsSymbolAccessibleWithin(getter, owner)))
                    && OnlyMember(targetMembers, outputName, parameters.IsEmpty ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase) is { } output && IsNamed(outputPath, outputName, output)
                    && (output is IFieldSymbol { IsReadOnly: false }
                        || (output is IPropertySymbol { SetMethod: { } setter } && host.Compilation.IsSymbolAccessibleWithin(setter, owner))
                        || parameters.Any(parameter => string.Equals(parameter.Name, outputName, StringComparison.OrdinalIgnoreCase)))
                    ? [
                        Descriptors.RedundantMemberMapping.With(syntax.GetLocation(), model, [Edits.Remove(syntax, token)], token, inputName, outputName),
                    ]
                    : [];
            return from mapping in _mappings
                   where mapping is {
                       IsPartialDefinition: true, IsGenericMethod: false,
                       Parameters: [{ RefKind: RefKind.None, Type: INamedTypeSymbol }, .. var additional],
                       ReturnType: INamedTypeSymbol { IsAbstract: false },
                   } && FindAttribute(mapping, mappers.IncludeConfiguration) is null
                       && additional.All(static parameter => parameter is { RefKind: RefKind.None, IsOptional: false, IsParams: false } && parameter.GetAttributes().IsEmpty)
                   let source = (INamedTypeSymbol)mapping.Parameters[0].Type
                   let target = (INamedTypeSymbol)mapping.ReturnType
                   where !SymbolEqualityComparer.Default.Equals(source, target)
                   let attributes = mapping.GetAttributes()
                       .Where(attribute => IsSame(attribute.AttributeClass, mappers.MapProperty) && attribute.NamedArguments.IsEmpty).ToImmutableArray()
                   where !attributes.IsEmpty
                   let constructors = target.InstanceConstructors.Where(constructor => host.Compilation.IsSymbolAccessibleWithin(constructor, owner)).ToImmutableArray()
                   where !constructors.IsEmpty
                   let marked = constructors.Where(constructor => FindAttribute(constructor, mappers.MapperConstructor) is not null).ToImmutableArray()
                   let parameters = (!marked.IsEmpty ? marked
                       : preferParameterless && constructors.Any(static constructor => constructor.Parameters.IsEmpty) ? []
                       : constructors).SelectMany(static constructor => constructor.Parameters).ToImmutableArray()
                   let sourceMembers = MappableMembers(source)
                   let targetMembers = MappableMembers(target)
                   from attribute in attributes
                   from finding in Redundant(mapping, sourceMembers, targetMembers, parameters, attribute)
                   select finding;
        }

        private static bool IsSnakeCase(string member, string path, bool lower)
            => path.Split('_') is var words && words.All(word => word.Length > 0 && (lower
                ? word.All(static letter => letter is (>= 'a' and <= 'z') or (>= '0' and <= '9'))
                : word.SkipWhile(static letter => letter is >= 'A' and <= 'Z').All(static letter => letter is >= '0' and <= '9')))
            && member.SequenceEqual(words.SelectMany(static word => word.Select(static (letter, index) => index is 0 ? char.ToUpperInvariant(letter) : char.ToLowerInvariant(letter))));

        private static bool IsNamed(IOperation path, string name, ISymbol member)
            => string.Equals(member.Name, name, StringComparison.Ordinal) && (path is not INameOfOperation { Argument: var argument }
                || (!argument.Syntax.GetFirstToken().Text.StartsWith("@", StringComparison.Ordinal) && IsSame(ReferencedSymbol(argument), member)));
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static start => new MapperlySymbols(start));
        if (mappers.MapperAttribute is null) return [];

        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol? unreachable = host.Type("T:System.Diagnostics.UnreachableException");
        string remedy = package.Kind is null
            ? "validate the source before the mapping"
            : "map success types and call that mapping inside `Map`, `Bind`, or a traversal at the boundary";
        return [new AnalyzerAction.NamedType(owner => FindAttribute(owner, mappers.MapperAttribute) is { } mapper
            ? new Mappings(host, owner, mapper, mappers, package, unreachable, remedy) : null)];
    }
}
