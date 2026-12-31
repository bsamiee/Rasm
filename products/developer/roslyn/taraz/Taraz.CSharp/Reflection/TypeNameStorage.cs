using System.Collections.Immutable;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp.Reflection;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeNameTextRule() : CompilationStartAnalyzer(Descriptors.TypeNameText) {
    private closed record TextFlow {
        internal sealed record TypeName(SyntaxReference Site, ImmutableArray<ISymbol> Destinations) : TextFlow;

        internal sealed record Parameter(ISymbol Symbol, ImmutableArray<ISymbol> Destinations) : TextFlow;

        internal sealed record SerializedType(ISymbol Type) : TextFlow;
    }

    private sealed class TypeNames(CompilationStart host, INamedTypeSymbol type, LanguageExtSymbols package) : ScopeAnalyzer<TextFlow, CompilationAnalysisContext> {
        private readonly INamedTypeSymbol _string = host.Compilation.GetSpecialType(SpecialType.System_String);

        private readonly INamedTypeSymbol? _dataContract = host.Type("T:System.Runtime.Serialization.DataContractAttribute");

        private readonly INamedTypeSymbol? _jsonSerializable = host.Type("T:System.Text.Json.Serialization.JsonSerializableAttribute");

        private readonly ImmutableArray<IMethodSymbol> _transforms = GetMethods(
            host.Compilation.GetSpecialType(SpecialType.System_String),
            nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.Trim), nameof(string.TrimEnd), nameof(string.TrimStart));

        private readonly ImmutableArray<ISymbol> _names = host.Members(
            $"P:{typeof(MemberInfo).FullName}.{nameof(MemberInfo.Name)}", $"P:{typeof(Type).FullName}.{nameof(Type.FullName)}",
            $"P:{typeof(Type).FullName}.{nameof(Type.AssemblyQualifiedName)}", $"M:{typeof(Type).FullName}.{nameof(ToString)}", $"M:{typeof(object).FullName}.{nameof(ToString)}");

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.NameOf, OperationKind.ParameterReference, OperationKind.Attribute];

        protected override IEnumerable<TextFlow> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation switch {
                IAttributeOperation { Operation: IObjectCreationOperation { Type: var attribute, Arguments: [{ Value: var argument }, ..] } }
                    when IsSame(attribute, _jsonSerializable) && SkipConversions(argument) is ITypeOfOperation { TypeOperand: var serialized }
                    => [new TextFlow.SerializedType(serialized.OriginalDefinition)],
                IParameterReferenceOperation { Parameter: var parameter } read when !IsWrite(read) && !IsInside<INameOfOperation>(read)
                    && (parameter.Type is ITypeParameterSymbol || host.Compilation.ClassifyCommonConversion(_string, parameter.Type) is { IsImplicit: true, IsUserDefined: false })
                    && Destinations(read, analysis) is { IsEmpty: false } destinations
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).IsEmpty
                    => [new TextFlow.Parameter(parameter.OriginalDefinition, destinations)],
                _ when IsTypeName(operation, analysis.CancellationToken) && Destinations(operation, analysis) is { IsEmpty: false } destinations
                    => [new TextFlow.TypeName(operation.Syntax.GetReference(), destinations)],
                _ => [],
            };

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<TextFlow> facts, CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> destinations = facts.OfType<TextFlow.Parameter>()
                .SelectMany(static parameter => parameter.Destinations.Select(destination => (parameter.Symbol, Destination: destination)))
                .ToLookup(static row => row.Symbol, static row => row.Destination, SymbolEqualityComparer.Default);
            ImmutableHashSet<ISymbol> serialized = [with(SymbolEqualityComparer.Default), .. facts.OfType<TextFlow.SerializedType>().Select(static fact => fact.Type)];
            return from name in facts.OfType<TextFlow.TypeName>()
                   from record in TraverseBreadthFirst(name.Destinations, destination => destinations[destination], SymbolEqualityComparer.Default)
                       .OfType<INamedTypeSymbol>().Where(record => !serialized.Contains(record.OriginalDefinition)).Take(1)
                   let site = name.Site.GetSyntax(end.CancellationToken)
                   select Diagnostic.Create(Descriptors.TypeNameText, site.GetLocation(), site, record.Name);
        }

        private bool IsTypeName(IOperation operation, CancellationToken token)
            => operation switch {
                INameOfOperation { Argument.Syntax: var argument, SemanticModel: { } model } => model.GetSymbolInfo(argument, token).Symbol is ITypeParameterSymbol,
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property } => NamesType(receiver, property),
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } => NamesType(receiver, method),
                _ => false,
            };

        private bool NamesType(IOperation receiver, ISymbol member)
            => InheritsFrom(SkipConversions(receiver).Type, type) && OverriddenMembersAndSelf(member).Any(declaration => IsOneOf(declaration, _names));

        private ImmutableArray<ISymbol> Destinations(IOperation text, OperationAnalysisContext analysis)
            => [
                .. TraverseBreadthFirst<(IOperation Value, DataFlow.Step? Path, ISymbol? Destination)>(
                        [(text, null, null)], step => step.Destination is null ? Next(step.Value, step.Path, analysis) : [])
                    .Where(step => step.Destination is not null && !IsFailure(step.Value)).Select(static step => step.Destination).OfType<ISymbol>()
                    .Where(destination => destination is not INamedTypeSymbol record || IsStoredData(record)),
            ];

        private IEnumerable<(IOperation Value, DataFlow.Step? Path, ISymbol? Destination)> Next(IOperation value, DataFlow.Step? path, OperationAnalysisContext analysis)
            => ExplicitParent(value) switch {
                IArgumentOperation { Parent: IObjectCreationOperation { Type: INamedTypeSymbol created } } => [(value, null, created)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation, Parent: IObjectOrCollectionInitializerOperation { Parent.Type: INamedTypeSymbol created } }
                    => [(value, null, created)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: { IsStatic: false, ContainingType: { IsRecord: true } record } member } }
                    when HasBackingField(member) => [(value, null, record)],
                (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation } or ISimpleAssignmentOperation { Target: ILocalReferenceOperation }) and var write
                    => host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Carries(write is IVariableInitializerOperation { Parent: { } declarator } ? declarator : write, path)
                        .Select(static row => (row.Read, row.Along, (ISymbol?)null)),
                IArgumentOperation { Parameter: { } parameter, Parent: IInvocationOperation call } when ReturnsStoredData(call.TargetMethod)
                    => [(value, null, parameter.OriginalDefinition)],
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call
                    when SkipConversions(receiver) == value && IsOneOf(method, _transforms) => [(call, path, null)],
                IInvocationOperation { Instance: { } receiver, TargetMethod: { ContainingType.ExtensionParameter: { } parameter } method }
                    when SkipConversions(receiver) == value && ReturnsStoredData(method)
                    => [(value, null, parameter.OriginalDefinition)],
                IConditionalAccessOperation access when access.WhenNotNull == value
                    || (access.WhenNotNull is IInvocationOperation { TargetMethod: var method } && IsOneOf(method, _transforms))
                    => [(access, path, null)],
                (ICoalesceOperation or IConditionalOperation or IInterpolationOperation or IInterpolatedStringOperation
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, Type.SpecialType: SpecialType.System_String }) and var text => [(text, path, null)],
                _ => [],
            };

        private bool ReturnsStoredData(IMethodSymbol method)
            => TraverseBreadthFirst<ITypeSymbol>([method.ReturnType], static part => part switch {
                INamedTypeSymbol named => named.TypeArguments,
                IArrayTypeSymbol array => [array.ElementType],
                _ => [],
            }, SymbolEqualityComparer.Default).Any(IsStoredData);

        private bool IsStoredData(ITypeSymbol candidate)
            => candidate.Locations.Any(location => location.SourceTree is { } tree && host.Compilation.ContainsSyntaxTree(tree))
            && !package.IsFailure(candidate) && FindAttribute(candidate, _dataContract) is null
            && !candidate.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion
                => conversion.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);

        private bool IsFailure(IOperation value)
            => IsInside<IThrowOperation>(value)
            || FirstAncestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation {
                TargetMethod: { Name: "ToFin" or "ToValidation" or "ToEither" or "Fail" or "fail" or "guard" or "guardnot" } method,
            } && InAssemblyOf(method, package.Prelude)) is not null;
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type(typeof(Type)) is { } type ? [new AnalyzerAction.CompilationEnd(new TypeNames(host, type, LanguageExtSymbols.For(host)))] : [];
}
