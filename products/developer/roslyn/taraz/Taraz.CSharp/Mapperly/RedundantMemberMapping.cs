using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Mapperly;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantMemberMappingRule() : CompilationStartAnalyzer(Descriptors.RedundantMemberMapping) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static start => new MapperlySymbols(start));
        if (mappers.MapperAttribute is null) return [];

        INamedTypeSymbol? obsolete = host.Type(typeof(ObsoleteAttribute));
        ImmutableArray<ISymbol> MappableMembers(INamedTypeSymbol type, INamedTypeSymbol within)
            => [
                .. (type.TypeKind is TypeKind.Interface ? type.AllInterfaces.Prepend(type) : BaseTypesAndSelf(type))
                    .SelectMany(static current => current.GetMembers())
                    .Where(member => !member.IsStatic && member is IFieldSymbol { AssociatedSymbol: null } or IPropertySymbol { IsIndexer: false }
                        && host.Compilation.IsSymbolAccessibleWithin(member, within))
                    .GroupBy(static member => member.Name, StringComparer.Ordinal).Select(static group => group.First()),
            ];
        ISymbol? OnlyMember(ImmutableArray<ISymbol> members, string name, StringComparer comparer)
            => members.Where(member => comparer.Equals(member.Name, name)).Take(2).ToImmutableArray() is [var member]
                && FindAttribute(member, mappers.Ignore) is null && FindAttribute(member, obsolete) is null
                ? member : null;
        bool IsSnakeCase(ImmutableArray<ISymbol> members, string input, string output, ISymbol? strategy, StringComparison comparison)
            => (IsSame(strategy, mappers.SnakeCase) || IsSame(strategy, mappers.UpperSnakeCase))
            && IsSame(strategy, mappers.SnakeCase) is var isLower
            && output.Split('_') is { Length: > 0 } words
            && words.All(word => word.Length > 0 && (isLower
                ? word.All(static letter => letter is (>= 'a' and <= 'z') or (>= '0' and <= '9'))
                : word.SkipWhile(static letter => letter is >= 'A' and <= 'Z').All(static letter => letter is >= '0' and <= '9')))
            && input.SequenceEqual(words.SelectMany(static word => word.Select(static (letter, index) => index is 0 ? char.ToUpperInvariant(letter) : char.ToLowerInvariant(letter))))
            && members.All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                || (!output.StartsWith(member.Name, comparison) && !input.StartsWith(member.Name, comparison)));
        IEnumerable<Diagnostic> Redundant(
            INamedTypeSymbol owner, IMethodSymbol mapping, ImmutableArray<ISymbol> sourceMembers, ImmutableArray<ISymbol> targetMembers,
            ImmutableArray<IParameterSymbol> parameters, AttributeData attribute, ISymbol? strategy, StringComparer comparer, CancellationToken cancellation)
            => attribute.ApplicationSyntaxReference?.GetSyntax(cancellation) is AttributeSyntax syntax
                && host.Operation(syntax, cancellation) is IAttributeOperation { SemanticModel: { } model, Operation: IObjectCreationOperation { Arguments: var arguments } }
                && arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value).ToImmutableArray()
                    is [{ ConstantValue.Value: string inputName } inputPath, { ConstantValue.Value: string outputName } outputPath]
                && (comparer.Equals(inputName, outputName)
                    || IsSnakeCase(sourceMembers, inputName, outputName, strategy, parameters.IsEmpty ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase))
                && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreSource, inputName, comparer) && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreTarget, outputName, comparer)
                && OnlyMember(sourceMembers, inputName, parameters.IsEmpty ? comparer : StringComparer.OrdinalIgnoreCase) is { } input && IsNamed(inputPath, inputName, input)
                && (input is IFieldSymbol || (input is IPropertySymbol { GetMethod: { } getter } && host.Compilation.IsSymbolAccessibleWithin(getter, owner)))
                && OnlyMember(targetMembers, outputName, parameters.IsEmpty ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase) is { } output && IsNamed(outputPath, outputName, output)
                && (output is IFieldSymbol { IsReadOnly: false }
                    || (output is IPropertySymbol { SetMethod: { } setter } && host.Compilation.IsSymbolAccessibleWithin(setter, owner))
                    || parameters.Any(parameter => string.Equals(parameter.Name, outputName, StringComparison.OrdinalIgnoreCase)))
                ? [
                    Descriptors.RedundantMemberMapping.With(syntax.GetLocation(), model, [Edits.Remove(syntax, cancellation)], cancellation, inputName, outputName),
                ]
                : [];
        return [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, analysis) => {
                if (symbol is not INamedTypeSymbol owner || mappers.FindMapper(owner) is not { } mapper || mappers.HasIncludedMembers(mapper)) return [];

                IFieldSymbol? strategy = mappers.NamingStrategy(mapper);
                bool preferParameterless = mappers.PreferParameterlessConstructors(mapper);
                StringComparer comparer = IsSame(strategy, mappers.CaseInsensitive) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal;
                return from mapping in owner.GetMembers().OfType<IMethodSymbol>()
                       where mapping is {
                           IsPartialDefinition: true, IsGenericMethod: false,
                           Parameters: [{ RefKind: RefKind.None, Type: INamedTypeSymbol }],
                           ReturnType: INamedTypeSymbol { IsAbstract: false },
                       } && FindAttribute(mapping, mappers.IncludeConfiguration) is null
                       let source = (INamedTypeSymbol)mapping.Parameters[0].Type
                       let target = (INamedTypeSymbol)mapping.ReturnType
                       where !IsSame(source, target)
                       let attributes = mapping.GetAttributes()
                           .Where(attribute => IsSame(attribute.AttributeClass, mappers.MapProperty) && attribute.NamedArguments.IsEmpty).ToImmutableArray()
                       where !attributes.IsEmpty
                       let constructors = target.InstanceConstructors.Where(constructor => host.Compilation.IsSymbolAccessibleWithin(constructor, owner)).ToImmutableArray()
                       where !constructors.IsEmpty
                       let marked = constructors.Where(constructor => FindAttribute(constructor, mappers.MapperConstructor) is not null).ToImmutableArray()
                       let parameters = (!marked.IsEmpty ? marked
                           : preferParameterless && constructors.Any(static constructor => constructor.Parameters.IsEmpty) ? []
                           : constructors).SelectMany(static constructor => constructor.Parameters).ToImmutableArray()
                       let sourceMembers = MappableMembers(source, owner)
                       let targetMembers = MappableMembers(target, owner)
                       from attribute in attributes
                       from finding in Redundant(owner, mapping, sourceMembers, targetMembers, parameters, attribute, strategy, comparer, analysis.CancellationToken)
                       select finding;
            }),
        ];
    }

    private static bool IsNamed(IOperation path, string name, ISymbol member)
        => string.Equals(member.Name, name, StringComparison.Ordinal) && (path is not INameOfOperation { Argument: var argument } || IsSame(ReferencedSymbol(argument), member));
}
