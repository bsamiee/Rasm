using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Mapperly;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RedundantMemberMappingRule() : CompilationStartAnalyzer(Descriptors.RedundantMemberMapping) {
    internal override GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.Analyze;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MapperlySymbols mappers = host.Table(static held => new MapperlySymbols(held));
        INamedTypeSymbol? obsolete = host.Type(typeof(ObsoleteAttribute));
        ISymbol? MemberOf(INamedTypeSymbol owner, string name, StringComparer comparer)
            => owner.GetMembers().Where(member => !member.IsStatic && member is IFieldSymbol or IPropertySymbol { IsIndexer: false }
                    && comparer.Equals(member.Name, name)).Take(2).ToImmutableArray()
                is [var member] && Marked(member, mappers.Ignore) is null && Marked(member, obsolete) is null ? member : null;
        bool Snake(INamedTypeSymbol owner, string input, string output, ISymbol? strategy)
            => (Same(strategy, mappers.SnakeCase) || Same(strategy, mappers.UpperSnakeCase))
            && output.Split('_') is { Length: > 1 } words
            && words.All(word => word.Length > 0 && word.All(letter => Same(strategy, mappers.SnakeCase) ? letter is >= 'a' and <= 'z' : letter is >= 'A' and <= 'Z'))
            && input.SequenceEqual(words.SelectMany(static word => word.Select(static (letter, at) => at is 0 ? char.ToUpperInvariant(letter) : char.ToLowerInvariant(letter))))
            && owner.GetMembers().All(member => string.Equals(member.Name, input, StringComparison.Ordinal)
                || (!string.Equals(member.Name, output, StringComparison.Ordinal)
                    && !output.StartsWith(member.Name + "_", StringComparison.Ordinal)
                    && !input.StartsWith(member.Name, StringComparison.Ordinal)));
        return [
            new AnalyzerAction.Operation([OperationKind.Attribute], (operation, analysis) => {
                if (operation is IAttributeOperation {
                        Syntax: AttributeSyntax { Parent.Parent: MethodDeclarationSyntax method } written, SemanticModel: { } model,
                        Operation: IObjectCreationOperation { Constructor.ContainingType: var attribute, Initializer: null, Arguments: [var first, var second] },
                    }
                    && Same(attribute, mappers.Property)
                    && (first.Parameter?.Ordinal is 0 ? (first.Value, second.Value) : (second.Value, first.Value)) is
                        ({ ConstantValue.Value: string fromName } left, { ConstantValue.Value: string toName } right)
                    && model.GetDeclaredSymbol(method, analysis.CancellationToken) is IMethodSymbol {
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
                    && !mappers.Widened(mapper)
                    && mappers.Naming(mapper) is var strategy
                    && (Same(strategy, mappers.CaseInsensitive) ? StringComparer.OrdinalIgnoreCase : StringComparer.Ordinal) is var comparer
                    && (comparer.Equals(fromName, toName) || Snake(source, fromName, toName, strategy))
                    && !symbol.GetAttributes().Any(other => other.ConstructorArguments is [{ Value: string ignored }, ..]
                        && ((Same(other.AttributeClass, mappers.IgnoreSource) && comparer.Equals(ignored, fromName))
                            || (Same(other.AttributeClass, mappers.IgnoreTarget) && comparer.Equals(ignored, toName))))
                    && MemberOf(source, fromName, comparer) is { } input
                    && input is IFieldSymbol { DeclaredAccessibility: Accessibility.Public }
                        or IPropertySymbol { GetMethod.DeclaredAccessibility: Accessibility.Public }
                    && MemberOf(target, toName, StringComparer.Ordinal) is { } output
                    && output is IFieldSymbol { IsReadOnly: false, DeclaredAccessibility: Accessibility.Public }
                        or IPropertySymbol { SetMethod.DeclaredAccessibility: Accessibility.Public }
                    && string.Equals(input.Name, fromName, StringComparison.Ordinal)
                    && Names(left, input) && Names(right, output))
                    analysis.ReportDiagnostic(Descriptors.RedundantMemberMapping.With(
                        written.GetLocation(), model, [Edits.Remove(written, analysis.CancellationToken)], analysis.CancellationToken, fromName, toName));
            }),
        ];
    }

    private static bool Names(IOperation operation, ISymbol member)
        => operation is not INameOfOperation name
        || name.Argument switch {
            IPropertyReferenceOperation property => Same(member, property.Property),
            IFieldReferenceOperation field => Same(member, field.Field),
            _ => false,
        };
}
