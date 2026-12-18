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
        MapperlySymbols mappers = host.Table(static held => new MapperlySymbols(held));
        INamedTypeSymbol? obsolete = host.Type(typeof(ObsoleteAttribute));
        ISymbol? MemberOf(INamedTypeSymbol owner, string name, StringComparer comparer)
            => owner.GetMembers().Where(member => !member.IsStatic && member is IFieldSymbol or IPropertySymbol { IsIndexer: false }
                    && comparer.Equals(member.Name, name)).Take(2).ToImmutableArray()
                is [var member] && FindAttribute(member, mappers.Ignore) is null && FindAttribute(member, obsolete) is null ? member : null;
        bool Snake(INamedTypeSymbol owner, string input, string output, ISymbol? strategy)
            => (IsSame(strategy, mappers.SnakeCase) || IsSame(strategy, mappers.UpperSnakeCase))
            && output.Split('_') is { Length: > 1 } words
            && words.All(word => word.Length > 0 && word.All(letter => IsSame(strategy, mappers.SnakeCase) ? letter is >= 'a' and <= 'z' : letter is >= 'A' and <= 'Z'))
            && input.SequenceEqual(words.SelectMany(static word => word.Select(static (letter, at) => at is 0 ? char.ToUpperInvariant(letter) : char.ToLowerInvariant(letter))))
            && owner.GetMembers().All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                || (!string.Equals(member.Name, output, StringComparison.Ordinal)
                    && !output.StartsWith(member.Name + "_", StringComparison.Ordinal)
                    && !input.StartsWith(member.Name, StringComparison.Ordinal)));
        return !mappers.Present ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.NamedType], (symbol, analysis) => {
                foreach ((IMethodSymbol mapping, AttributeData mark) in
                    from method in mappers.Mapper(symbol) is null ? [] : ((INamedTypeSymbol)symbol).GetMembers().OfType<IMethodSymbol>()
                    where method is { IsPartialDefinition: true, IsGenericMethod: false } && FindAttribute(method, mappers.Include) is null
                    from attribute in method.GetAttributes()
                    where IsSame(attribute.AttributeClass, mappers.Property) && attribute.NamedArguments.IsEmpty
                    select (method, attribute))
                    if (mark.ApplicationSyntaxReference?.GetSyntax(analysis.CancellationToken) is AttributeSyntax written
                        && host.Operation(written, analysis.CancellationToken) is IAttributeOperation {
                            SemanticModel: { } model, Operation: IObjectCreationOperation { Arguments: [var first, var second] },
                        }
                        && (first.Parameter?.Ordinal is 0 ? (first.Value, second.Value) : (second.Value, first.Value)) is
                            ({ ConstantValue.Value: string fromName } left, { ConstantValue.Value: string toName } right)
                        && mapping is { Parameters: [{ RefKind: RefKind.None, Type: INamedTypeSymbol source }], ReturnType: INamedTypeSymbol target }
                        && mappers.Mapper(symbol) is { } mapper
                        && source.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
                        && target.BaseType?.SpecialType is SpecialType.System_Object or SpecialType.System_ValueType
                        && !IsSame(source, target)
                        && !mappers.Widened(mapper)
                        && mappers.Naming(mapper) is var strategy
                        && target.InstanceConstructors.Where(static made => made.DeclaredAccessibility is Accessibility.Public or Accessibility.Internal)
                            .SelectMany(static made => made.Parameters).ToImmutableArray() is var parameters
                        && (IsSame(strategy, mappers.CaseInsensitive) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal) is var comparer
                        && (comparer.Equals(fromName, toName) || (parameters.IsEmpty && Snake(source, fromName, toName, strategy)))
                        && !mapping.GetAttributes().Any(other => other.ConstructorArguments is [{ Value: string ignored }, ..]
                            && ((IsSame(other.AttributeClass, mappers.IgnoreSource) && comparer.Equals(ignored, fromName))
                                || (IsSame(other.AttributeClass, mappers.IgnoreTarget) && comparer.Equals(ignored, toName))))
                        && MemberOf(source, fromName, parameters.IsEmpty ? comparer : StringComparer.OrdinalIgnoreCase) is { } input
                        && input is IFieldSymbol { DeclaredAccessibility: Accessibility.Public }
                            or IPropertySymbol { GetMethod.DeclaredAccessibility: Accessibility.Public }
                        && MemberOf(target, toName, parameters.IsEmpty ? StringComparer.Ordinal : StringComparer.OrdinalIgnoreCase) is { } output
                        && (output is IFieldSymbol { IsReadOnly: false, DeclaredAccessibility: Accessibility.Public }
                                or IPropertySymbol { SetMethod.DeclaredAccessibility: Accessibility.Public }
                            || parameters.Any(parameter => string.Equals(parameter.Name, toName, StringComparison.OrdinalIgnoreCase)))
                        && string.Equals(input.Name, fromName, StringComparison.Ordinal) && string.Equals(output.Name, toName, StringComparison.Ordinal)
                        && Names(left, input) && Names(right, output))
                        analysis.ReportDiagnostic(Descriptors.RedundantMemberMapping.With(
                            written.GetLocation(), model, [Edits.Remove(written, analysis.CancellationToken)], analysis.CancellationToken, fromName, toName));
            }),
        ];
    }

    private static bool Names(IOperation operation, ISymbol member)
        => operation is not INameOfOperation name
        || name.Argument switch {
            IPropertyReferenceOperation property => IsSame(member, property.Property),
            IFieldReferenceOperation field => IsSame(member, field.Field),
            _ => false,
        };
}
