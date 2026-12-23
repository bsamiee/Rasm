using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.State;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MutableStateRule() : CompilationStartAnalyzer(Descriptors.MutableState) {
    private const string InitOnly = "an `init` accessor or a `readonly` field";

    private const string ImmutableCollection = "an `init` accessor and expose an immutable collection";

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Mutations collections = host.Table(static start => new Mutations(start));
        string staticRemedy = collections.CellWrites.IsEmpty
            ? "`static readonly` immutable values, or return next state from each operation"
            : "`static readonly` immutable values, return next state from each operation, or share an `Atom` its owner creates once";
        return [
            new AnalyzerAction.Symbol([SymbolKind.Property, SymbolKind.Field, SymbolKind.Event, SymbolKind.NamedType], (symbol, analysis)
                => IsInSource(symbol) && MutableMember(symbol, collections, staticRemedy, analysis.CancellationToken) is (var holder, var scope, var remedy)
                    ? [Diagnostic.Create(Descriptors.MutableState, symbol.Locations.FirstOrDefault(), holder, scope, remedy)]
                    : []),
        ];
    }

    private static (string Holder, string Scope, string Remedy)? MutableMember(ISymbol member, Mutations collections, string staticRemedy, CancellationToken token)
        => member switch {
            IFieldSymbol { IsStatic: true, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false } when !IsExternallyVisible(member)
                => (member.Name, "static", staticRemedy),
            IEventSymbol { IsStatic: true, IsAbstract: false, AddMethod.IsImplicitlyDeclared: true } when !ImplementsInterfaceMember(member)
                => (member.Name, "static", staticRemedy),
            IPropertySymbol { IsStatic: true } property when HasMutableSetter(property) => (member.Name, "static", staticRemedy),
            IPropertySymbol { IsStatic: false, SetMethod: { } setter, ContainingType: var type } property when HoldsState(type) && HasMutableSetter(property)
                && (!type.IsRecord || property.DeclaringSyntaxReferences.All(declaration => declaration.GetSyntax(token) is not ParameterSyntax))
                && !(type.TypeKind is TypeKind.Class && (setter.DeclaredAccessibility, type) is (Accessibility.Private, _)
                    or (Accessibility.Internal, { BaseType.SpecialType: not SpecialType.System_Object } or { Interfaces.IsEmpty: false }))
                => (type.Name, "instance", IsExternallyVisible(property) && collections.IsMutable(property.Type) ? ImmutableCollection : InitOnly),
            IFieldSymbol { IsStatic: false, IsReadOnly: false, IsConst: false, IsImplicitlyDeclared: false, ContainingType: var type } field
                when HoldsState(type) && !IsExternallyVisible(field) && (field.IsRequired || type.IsRecord || field.DeclaredAccessibility is not Accessibility.Private)
                => (type.Name, "instance", InitOnly),
            INamedTypeSymbol { IsRecord: true, IsValueType: true, IsReadOnly: false } record
                when record.GetMembers().OfType<IPropertySymbol>().Any(property => property is { SetMethod.IsInitOnly: false, DeclaringSyntaxReferences: [var positional] }
                    && positional.GetSyntax(token) is ParameterSyntax && !ImplementsInterfaceMember(property))
                => (record.Name, "instance", InitOnly),
            _ => null,
        };

    private static bool HasMutableSetter(IPropertySymbol property)
        => property is { IsImplicitlyDeclared: false, IsOverride: false, IsAbstract: false, SetMethod.IsInitOnly: false }
        && !ImplementedInterfaceMembers(property).OfType<IPropertySymbol>().Any(static contract => contract.SetMethod is not null);

    private static bool HoldsState(INamedTypeSymbol type) => type is { TypeKind: TypeKind.Class or TypeKind.Struct, IsRefLikeType: false };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class EventReplacementRule() : CompilationStartAnalyzer(Descriptors.EventReplacement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Operation([OperationKind.SimpleAssignment], static (operation, analysis)
                => operation is ISimpleAssignmentOperation {
                    Target: IEventReferenceOperation { Event: var raised, Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } target,
                    Value: var value,
                }
                && SkipConversions(value) is var assigned && !IsNullConstant(assigned) && assigned is not IDefaultValueOperation
                && !(assigned is IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } } && body.Descendants().All(static step => step.IsImplicit))
                && analysis.ContainingSymbol is not IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor }
                && !Root(operation).Descendants().Any(other => other != target && other is IEventReferenceOperation { Event: var read } && IsSame(read, raised))
                    ? [Diagnostic.Create(Descriptors.EventReplacement, operation.Syntax.GetLocation(), raised.Name)]
                    : []),
        ];
}
