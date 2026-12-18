using System.Collections.Immutable;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeNameTextRule() : CompilationStartAnalyzer(Descriptors.TypeNameText) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type(typeof(Type)) is { } type ? [new AnalyzerAction.CompilationEnd(() => new TypeNames(host, type, host.Table(static start => new LanguageExtSymbols(start))))] : [];

    private closed record TextFlow {
        internal sealed record TypeName(SyntaxReference Site, ImmutableArray<ISymbol> Destinations) : TextFlow;

        internal sealed record Parameter(ISymbol Symbol, ImmutableArray<ISymbol> Destinations) : TextFlow;

        internal sealed record SerializedType(ISymbol Type) : TextFlow;
    }

    private sealed class TypeNames(CompilationStart host, INamedTypeSymbol type, LanguageExtSymbols package) : ScopeAnalyzer<TextFlow, CompilationAnalysisContext> {
        private readonly INamedTypeSymbol _string = host.Compilation.GetSpecialType(SpecialType.System_String);

        private readonly INamedTypeSymbol? _dataContract = host.Type("T:System.Runtime.Serialization.DataContractAttribute");

        private readonly INamedTypeSymbol? _jsonSerializable = host.Type("T:System.Text.Json.Serialization.JsonSerializableAttribute");

        private readonly ImmutableArray<IMethodSymbol> _failures = package.Methods("ToFin", "ToValidation", "ToEither", "Fail", "fail", "guard", "guardnot");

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
            => IsInSource(candidate) && !package.IsFailure(candidate) && FindAttribute(candidate, _dataContract) is null
            && !candidate.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion
                => conversion.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);

        private bool IsFailure(IOperation value)
            => IsInside<IThrowOperation>(value)
            || FirstAncestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation call && IsOneOf(call.TargetMethod, _failures)) is not null;
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MissingAccessorTargetRule() : CompilationStartAnalyzer(Descriptors.MissingAccessorTarget) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static start => new RuntimeSymbols(start));
        if (runtime.Accessor is null) return [];

        ISymbol? nameOption = host.Members("P:System.Runtime.CompilerServices.UnsafeAccessorAttribute.Name").FirstOrDefault();
        INamedTypeSymbol? referenceAssembly = host.AllMetadata.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName);
        ImmutableArray<(object? Value, string Description, bool IsStatic, bool IsField, string? MemberName)> kinds = [
            .. from row in new (string Field, string Description, bool IsStatic, bool IsField, string? MemberName)[] {
                   ("Constructor", "constructor", false, false, WellKnownMemberNames.InstanceConstructorName),
                   ("Method", "instance method", false, false, null), ("StaticMethod", "static method", true, false, null),
                   ("Field", "instance field", false, true, null), ("StaticField", "static field", true, true, null),
               }
               from field in host.Members($"F:System.Runtime.CompilerServices.UnsafeAccessorKind.{row.Field}").OfType<IFieldSymbol>()
               select (field.ConstantValue, row.Description, row.IsStatic, row.IsField, row.MemberName),
        ];

        string? TypeName(ImmutableArray<AttributeData> attributes)
            => attributes.FirstOrDefault(attribute => IsSame(attribute.AttributeClass, runtime.AccessorType))?.ConstructorArguments is [{ Value: string name }] ? name : null;

        INamedTypeSymbol? FindType(string name)
            => name.Any(static character => character is '[' or '*' or '&') ? null : name.Split([','], count: 2) switch {
                [var type] when type.Trim() is var metadataName
                    => host.Compilation.Assembly.GetTypeByMetadataName(metadataName) ?? host.AllMetadata.GetTypeByMetadataName(metadataName),
                [var type, var assembly] when AssemblyIdentity.TryParseDisplayName(assembly.Trim(), out AssemblyIdentity? identity)
                    => string.Equals(host.Compilation.Assembly.Identity.Name, identity.Name, StringComparison.OrdinalIgnoreCase)
                        ? host.Compilation.Assembly.GetTypeByMetadataName(type.Trim())
                        : host.AllMetadata.SourceModule.ReferencedAssemblySymbols
                            .FirstOrDefault(reference => string.Equals(reference.Identity.Name, identity.Name, StringComparison.OrdinalIgnoreCase))
                            ?.GetTypeByMetadataName(type.Trim()),
                _ => null,
            };

        INamedTypeSymbol? TargetType(ITypeSymbol type, ImmutableArray<AttributeData> attributes)
            => TypeName(attributes) is { } name ? FindType(name)
                : type is not INamedTypeSymbol { TypeKind: not TypeKind.Error } target ? null
                : IsInSource(target) ? target
                : target.OriginalDefinition.GetDocumentationCommentId() is { } id ? DocumentationCommentId.GetFirstSymbolForDeclarationId(id, host.AllMetadata) as INamedTypeSymbol
                : null;

        bool OmitsPrivateMembers(INamedTypeSymbol type) => !IsInSource(type) && FindAttribute(type.ContainingAssembly, referenceAssembly) is not null;

        bool IsSameType(ITypeSymbol declared, ITypeSymbol type, ImmutableArray<AttributeData> attributes)
            => IsOpen(declared) || IsOpen(type) || (TypeName(attributes) is { } name ? FindType(name) : type) is not { } target
            || string.Equals(DocumentationCommentId.CreateReferenceId(declared), DocumentationCommentId.CreateReferenceId(target), StringComparison.Ordinal);

        bool HasParameters(IMethodSymbol method, ImmutableArray<IParameterSymbol> parameters)
            => method.Parameters.Length == parameters.Length
            && method.Parameters.Zip(parameters, (declared, parameter) => (declared.RefKind is RefKind.None) == (parameter.RefKind is RefKind.None)
                && IsSameType(declared.Type, parameter.Type, parameter.GetAttributes())).All(static same => same);

        bool IsTarget(ISymbol member, IMethodSymbol accessor, INamedTypeSymbol targetType)
            => member switch {
                IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                    => accessor.RefKind is RefKind.None && HasParameters(constructor, accessor.Parameters),
                IMethodSymbol method => (method.IsStatic || !targetType.IsValueType || accessor.Parameters[0].RefKind is not RefKind.None)
                    && (method.Arity == accessor.Arity
                        || method.Arity == accessor.TypeParameters.RemoveAll(parameter => ContainsTypeParameter(accessor.Parameters[0].Type, parameter)).Length)
                    && (method.RefKind is RefKind.None) == (accessor.RefKind is RefKind.None)
                    && HasParameters(method, accessor.Parameters.RemoveAt(0)) && IsSameType(method.ReturnType, accessor.ReturnType, accessor.GetReturnTypeAttributes()),
                IFieldSymbol or IEventSymbol { AddMethod.IsImplicitlyDeclared: true } => accessor.Parameters.Length is 1 && accessor.RefKind is not RefKind.None
                    && (member.IsStatic || !targetType.IsValueType || accessor.Parameters[0].RefKind is not RefKind.None)
                    && IsSameType(member is IFieldSymbol field ? field.Type : ((IEventSymbol)member).Type, accessor.ReturnType, accessor.GetReturnTypeAttributes()),
                _ => false,
            };

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _)
                => symbol is IMethodSymbol { IsExtern: true } accessor && FindAttribute(accessor, runtime.Accessor) is { ConstructorArguments: [{ Value: var value }] } attribute
                    && kinds.FirstOrDefault(row => Equals(row.Value, value)) is { Description: { } description } kind
                    && (kind.MemberName is not null ? TargetType(accessor.ReturnType, accessor.GetReturnTypeAttributes())
                        : accessor.Parameters is [var target, ..] ? TargetType(target.Type, target.GetAttributes())
                        : null) is { } type
                    && !OmitsPrivateMembers(type) && (attribute.Option(nameOption).Value as string ?? accessor.Name) is var name
                    && !type.GetMembers(kind.MemberName ?? name)
                        .Any(member => member.IsStatic == kind.IsStatic && (member is IMethodSymbol) != kind.IsField && IsTarget(member, accessor, type))
                        ? [
                            Diagnostic.Create(
                                Descriptors.MissingAccessorTarget, accessor.Locations[0], accessor.Name, description, kind.MemberName is null ? name : type.Name,
                                type.ToDisplayString(s_displayFormat), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"),
                        ]
                        : []),
        ];
    }

    private static bool IsOpen(ITypeSymbol type)
        => type switch {
            ITypeParameterSymbol => true,
            IArrayTypeSymbol { ElementType: var element } => IsOpen(element),
            IPointerTypeSymbol { PointedAtType: var pointed } => IsOpen(pointed),
            INamedTypeSymbol { TypeArguments: var arguments } => arguments.Any(IsOpen),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DeclaredSignatureRule() : CompilationStartAnalyzer(Descriptors.DeclaredSignature) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> delegateMethods = host.Members(
            $"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}", $"O:{typeof(RuntimeReflectionExtensions).FullName}.{nameof(RuntimeReflectionExtensions.GetMethodInfo)}");
        ImmutableArray<ISymbol> dynamicInvokes = host.Members($"O:{typeof(Delegate).FullName}.{nameof(Delegate.DynamicInvoke)}");
        ImmutableArray<ISymbol> methodInvokes = host.Members($"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.Invoke)}", "O:System.Reflection.MethodInvoker.Invoke");
        ImmutableArray<ISymbol> signatureReads = host.Members(
            $"P:{typeof(ParameterInfo).FullName}.{nameof(ParameterInfo.ParameterType)}", $"P:{typeof(Array).FullName}.{nameof(Array.Length)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Count)}", $"P:{typeof(Span<>).FullName}.{nameof(Span<>.Length)}",
            $"P:{typeof(ReadOnlySpan<>).FullName}.{nameof(ReadOnlySpan<>.Length)}");
        ImmutableArray<IMethodSymbol> typeReads = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        return [
            new AnalyzerAction.MemberReference(host.Members($"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.GetParameters)}"), (operation, analysis)
                => operation is IInvocationOperation { Instance: { } method } read
                    && host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && flow.ReachingDefinitions(method).Select(definition => IsOneOf(TargetSymbol(definition), delegateMethods) ? Subject(definition) : null).ToImmutableArray() is [{ } called]
                    && flow.Identity(called) is var calledIdentity
                    && Root(read).DescendantsAndSelf().ToImmutableArray() is var body
                    && body.OfType<IInvocationOperation>().ToImmutableArray() is var calls
                    && calls.Any(call => (IsOneOf(call.TargetMethod, dynamicInvokes) ? call.Instance : IsOneOf(call.TargetMethod, methodInvokes) ? Argument(call, ordinal: 0) : null)
                        is { } target && DataFlow.SameIdentity(flow.Identity(SkipConversions(target)), calledIdentity))
                    && !calls.Any(call => IsOneOf(call.TargetMethod, typeReads) && Subject(call) is { } typed && DataFlow.SameIdentity(flow.Identity(typed), calledIdentity))
                    && body.Any(part => IsOneOf(TargetSymbol(part), signatureReads) && Subject(part) is { } source
                        && TraverseBreadthFirst([source], value => Sources(value, read, flow)).Any(value => SkipConversions(value) == read))
                        ? [Diagnostic.Create(Descriptors.DeclaredSignature, read.Syntax.GetLocation(), read.Syntax, called.Syntax)]
                        : []),
        ];
    }

    private static IOperation? Subject(IOperation operation)
        => operation switch {
            IPropertyReferenceOperation { Instance: { } instance } => SkipConversions(instance),
            IInvocationOperation call when Receiver(call) is { } receiver => SkipConversions(receiver),
            _ => null,
        };

    private static ImmutableArray<IOperation> Sources(IOperation value, IInvocationOperation read, DataFlow flow)
        => SkipConversions(value) switch {
            IArrayElementReferenceOperation { ArrayReference: var array } => [array],
            IInvocationOperation call when call != read && Receiver(call) is { } receiver => [receiver],
            IParameterReferenceOperation { Parameter.ContainingSymbol: var owner } parameter
                when FirstAncestor<IAnonymousFunctionOperation>(parameter, function => IsSame(function.Symbol, owner)) is { } function
                    && FirstAncestor<IInvocationOperation>(function, static _ => true) is { } call && Receiver(call) is { } receiver => [receiver],
            ILocalReferenceOperation { Local: var local } item
                when FirstAncestor<IForEachLoopOperation>(item, loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default)) is { Collection: var collection } => [collection],
            ILocalReferenceOperation local => flow.ReachingDefinitions(local),
            _ => [],
        };
}
