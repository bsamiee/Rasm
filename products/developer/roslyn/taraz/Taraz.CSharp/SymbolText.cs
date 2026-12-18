using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TypeNameTextRule() : CompilationStartAnalyzer(Descriptors.TypeNameText) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => host.Type(typeof(Type)) is null ? [] : [new AnalyzerAction.CompilationEnd(() => new Names(host.Table(static held => new TypeNames(held))))];

    private sealed class TypeNames(CompilationStart host) {
        private readonly INamedTypeSymbol _text = host.Compilation.GetSpecialType(SpecialType.System_String);

        private readonly INamedTypeSymbol? _contract = host.Type("T:System.Runtime.Serialization.DataContractAttribute");

        private readonly INamedTypeSymbol? _serializable = host.Type("T:System.Text.Json.Serialization.JsonSerializableAttribute");

        private INamedTypeSymbol? Reflected { get; } = host.Type(typeof(Type));

        private ImmutableArray<ISymbol> Spellings { get; } = Spelled(host.Type(typeof(Type)));

        private ImmutableArray<IMethodSymbol> Transforms { get; } = GetMethods(
            host.Compilation.GetSpecialType(SpecialType.System_String),
            nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.Trim), nameof(string.TrimEnd), nameof(string.TrimStart));

        private ImmutableArray<IMethodSymbol> Failures { get; }
            = host.Table(static held => new LanguageExtSymbols(held)).Methods("ToFin", "ToValidation", "ToEither", "Fail", "fail", "guard", "guardnot");

        private LanguageExtSymbols Package { get; } = host.Table(static held => new LanguageExtSymbols(held));

        internal bool Source(IOperation found, CancellationToken token)
            => found switch {
                IPropertyReferenceOperation { Instance: var receiver, Property: var property } => Typed(receiver) && OverriddenMembersAndSelf(property).Any(member => IsOneOf(member, Spellings)),
                IInvocationOperation { Instance: var receiver, TargetMethod: var method } => Typed(receiver) && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, Spellings)),
                INameOfOperation { Argument.Syntax: var named, SemanticModel: { } model } => model.GetSymbolInfo(named, token).Symbol is ITypeParameterSymbol,
                _ => false,
            };

        internal ITypeSymbol? Serialized(IOperation found)
            => found is IAttributeOperation { Operation: IObjectCreationOperation { Type: var mark, Arguments: [{ Value: var listed }, ..] } } && IsSame(mark, _serializable)
                && SkipConversions(listed) is ITypeOfOperation { TypeOperand: var named } ? named.OriginalDefinition : null;

        internal bool Receives(IParameterReferenceOperation read)
            => !IsWrite(read) && !IsInside<INameOfOperation>(read)
            && (read.Parameter.Type is ITypeParameterSymbol || host.Compilation.ClassifyCommonConversion(_text, read.Parameter.Type) is { IsImplicit: true, IsUserDefined: false });

        internal ImmutableArray<ISymbol> Ahead(IOperation value, OperationAnalysisContext analysis)
            => [
                .. TraverseBreadthFirst<(IOperation? Value, DataFlow.Step? Along, ISymbol? End)>([(value, null, null)], row => row.Value is { } held ? Step(held, row.Along, analysis) : [])
                    .Select(static row => row.End).OfType<ISymbol>(),
            ];

        private IEnumerable<(IOperation? Value, DataFlow.Step? Along, ISymbol? End)> Step(IOperation value, DataFlow.Step? along, OperationAnalysisContext analysis)
            => ExplicitParent(value) switch {
                IArgumentOperation { Parent: IObjectCreationOperation { Type: INamedTypeSymbol made } } when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation, Parent: IObjectOrCollectionInitializerOperation { Parent.Type: INamedTypeSymbol made } }
                    when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: { IsStatic: false, ContainingType: { IsRecord: true } made } stored } }
                    when Backed(stored, made) && !Rendered(made) && !Failure(value) => [(null, null, made)],
                (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation } or ISimpleAssignmentOperation { Target: ILocalReferenceOperation }) and var write
                    => host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Carries(write is IVariableInitializerOperation { Parent: { } declarator } ? declarator : write, along)
                        .Select(static row => ((IOperation?)row.Read, row.Along, (ISymbol?)null)),
                IArgumentOperation { Parameter: { } parameter, Parent: IInvocationOperation call } when !Failure(value) && Carries(call.TargetMethod.ReturnType)
                    => [(null, null, parameter.OriginalDefinition)],
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call
                    when SkipConversions(receiver) == value && IsOneOf(method, Transforms) => [(call, along, null)],
                IInvocationOperation { Instance: { } receiver, TargetMethod.ContainingType.ExtensionParameter: { } given } when SkipConversions(receiver) == value
                    => [(null, null, given.OriginalDefinition)],
                IConditionalAccessOperation access when access.WhenNotNull == value
                    || (access.WhenNotNull is IInvocationOperation { TargetMethod: var method } && IsOneOf(method, Transforms))
                    => [(access, along, null)],
                (ICoalesceOperation or IConditionalOperation or IInterpolationOperation or IInterpolatedStringOperation
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, Type.SpecialType: SpecialType.System_String }) and var joined => [(joined, along, null)],
                _ => [],
            };

        internal bool Entered(IParameterReferenceOperation read, OperationAnalysisContext analysis)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).IsEmpty;

        private bool Typed(IOperation? receiver) => receiver is not null && Reflected is not null && InheritsFrom(SkipConversions(receiver).Type, Reflected);

        private bool Carries(ITypeSymbol returned)
            => TraverseBreadthFirst<ITypeSymbol>([returned], static held => held switch {
                INamedTypeSymbol named => named.TypeArguments,
                IArrayTypeSymbol array => [array.ElementType],
                _ => [],
            }, SymbolEqualityComparer.Default).Any(held => !Rendered(held));

        private bool Rendered(ITypeSymbol made)
            => !IsInSource(made) || Package.Failure(made) || FindAttribute(made, _contract) is not null
            || made.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion
                => conversion.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);

        private bool Failure(IOperation value)
            => IsInside<IThrowOperation>(value)
            || FirstAncestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation call && IsOneOf(call.TargetMethod, Failures)) is not null;

        private static bool Backed(ISymbol stored, INamedTypeSymbol made) => stored is IFieldSymbol || made.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, stored));

        private static ImmutableArray<ISymbol> Spelled(INamedTypeSymbol? type)
            => [
                .. BaseTypesAndSelf(type).SelectMany(static owner => owner.GetMembers())
                    .Where(static member => member is IPropertySymbol { Name: nameof(Type.Name) or nameof(Type.FullName) or nameof(Type.AssemblyQualifiedName) }),
                .. GetMethods(type, nameof(ToString)).Where(static method => method.Parameters.IsEmpty),
            ];
    }

    private sealed class Names(TypeNames known) : CompilationAnalyzer {
        private readonly ConcurrentQueue<(SyntaxReference Site, ImmutableArray<ISymbol> Ends)> _sources = new();

        private readonly ConcurrentQueue<(ISymbol Parameter, ImmutableArray<ISymbol> Ends)> _passed = new();

        private readonly ConcurrentDictionary<ISymbol, byte> _serialized = new(SymbolEqualityComparer.Default);

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.NameOf, OperationKind.ParameterReference, OperationKind.Attribute];

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            if (known.Serialized(found) is { } listed)
                _serialized.TryAdd(listed, 0);
            else if (found is IParameterReferenceOperation read && known.Receives(read) && known.Ahead(read, analysis) is { IsEmpty: false } passed && known.Entered(read, analysis))
                _passed.Enqueue((read.Parameter.OriginalDefinition, passed));
            else if (known.Source(found, analysis.CancellationToken) && known.Ahead(found, analysis) is { IsEmpty: false } ends)
                _sources.Enqueue((found.Syntax.GetReference(), ends));
        }

        internal override void End(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> passed = _passed.SelectMany(static row => row.Ends.Select(end => (row.Parameter, End: end)))
                .ToLookup(static row => row.Parameter, static row => row.End, SymbolEqualityComparer.Default);
            foreach ((SyntaxNode site, INamedTypeSymbol made) in _sources.SelectMany(row
                => TraverseBreadthFirst(row.Ends, held => held is IParameterSymbol ? passed[held] : [], SymbolEqualityComparer.Default)
                    .OfType<INamedTypeSymbol>().Where(made => !_serialized.ContainsKey(made.OriginalDefinition)).Take(1).Select(made => (row.Site.GetSyntax(end.CancellationToken), made))))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.TypeNameText, site.GetLocation(), site, made.Name));
        }
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MissingAccessorTargetRule() : CompilationStartAnalyzer(Descriptors.MissingAccessorTarget) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RuntimeSymbols runtime = host.Table(static held => new RuntimeSymbols(held));
        INamedTypeSymbol? accessor = runtime.Accessor;
        INamedTypeSymbol? stated = runtime.AccessorType;
        ISymbol? named = host.Members("P:System.Runtime.CompilerServices.UnsafeAccessorAttribute.Name").FirstOrDefault();
        IFieldSymbol? Item(string name) => host.Members($"F:System.Runtime.CompilerServices.UnsafeAccessorKind.{name}").OfType<IFieldSymbol>().FirstOrDefault();
        (IFieldSymbol? made, IFieldSymbol? method, IFieldSymbol? shared, IFieldSymbol? field, IFieldSymbol? global)
            = (Item("Constructor"), Item("Method"), Item("StaticMethod"), Item("Field"), Item("StaticField"));
        ImmutableArray<(IFieldSymbol? Kind, string Shown)> kinds = [
            (made, "constructor"), (method, "instance method"), (shared, "static method"), (field, "instance field"), (global, "static field"),
        ];
        bool Omits(INamedTypeSymbol type) => !IsInSource(type) && FindAttribute(type.ContainingAssembly, host.Whole.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName)) is not null;
        INamedTypeSymbol? Spelled(string name)
            => name.Split([','], count: 2) is [var type, var assembly] && !type.Contains('[')
                && AssemblyIdentity.TryParseDisplayName(assembly.Trim(), out AssemblyIdentity? identity)
                && host.Whole.SourceModule.ReferencedAssemblySymbols.FirstOrDefault(held
                    => string.Equals(held.Identity.Name, identity.Name, StringComparison.OrdinalIgnoreCase)) is { } owner
                    ? owner.GetTypeByMetadataName(type.Trim())
                    : null;
        string? Stated(ImmutableArray<AttributeData> marks) => marks.FirstOrDefault(mark => IsSame(mark.AttributeClass, stated))?.ConstructorArguments is [{ Value: string name }] ? name : null;
        INamedTypeSymbol? TargetSymbol(ITypeSymbol type, ImmutableArray<AttributeData> marks)
            => Stated(marks) is { } name ? Spelled(name)
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } local && IsInSource(local) ? local
                : type is INamedTypeSymbol { TypeKind: not TypeKind.Error } held && held.OriginalDefinition.GetDocumentationCommentId() is { } id
                    ? DocumentationCommentId.GetFirstSymbolForDeclarationId(id, host.Whole) as INamedTypeSymbol
                    : null;
        bool MatchesSignature(ITypeSymbol declared, ITypeSymbol written, ImmutableArray<AttributeData> marks)
            => Open(declared) || Open(written) || (Stated(marks) is { } name ? Spelled(name) : written) is not { } given
            || string.Equals(DocumentationCommentId.CreateReferenceId(declared), DocumentationCommentId.CreateReferenceId(given), StringComparison.Ordinal);
        bool Matched(ImmutableArray<IParameterSymbol> declared, ImmutableArray<IParameterSymbol> written)
            => declared.Length == written.Length
            && declared.Zip(written, (held, given) => (held.RefKind is RefKind.None) == (given.RefKind is RefKind.None)
                && MatchesSignature(held.Type, given.Type, given.GetAttributes())).All(static same => same);
        bool Declares(INamedTypeSymbol type, IFieldSymbol kind, string name, IMethodSymbol accessing)
            => IsSame(kind, made) ? type.InstanceConstructors.Any(found => Matched(found.Parameters, accessing.Parameters))
                : IsSame(kind, method) || IsSame(kind, shared) ? GetMethods(type, name).Any(found => found.IsStatic == IsSame(kind, shared)
                    && (found.Arity == accessing.Arity || found.Arity == accessing.TypeParameters.Where(held => !ContainsTypeParameter(accessing.Parameters[0].Type, held)).ToImmutableArray().Length)
                    && (found.RefKind is RefKind.None) == (accessing.RefKind is RefKind.None)
                    && Matched(found.Parameters, accessing.Parameters.RemoveAt(0)) && MatchesSignature(found.ReturnType, accessing.ReturnType, accessing.GetReturnTypeAttributes()))
                : type.GetMembers(name).Any(found => found.IsStatic == IsSame(kind, global) && found switch {
                    IFieldSymbol held => MatchesSignature(held.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    IEventSymbol raised => MatchesSignature(raised.Type, accessing.ReturnType, accessing.GetReturnTypeAttributes()),
                    _ => false,
                });
        return accessor is null ? [] : [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, analysis) => {
                if (symbol is IMethodSymbol { IsExtern: true } accessing && FindAttribute(accessing, accessor) is { ConstructorArguments: [{ Value: var value }] } mark
                    && kinds.FirstOrDefault(row => row.Kind is { } held && Equals(held.ConstantValue, value)) is { Kind: { } kind } row
                    && (IsSame(kind, made) ? TargetSymbol(accessing.ReturnType, accessing.GetReturnTypeAttributes())
                        : accessing.Parameters is [var first, ..] ? TargetSymbol(first.Type, first.GetAttributes()) : null) is { } type
                    && !Omits(type) && (mark.Option(named).Value as string ?? accessing.Name) is var name && !Declares(type, kind, name, accessing))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.MissingAccessorTarget, accessing.Locations[0], accessing.Name, row.Shown, IsSame(kind, made) ? type.Name : name,
                        type.ToDisplayString(s_displayFormat), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"));
            }),
        ];
    }

    private static bool Open(ITypeSymbol type)
        => type switch {
            ITypeParameterSymbol => true,
            IArrayTypeSymbol { ElementType: var element } => Open(element),
            IPointerTypeSymbol { PointedAtType: var pointed } => Open(pointed),
            INamedTypeSymbol { TypeArguments: var arguments } => arguments.Any(Open),
            _ => false,
        };
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class DeclaredSignatureRule() : CompilationStartAnalyzer(Descriptors.DeclaredSignature) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ImmutableArray<ISymbol> targets = host.Members(
            $"P:{typeof(Delegate).FullName}.{nameof(Delegate.Method)}", $"O:{typeof(RuntimeReflectionExtensions).FullName}.{nameof(RuntimeReflectionExtensions.GetMethodInfo)}");
        ImmutableArray<ISymbol> late = host.Members($"O:{typeof(Delegate).FullName}.{nameof(Delegate.DynamicInvoke)}");
        ImmutableArray<ISymbol> bound = host.Members($"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.Invoke)}", "O:System.Reflection.MethodInvoker.Invoke");
        ImmutableArray<ISymbol> shapes = host.Members(
            $"P:{typeof(ParameterInfo).FullName}.{nameof(ParameterInfo.ParameterType)}", $"P:{typeof(Array).FullName}.{nameof(Array.Length)}",
            $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Count)}");
        ImmutableArray<IMethodSymbol> runtime = GetMethods(host.Compilation.GetSpecialType(SpecialType.System_Object), nameof(GetType));
        IOperation? Invoked(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { } held, Property: var property } when IsOneOf(property, targets) => SkipConversions(held),
                IInvocationOperation call when IsOneOf(call.TargetMethod, targets) && Receiver(call) is { } held => SkipConversions(held),
                _ => null,
            };
        return [
            new AnalyzerAction.MemberReference(host.Members($"O:{typeof(MethodBase).FullName}.{nameof(MethodBase.GetParameters)}"), (found, analysis) => {
                if (found is not IInvocationOperation { Instance: { } method } read) return;

                DataFlow flow = host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken);
                IEnumerable<IOperation> Behind(IOperation value)
                    => SkipConversions(value) switch {
                        IArrayElementReferenceOperation { ArrayReference: var items } => [items],
                        IInvocationOperation call when call != read && Receiver(call) is { } source => [source],
                        IParameterReferenceOperation { Parameter.ContainingSymbol: var owner } item
                            when FirstAncestor<IAnonymousFunctionOperation>(item, held => IsSame(held.Symbol, owner)) is { } function
                                && FirstAncestor<IInvocationOperation>(function, static _ => true) is { } walked && Receiver(walked) is { } source => [source],
                        ILocalReferenceOperation { Local: var local } item when FirstAncestor<IForEachLoopOperation>(item, loop => loop.Locals.Contains(local, SymbolEqualityComparer.Default))
                            is { Collection: var items } => [items],
                        ILocalReferenceOperation item => flow.ReachingDefinitions(item),
                        _ => [],
                    };
                if (flow.ReachingDefinitions(method).Select(Invoked).ToImmutableArray() is [{ } invoked]
                    && Root(read).DescendantsAndSelf().ToImmutableArray() is var body
                    && body.OfType<IInvocationOperation>().ToImmutableArray() is var calls
                    && calls.Any(call => (IsOneOf(call.TargetMethod, late) ? call.Instance : IsOneOf(call.TargetMethod, bound) ? Argument(call, ordinal: 0) : null) is { } receiver
                        && IsSameValue(SkipConversions(receiver), invoked))
                    && !calls.Any(call => IsOneOf(call.TargetMethod, runtime) && call.Instance is { } typed && IsSameValue(SkipConversions(typed), invoked))
                    && body.Any(shape => IsOneOf(TargetSymbol(shape), shapes) && (shape is IInvocationOperation counted ? Receiver(counted) : (shape as IPropertyReferenceOperation)?.Instance)
                        is { } source && TraverseBreadthFirst([source], Behind).Any(held => SkipConversions(held) == read)))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.DeclaredSignature, read.Syntax.GetLocation(), read.Syntax, invoked.Syntax));
            }),
        ];
    }
}
