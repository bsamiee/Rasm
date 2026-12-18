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
        INamedTypeSymbol? obsolete = host.Type(typeof(ObsoleteAttribute));
        ISymbol? OnlyMember(INamedTypeSymbol owner, string name, StringComparer comparer)
            => owner.GetMembers().Where(member => !member.IsStatic && member is IFieldSymbol or IPropertySymbol { IsIndexer: false } && comparer.Equals(member.Name, name))
                .Take(2).ToImmutableArray() is [var member] && FindAttribute(member, mappers.Ignore) is null && FindAttribute(member, obsolete) is null ? member : null;
        bool IsSnakeCase(INamedTypeSymbol owner, string input, string output, ISymbol? strategy)
            => (IsSame(strategy, mappers.SnakeCase) || IsSame(strategy, mappers.UpperSnakeCase)) && output.Split('_') is { Length: > 1 } words
            && words.All(word => word.Length > 0 && word.All(letter => IsSame(strategy, mappers.SnakeCase) ? letter is >= 'a' and <= 'z' : letter is >= 'A' and <= 'Z'))
            && input.SequenceEqual(words.SelectMany(static word => word.Select(static (letter, index) => index is 0 ? char.ToUpperInvariant(letter) : char.ToLowerInvariant(letter))))
            && owner.GetMembers().All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                || (!string.Equals(member.Name, output, StringComparison.Ordinal)
                    && !output.StartsWith(member.Name + "_", StringComparison.Ordinal)
                    && !input.StartsWith(member.Name, StringComparison.Ordinal)));
        IEnumerable<Diagnostic> Redundant(IMethodSymbol mapping, AttributeData attribute, ISymbol? strategy, CancellationToken cancellation)
            => attribute.ApplicationSyntaxReference?.GetSyntax(cancellation) is AttributeSyntax syntax
                && host.Operation(syntax, cancellation) is IAttributeOperation { SemanticModel: { } model, Operation: IObjectCreationOperation { Arguments: var arguments } }
                && arguments.OrderBy(static argument => argument.Parameter?.Ordinal).Select(static argument => argument.Value).ToImmutableArray()
                    is [{ ConstantValue.Value: string inputName } inputPath, { ConstantValue.Value: string outputName } outputPath]
                && mapping is { Parameters: [{ RefKind: RefKind.None, Type: INamedTypeSymbol source }], ReturnType: INamedTypeSymbol target } && !IsSame(source, target)
                && source.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
                && target.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
                && target.InstanceConstructors.Where(static constructor => constructor.DeclaredAccessibility is Accessibility.Public or Accessibility.Internal)
                    .SelectMany(static constructor => constructor.Parameters).ToImmutableArray() is var parameters
                && (IsSame(strategy, mappers.CaseInsensitive) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal) is var comparer
                && (comparer.Equals(inputName, outputName) || (parameters.IsEmpty && IsSnakeCase(source, inputName, outputName, strategy)))
                && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreSource, inputName, comparer) && !MapperlySymbols.IsIgnored(mapping, mappers.IgnoreTarget, outputName, comparer)
                && OnlyMember(source, inputName, parameters.IsEmpty ? comparer : StringComparer.OrdinalIgnoreCase) is { } input && IsNamed(inputPath, inputName, input)
                && input is IFieldSymbol { DeclaredAccessibility: Accessibility.Public } or IPropertySymbol { GetMethod.DeclaredAccessibility: Accessibility.Public }
                && OnlyMember(target, outputName, parameters.IsEmpty ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase) is { } output && IsNamed(outputPath, outputName, output)
                && (output is IFieldSymbol { IsReadOnly: false, DeclaredAccessibility: Accessibility.Public } or IPropertySymbol { SetMethod.DeclaredAccessibility: Accessibility.Public }
                    || parameters.Any(parameter => string.Equals(parameter.Name, outputName, StringComparison.OrdinalIgnoreCase)))
                ? [
                    Descriptors.RedundantMemberMapping.With(syntax.GetLocation(), model, [Edits.Remove(syntax, cancellation)], cancellation, inputName, outputName),
                ]
                : [];
        return mappers.MapperAttribute is null ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, analysis) => mappers.FindMapper(symbol) is not { } mapper || mappers.HasIncludedMembers(mapper) ? [] :
                from mapping in ((INamedTypeSymbol)symbol).GetMembers().OfType<IMethodSymbol>()
                where mapping is { IsPartialDefinition: true, IsGenericMethod: false } && FindAttribute(mapping, mappers.IncludeConfiguration) is null
                from attribute in mapping.GetAttributes()
                where IsSame(attribute.AttributeClass, mappers.MapProperty) && attribute.NamedArguments.IsEmpty
                from finding in Redundant(mapping, attribute, mappers.NamingStrategy(mapper), analysis.CancellationToken)
                select finding),
        ];
    }

    private static bool IsNamed(IOperation path, string name, ISymbol member)
        => string.Equals(member.Name, name, StringComparison.Ordinal) && (path is not INameOfOperation { Argument: var argument } || IsSame(ReferencedSymbol(argument), member));
}
