using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.LanguageExt;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleReaderRule() : CompilationStartAnalyzer(Descriptors.SingleReader, Descriptors.ForwardingProperty, Descriptors.FoldedMember, Descriptors.ForwardingMethod) {
    internal override GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.Analyze;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MemberFolding folding = new(host, host.Compilation.GetEntryPoint(token));
        AssemblyMembers assembly = new(host, folding);
        return [
            new AnalyzerAction.NamedType(assembly.Open),
            new AnalyzerAction.CompilationEnd(() => assembly),
        ];
    }

    private static string ReaderName(ISymbol reader) => reader is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } ? reader.ContainingType.Name : reader.Name;

    // --- [READS]

    private sealed record MemberRead(SyntaxReference Site, OperationKind Kind, ISymbol Reader) {
        internal IOperation? FindOperation(CompilationStart host, CancellationToken token)
            => Site.GetSyntax(token) is var node && host.Operation(node, token) is { } root
                ? root.DescendantsAndSelf(part => part.Syntax == node).FirstOrDefault(operation => operation.Kind == Kind && operation.Syntax == node)
                : null;
    }

    private sealed class MemberUses(ImmutableArray<(ISymbol Member, MemberRead? Read)> references) {
        private readonly ILookup<ISymbol, MemberRead?> _reads = references.ToLookup(static reference => reference.Member, static reference => reference.Read, DeclarationComparer.s_shared);

        internal IEnumerable<MemberRead?> this[ISymbol member] => _reads[member];

        internal MemberRead? OnlyRead(ISymbol member) => _reads[member].Take(2).ToImmutableArray() is [var read] ? read : null;

        internal bool IsCyclic(ISymbol member)
            => TraverseBreadthFirst([member], reader => OnlyRead(reader) is { Reader: var caller } ? [caller] : [], DeclarationComparer.s_shared)
                .Any(reader => IsSame(OnlyRead(reader)?.Reader, member));
    }

    private abstract class MemberReferences<TEnd> : ScopeAnalyzer<(ISymbol Member, MemberRead? Read), TEnd> {
        internal sealed override ImmutableArray<OperationKind> Kinds
            => [OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.MethodReference, OperationKind.NameOf];

        protected sealed override IEnumerable<(ISymbol Member, MemberRead? Read)> Facts(IOperation operation, OperationAnalysisContext analysis) {
            ImmutableArray<ISymbol> symbols = operation is INameOfOperation { SemanticModel: { } model, Argument.Syntax: var name }
                ? model.GetSymbolInfo(name, analysis.CancellationToken) switch {
                    { Symbol: { } symbol } => [symbol],
                    { CandidateSymbols: var candidates } => candidates,
                }
                : TargetSymbol(operation) is { } target ? [target] : [];
            return symbols.Select(static symbol => AssociatedMember(OriginalDeclaration(symbol))).Where(IsCandidate)
                .Select(member => (member, operation is INameOfOperation || analysis.IsGeneratedCode
                    ? null
                    : new MemberRead(operation.Syntax.GetReference(), operation.Kind, AssociatedMember(EnclosingMember(analysis.ContainingSymbol)))));
        }

        private protected abstract bool IsCandidate(ISymbol member);
    }

    // --- [SCOPES]

    private sealed class PrivateMembers(MemberFolding folding, ImmutableHashSet<ISymbol> members) : MemberReferences<SymbolAnalysisContext> {
        private protected override bool IsCandidate(ISymbol member) => members.Contains(member);

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(ISymbol Member, MemberRead? Read)> facts, SymbolAnalysisContext end) {
            MemberUses uses = new(facts);
            return (
                from member in members
                let read = uses.OnlyRead(member)
                where read is not null && !uses.IsCyclic(member)
                select folding.Fold(Descriptors.SingleReader, member, read, end.CancellationToken, member.Name, ReaderName(read.Reader))).OfType<Diagnostic>();
        }
    }

    private sealed class AssemblyMembers(CompilationStart host, MemberFolding folding) : MemberReferences<CompilationAnalysisContext> {
        private readonly ConcurrentQueue<IPropertySymbol> _properties = new();

        internal ScopeAnalyzer<SymbolAnalysisContext>? Open(INamedTypeSymbol owner) {
            ImmutableArray<ISymbol> members = owner.GetMembers();
            foreach (IPropertySymbol property in members.OfType<IPropertySymbol>().Where(static property => property.DeclaredAccessibility is not Accessibility.Private && property.SetMethod is null))
                _properties.Enqueue(property);
            return members.Where(member => member.DeclaredAccessibility is Accessibility.Private && folding.IsFoldable(member)).ToImmutableHashSet(DeclarationComparer.s_shared)
                is { IsEmpty: false } candidates ? new PrivateMembers(folding, candidates) : null;
        }

        private protected override bool IsCandidate(ISymbol member) => member is IFieldSymbol { DeclaredAccessibility: not Accessibility.Private } or IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary }
            && IsSame(member.ContainingAssembly, host.Compilation.Assembly) && IsInSource(member) && folding.IsAssemblyLocal(member);

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(ISymbol Member, MemberRead? Read)> facts, CompilationAnalysisContext end) {
            CancellationToken token = end.CancellationToken;
            MemberUses uses = new(facts);
            ImmutableArray<ISymbol> members = [
                .. facts.Select(static fact => fact.Member).Concat(_properties).Distinct(DeclarationComparer.s_shared)
                    .Where(member => !member.IsImplicitlyDeclared
                        && folding.IsAssemblyLocal(member) && !member.DeclaringSyntaxReferences.Any(declaration => folding.IsLinked(declaration.SyntaxTree))
                        && uses[member].All(read => read is not null && !folding.IsLinked(read.Site.SyntaxTree))),
            ];

            IEnumerable<ISymbol> Callees(ISymbol member)
                => folding.ReturnedValue(member, token) is [(_, var value)] && SkipConversions(value) is IInvocationOperation { TargetMethod.OriginalDefinition: var callee } ? [callee] : [];

            bool IsReplaceable(IPropertySymbol property, IOperation value) {
                ImmutableArray<IMemberReferenceOperation> references = [.. value.DescendantsAndSelf().OfType<IMemberReferenceOperation>()];
                ImmutableArray<IParameterReferenceOperation> parameters = [
                    .. value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                        .Where(static reference => reference.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }),
                ];
                bool accessible = value is not IDelegateCreationOperation && property.DeclaredAccessibility is not Accessibility.Private && !IsExternallyVisible(property)
                    && parameters.IsEmpty && references.All(reference => IsPublic(reference.Member, property.ContainingType));
                return (accessible || uses[property].Any()) && uses[property].All(read => read is { Reader.ContainingType: { } reader }
                        && read.FindOperation(host, token) is IPropertyReferenceOperation access && !IsCapturedAsSyntax(access, host)
                        && (accessible || (IsReachable(property, access, reader, references, parameters, end.Compilation)
                        && (value is not IDelegateCreationOperation { Target: IMethodReferenceOperation method } || IsInvokedAs(access, method)))));
            }

            ImmutableArray<(IMethodSymbol Method, IMethodSymbol Target)> forwarders = [
                .. from method in members.OfType<IMethodSymbol>()
                   where uses[method].Any() && folding.IsFoldable(method)
                   from returned in folding.ReturnedValue(method, token)
                   let target = ForwardedMethod(method, returned.Value)
                   where target is not null && uses[method].OfType<MemberRead>().All(read => read.FindOperation(host, token) is IInvocationOperation call
                           && !IsCapturedAsSyntax(call, host) && CanCall(call, target))
                       && !TraverseBreadthFirst([target], Callees, DeclarationComparer.s_shared).Any(callee => IsSame(callee, method))
                   select (method, target),
            ];
            ImmutableHashSet<ISymbol> forwardingMethods = [with(DeclarationComparer.s_shared), .. forwarders.Select(static forwarder => forwarder.Method)];
            return [
                .. forwarders.Select(static forwarder
                    => Diagnostic.Create(Descriptors.ForwardingMethod, forwarder.Method.Locations[0], DisplayName(forwarder.Method), DisplayName(forwarder.Target))),
                .. from property in members.OfType<IPropertySymbol>()
                   from returned in folding.ReturnedValue(property, token)
                   where folding.IsForwarding(property, returned.Value, token) && IsReplaceable(property, returned.Value)
                   select Diagnostic.Create(Descriptors.ForwardingProperty, property.Locations[0], property.Name, returned.Value.Syntax),
                .. (from member in members
                    where member.DeclaredAccessibility is not Accessibility.Private && !forwardingMethods.Contains(member)
                    let read = uses.OnlyRead(member)
                    where read is not null && !forwardingMethods.Contains(read.Reader) && folding.IsFoldable(member) && !uses.IsCyclic(member)
                    select folding.Fold(Descriptors.FoldedMember, member, read, token, DisplayName(member), $"{read.Reader.ContainingType?.Name}.{ReaderName(read.Reader)}"))
                    .OfType<Diagnostic>(),
            ];
        }
    }

    // --- [EVALUATION]

    private static bool IsDeferred(IOperation operation, IOperation root)
        => Iterate(operation, static child => child.Parent).TakeWhile(ancestor => ancestor != root)
            .Any(static ancestor => IsConditionallyEvaluated(ancestor)
                || ancestor.Parent is IWhileLoopOperation { ConditionIsTop: false } or IAnonymousFunctionOperation or ILocalFunctionOperation or ITranslatedQueryOperation);

    private static bool IsMutated(IOperation variable)
        => Iterate(variable, static part => part.Type is { IsReferenceType: false } && part.Parent is IFieldReferenceOperation { Instance: var receiver } field
                && receiver == part ? field : null)
            .Any(static part => IsWrite(part) || part.Syntax.Parent is RefExpressionSyntax || (part.Type is { IsReferenceType: false } && part.Parent switch {
                IInvocationOperation { Instance: var receiver, TargetMethod.IsReadOnly: false } => receiver == part,
                IPropertyReferenceOperation { Instance: var receiver } property => receiver == part && (IsWrite(property) || property.Property.GetMethod is { IsReadOnly: false }),
                _ => false,
            }));

    private static bool KeepsValue(ImmutableArray<IOperation> reads, IOperation value, IOperation argument)
        => !reads.Any(IsMutated) && (argument.ConstantValue.HasValue
            || (argument.Syntax is IdentifierNameSyntax && Variable(argument) is { } variable and not IParameterSymbol { RefKind: not RefKind.None }
                && !References(argument, variable).Any(IsMutated))
            || (reads is [var read] && !IsDeferred(read, value) && RuntimeSymbols.IsTotal(argument) && RuntimeSymbols.IsTotal(value)));

    private static bool IsAddressTaken(IOperation variable)
        => Iterate(variable, static part => part.Parent is IFieldReferenceOperation { Instance: var receiver } field && receiver == part ? field : null).Last().Parent is IAddressOfOperation;

    private static bool IsUncapturedVariable(IOperation argument)
        => Variable(argument) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and { } variable
        && References(argument, variable).All(reference => CallGraph.EnclosingFunction(reference) switch {
            IAnonymousFunctionOperation function => IsSame(function.Symbol, variable.ContainingSymbol),
            ILocalFunctionOperation function => IsSame(function.Symbol, variable.ContainingSymbol),
            _ => true,
        });

    private static bool ChangesOverload(IOperation read, IOperation value)
        => value.DescendantsAndSelf().OfType<IAnonymousFunctionOperation>().Any() is var hasLambda
        && (hasLambda || read is IMethodReferenceOperation)
        && Iterate(read, static child => child.Parent)
            .Where(ancestor => ancestor is IAnonymousFunctionOperation || (hasLambda && ancestor == read && ancestor is IMethodReferenceOperation))
            .Select(static function => Iterate(function.Parent, static outer => outer is IDelegateCreationOperation or IConversionOperation ? outer.Parent : null).LastOrDefault())
            .OfType<IArgumentOperation>().Select(static argument => argument.Parent).OfType<IInvocationOperation>()
            .Any(static call => call is { TargetMethod: var method, SemanticModel: { } model }
                && (method.IsGenericMethod || method.ContainingType is { IsExtension: true, IsGenericType: true })
                && model.LookupSymbols(
                    call.Syntax.SpanStart, (method.IsExtensionMethod ? Receiver(call) : call.Instance) is { } receiver ? SkipConversions(receiver).Type : method.ContainingType,
                    method.Name, includeReducedExtensionMethods: true).OfType<IMethodSymbol>().Skip(1).Any());

    private static bool IsUnsafe(SyntaxNode node)
        => node.AncestorsAndSelf().Any(static ancestor => ancestor is UnsafeStatementSyntax || (ancestor is MemberDeclarationSyntax member && member.Modifiers.Any(SyntaxKind.UnsafeKeyword)));

    // --- [NAMES]

    private static IEnumerable<string> DeclaredNames(SyntaxNode node, SemanticModel model, CancellationToken token)
        => from identifier in node.DescendantTokens()
           where identifier.IsKind(SyntaxKind.IdentifierToken) && identifier.Parent is not SimpleNameSyntax
               && model.GetDeclaredSymbol(identifier.Parent!, token) is ILocalSymbol or IParameterSymbol or IRangeVariableSymbol or ITypeParameterSymbol or IMethodSymbol { MethodKind: MethodKind.LocalFunction }
           select identifier.ValueText;

    // --- [FORWARDERS]

    private static IMethodSymbol? ForwardedMethod(IMethodSymbol method, IOperation value)
        => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, ReturnsByRef: false, ReturnsByRefReadonly: false, ContainingType.StaticConstructors.IsEmpty: true }
            && SkipConversions(value) is IInvocationOperation {
                Instance: null, TargetMethod: { MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ContainingType.IsGenericType: false } target,
            } call
            && !IsSame(target.ContainingType, method.ContainingType) && method.Arity == target.Arity
            && SymbolEqualityComparer.IncludeNullability.Equals(method.ReturnType, target.ReturnType) && method.ReturnNullableAnnotation == target.ReturnNullableAnnotation
            && method.GetReturnTypeAttributes().IsEmpty && target.GetReturnTypeAttributes().IsEmpty
            && target.TypeArguments.SequenceEqual<ITypeSymbol>(method.TypeParameters, SymbolEqualityComparer.Default)
            && call.Arguments.Length == method.Parameters.Length
            && call.Arguments.All(static argument => argument is {
                ArgumentKind: ArgumentKind.Explicit, Parameter: { RefKind: RefKind.None } parameter, Value: IParameterReferenceOperation source,
            }
                && parameter.Ordinal == source.Parameter.Ordinal && !source.Parameter.IsParams && !source.Parameter.HasExplicitDefaultValue
                && parameter.GetAttributes().IsEmpty && parameter.NullableAnnotation == source.Parameter.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(parameter.Type, source.Parameter.Type))
            ? target
            : null;

    private static bool CanCall(IInvocationOperation invocation, IMethodSymbol target)
        => invocation.Syntax is InvocationExpressionSyntax call && invocation.SemanticModel is { } model
        && (call.Expression switch { MemberAccessExpressionSyntax access => access.Name, SimpleNameSyntax simple => simple, _ => null }) is { } name
        && SyntaxFactory.ParseToken($"@{target.Name}") is var identifier
        && SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
            SyntaxFactory.ParseExpression(target.ContainingType.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat)),
            name is GenericNameSyntax generic ? generic.WithIdentifier(identifier) : SyntaxFactory.IdentifierName(identifier)) is var qualified
        && model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(qualified), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bound
        && IsSame(bound, target)
        && SymbolEqualityComparer.IncludeNullability.Equals(bound.ContainingType, target.ContainingType)
        && bound.TypeArguments.SequenceEqual<ITypeSymbol>(invocation.TargetMethod.TypeArguments, SymbolEqualityComparer.IncludeNullability);

    private static bool IsPublic(ISymbol symbol, INamedTypeSymbol owner)
        => symbol switch {
            _ when symbol is ITypeParameterSymbol or IDynamicTypeSymbol || SymbolEqualityComparer.Default.Equals(symbol, owner) => true,
            IArrayTypeSymbol array => IsPublic(array.ElementType, owner),
            IErrorTypeSymbol or { DeclaredAccessibility: not Accessibility.Public } or IPropertySymbol { GetMethod: null } => false,
            { ContainingType: { } container } when !IsPublic(container, owner) => false,
            INamedTypeSymbol type => type.TypeArguments.All(argument => IsPublic(argument, owner)),
            IMethodSymbol method => method.TypeArguments.All(argument => IsPublic(argument, owner)),
            IPropertySymbol { GetMethod: { } getter } => IsPublic(getter, owner),
            _ => true,
        };

    private static bool BindsTo(ISymbol symbol, SyntaxNode syntax, IPropertyReferenceOperation access)
        => syntax is ExpressionSyntax expression && access.SemanticModel is { } model
        && model.GetSpeculativeSymbolInfo(access.Syntax.SpanStart, expression, SpeculativeBindingOption.BindAsExpression) is var binding
        && (SymbolEqualityComparer.Default.Equals(binding.Symbol, symbol)
            || (symbol is IMethodSymbol && binding.CandidateReason is CandidateReason.MemberGroup && binding.CandidateSymbols.Contains(symbol, SymbolEqualityComparer.Default)));

    private static bool IsReachable(
        IPropertySymbol property, IPropertyReferenceOperation access, INamedTypeSymbol reader, ImmutableArray<IMemberReferenceOperation> references,
        ImmutableArray<IParameterReferenceOperation> parameters, Compilation compilation)
        => (SymbolEqualityComparer.Default.Equals(reader, property.ContainingType)
            && access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) is var isOwnInstance
        && parameters.All(parameter => isOwnInstance && BindsTo(parameter.Parameter, parameter.Syntax, access))
        && references.All(reference => compilation.IsSymbolAccessibleWithin(reference.Member, reader, reference.Instance?.Type)
            && (reference is not IPropertyReferenceOperation { Property.GetMethod: var getter }
                || (getter is not null && compilation.IsSymbolAccessibleWithin(getter, reader, reference.Instance?.Type)))
            && (!isOwnInstance || reference.Instance is not (null or IInstanceReferenceOperation) || BindsTo(reference.Member, reference.Syntax, access)));

    private static bool IsInvokedAs(IPropertyReferenceOperation access, IMethodReferenceOperation reference)
        => access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
        && ExplicitParent(access) is IInvocationOperation {
            TargetMethod: { MethodKind: MethodKind.DelegateInvoke } invoke, Syntax: InvocationExpressionSyntax call, SemanticModel: { } model,
        }
        && reference.Syntax is ExpressionSyntax method
        && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method.ReturnType, invoke.ReturnType)
        && reference.Method.Parameters.Select(static parameter => parameter.RefKind).SequenceEqual(invoke.Parameters.Select(static parameter => parameter.RefKind))
        && reference.Method.Parameters.Select(static parameter => parameter.Type)
            .SequenceEqual(invoke.Parameters.Select(static parameter => parameter.Type), SymbolEqualityComparer.IncludeNullability)
        && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method,
            model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(method), SpeculativeBindingOption.BindAsExpression).Symbol);

    // --- [FOLDS]

    private sealed class MemberFolding(CompilationStart host, IMethodSymbol? entryPoint) {
        private readonly bool _hasFriendAssembly = HasFriendAssembly(host);

        private readonly ImmutableArray<ISymbol> _cells = [
            .. new[] { typeof(Lazy<>), typeof(ThreadLocal<>), typeof(AsyncLocal<>), typeof(StrongBox<>) }.Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Threading.Channels.Channel`1", "T:System.Threading.Channels.Channel`2"),
            .. host.Table(static start => new LanguageExtSymbols(start)).Atoms,
        ];

        private readonly ImmutableArray<ISymbol> _sets = [
            .. new[] { typeof(HashSet<>), typeof(ImmutableHashSet<>) }.Select(host.Type).OfType<ISymbol>(), .. host.Members("T:System.Collections.Frozen.FrozenSet`1"),
        ];

        private readonly ImmutableArray<ISymbol> _setFactories = host.Members(
            $"O:{typeof(ImmutableHashSet).FullName}.{nameof(ImmutableHashSet.ToImmutableHashSet)}", $"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.ToArray)}",
            "O:System.Linq.Enumerable.ToHashSet", "O:System.Collections.Frozen.FrozenSet.ToFrozenSet");

        private readonly ImmutableArray<ISymbol> _contains = host.Members(
            $"O:{typeof(HashSet<>).FullName}.{nameof(HashSet<>.Contains)}", $"O:{typeof(ImmutableHashSet<>).FullName}.{nameof(ImmutableHashSet<>.Contains)}",
            $"O:{typeof(ICollection<>).FullName}.{nameof(ICollection<>.Contains)}",
            "O:System.Collections.Frozen.FrozenSet`1.Contains", "O:System.Collections.Generic.IReadOnlySet`1.Contains",
            "M:System.Linq.Enumerable.Contains``1(System.Collections.Generic.IEnumerable{``0},``0)",
            "M:System.MemoryExtensions.Contains``1(System.Span{``0},``0)", "M:System.MemoryExtensions.Contains``1(System.ReadOnlySpan{``0},``0)");

        private readonly ConcurrentDictionary<SyntaxTree, bool> _linked = new();

        private readonly ConcurrentDictionary<ISymbol, ImmutableArray<(ExpressionSyntax Body, IOperation Value)>> _values = new(DeclarationComparer.s_shared);

        private readonly ImmutableArray<INamedTypeSymbol> _callerInformation = [
            .. new[] { typeof(CallerMemberNameAttribute), typeof(CallerLineNumberAttribute), typeof(CallerFilePathAttribute) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];

        // --- [ELIGIBILITY]

        internal bool IsLinked(SyntaxTree tree)
            => _linked.GetOrAdd(tree, source
                => host.Options.AnalyzerConfigOptionsProvider.GetOptions(source).TryGetValue("build_metadata.Compile.Link", out string? link) && !string.IsNullOrEmpty(link));

        internal bool IsAssemblyLocal(ISymbol symbol)
            => ContainingSymbols(symbol).TakeWhile(static container => container is not INamespaceSymbol).Any(container => container.DeclaredAccessibility is Accessibility.Private
                || (!_hasFriendAssembly && container.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal));

        internal bool IsFoldable(ISymbol symbol)
            => symbol is {
                IsImplicitlyDeclared: false, IsExtern: false, IsVirtual: false, IsAbstract: false, IsOverride: false,
                ContainingType: { IsExtension: false, IsAnonymousType: false, TypeKind: not TypeKind.Enum } owner,
            }
            && (symbol.IsStatic || !owner.IsValueType) && symbol.GetAttributes().IsEmpty && IsAssemblyLocal(symbol) && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is {
                    IsIndexer: false, SetMethod: null, ReturnsByRef: false, ReturnsByRefReadonly: false, IsPartialDefinition: false, PartialDefinitionPart: null,
                    ExplicitInterfaceImplementations.IsEmpty: true,
                } && !HasBackingField(property),
                IMethodSymbol method => method is {
                    MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ReturnsByRef: false, ReturnsByRefReadonly: false,
                    IsPartialDefinition: false, PartialDefinitionPart: null,
                } && method.GetReturnTypeAttributes().IsEmpty && !IsSame(method, entryPoint)
                    && method.Parameters.All(static parameter => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false } && parameter.GetAttributes().IsEmpty),
                _ => false,
            } && !ImplementsInterfaceMember(symbol);

        // --- [VALUES]

        internal ImmutableArray<(ExpressionSyntax Body, IOperation Value)> ReturnedValue(ISymbol member, CancellationToken token)
            => _values.GetOrAdd(member, symbol => symbol.DeclaringSyntaxReferences is [var declaration] && ReturnedExpression(declaration.GetSyntax(token)) is { } body
                && SourceOperations.Expression(host.Model(body.SyntaxTree), body, token) is { } operation
                    ? [
                        (body, Iterate(operation, value => value.Parent is { Syntax: var syntax } parent && syntax == body
                            && parent is not (IReturnOperation or IBlockOperation or IExpressionStatementOperation or ISymbolInitializerOperation) ? parent : null).Last()),
                    ]
                    : []);

        private static ExpressionSyntax? ReturnedExpression(SyntaxNode? declaration)
            => declaration switch {
                VariableDeclaratorSyntax { Initializer.Value: var value } => value,
                MethodDeclarationSyntax method => method.ExpressionBody?.Expression ?? ReturnedExpression(method.Body),
                PropertyDeclarationSyntax { ExpressionBody.Expression: var value } => value,
                IndexerDeclarationSyntax { ExpressionBody.Expression: var value } => value,
                BasePropertyDeclarationSyntax { AccessorList.Accessors: [{ RawKind: (int)SyntaxKind.GetAccessorDeclaration } getter] }
                    => getter.ExpressionBody?.Expression ?? ReturnedExpression(getter.Body),
                BlockSyntax { Statements: [ReturnStatementSyntax { Expression: var value }] } => value,
                BlockSyntax { Statements: [ExpressionStatementSyntax { Expression: var value }] } => value,
                _ => null,
            };

        // --- [PROPERTIES]

        internal bool IsForwarding(IPropertySymbol property, IOperation value, CancellationToken token) {
            bool IsStable(IOperation receiver)
                => Iterate(receiver, static operation => operation switch {
                    IConditionalAccessInstanceOperation access => ConditionalReceiver(access),
                    IMemberReferenceOperation { Instance: { } instance and not IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } => instance,
                    _ => null,
                }).Last() switch {
                    IMemberReferenceOperation { Instance: null, Member: { IsStatic: var isStatic, ContainingType: var owner }, Type: var type }
                        => isStatic && (!IsSame(owner, property.ContainingType) || !IsOneOf(type, _cells)),
                    IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Type: var type } => !IsOneOf(type, _cells),
                    IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var owner }, Type: var type }
                        => IsSame(owner, property.ContainingType) && !IsOneOf(type, _cells),
                    _ => false,
                };
            bool IsOwnParameter(IOperation index, int ordinal)
                => index is IParameterReferenceOperation { Parameter: var parameter } && IsSame(AssociatedMember(parameter.ContainingSymbol), property) && parameter.Ordinal == ordinal;
            ImmutableArray<IOperation> chain = [
                .. Iterate(value is IDelegateCreationOperation { IsImplicit: true } creation ? creation.Target : value, static operation => operation is IConditionalAccessOperation access ? access.WhenNotNull : null),
            ];
            return property is {
                SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtern: false, IsPartialDefinition: false, PartialDefinitionPart: null,
                ReturnsByRef: false, ReturnsByRefReadonly: false, GetMethod: { } getter,
            }
                && property.GetAttributes().IsEmpty && getter.GetAttributes().IsEmpty && getter.GetReturnTypeAttributes().IsEmpty
                && !property.DeclaringSyntaxReferences.Any(declaration
                    => declaration.GetSyntax(token) is BasePropertyDeclarationSyntax { Modifiers: var modifiers } && modifiers.Any(SyntaxKind.NewKeyword))
                && !ImplementsInterfaceMember(property)
                && chain.OfType<IConditionalAccessOperation>().All(access => IsStable(access.Operation))
                && chain.Last() switch {
                    IPropertyReferenceOperation { Instance: { } instance, Property.IsIndexer: true, Arguments: var arguments } => IsStable(instance)
                        && arguments.Length == property.Parameters.Length
                        && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } && IsOwnParameter(argument.Value, parameter.Ordinal)),
                    IArrayElementReferenceOperation { ArrayReference: var array, Indices: var indices } => IsStable(array) && indices.Length == property.Parameters.Length
                        && indices.Select(IsOwnParameter).All(static isOwn => isOwn),
                    (IFieldReferenceOperation or IPropertyReferenceOperation or IMethodReferenceOperation) and IMemberReferenceOperation { Instance: { } instance } => IsStable(instance),
                    (IFieldReferenceOperation or IPropertyReferenceOperation or IMethodReferenceOperation) and IMemberReferenceOperation { Member: { IsStatic: true, ContainingType: var owner } }
                        => !IsSame(owner, property.ContainingType),
                    _ => false,
                };
        }

        // --- [FOLDS]

        internal Diagnostic? Fold(DiagnosticDescriptor rule, ISymbol member, MemberRead read, CancellationToken token, params ImmutableArray<object?> arguments)
            => ReturnedValue(member, token) is [(var body, var value)] && !IsLinked(body.SyntaxTree) && !IsLinked(read.Site.SyntaxTree)
            && !(member is IFieldSymbol && value.DescendantsAndSelf().All(static operation => operation is ILiteralOperation or IDefaultValueOperation
                or IFieldReferenceOperation { Field.IsConst: true } or IUnaryOperation { OperatorMethod: null } or IBinaryOperation { OperatorMethod: null }
                or IConversionOperation { OperatorMethod: null }))
            && !(member is IPropertySymbol property && IsForwarding(property, value, token)) && (member is not IMethodSymbol method || ForwardedMethod(method, value) is null)
            && read.FindOperation(host, token) is { SemanticModel: { } model } operation
            && (member is IFieldSymbol { IsConst: false } && (SkipConversions(value).Type is IArrayTypeSymbol || IsOneOf(SkipConversions(value).Type, _sets))
                    && SetElements(value) is { IsEmpty: false } elements && elements.All(static element => element.ConstantValue.HasValue)
                    && elements.Select(static element => element.ConstantValue.Value).ToImmutableHashSet().Count == elements.Length
                ? MembershipEdits(operation, value, elements)
                : InlineEdits(member, body, value, operation, token)) is { IsEmpty: false } edits
            && member.DeclaringSyntaxReferences[0].GetSyntax(token) is var declaration
                ? rule.TryWith(
                    member.Locations[0], model,
                    [
                        .. edits,
                        Edits.Remove(
                            declaration is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1, Parent: FieldDeclarationSyntax field } } ? field : declaration, token),
                    ],
                    token, arguments)
                : null;

        private ImmutableArray<Edit> InlineEdits(ISymbol member, ExpressionSyntax body, IOperation value, IOperation read, CancellationToken token)
            => CallGraph.Instance(read) is var instance && CallGraph.Arguments(read) is var arguments
            && instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } is var sameReceiver && (sameReceiver
                || (read is not IMethodReferenceOperation && instance is { Syntax: IdentifierNameSyntax } && Variable(instance) is not null))
            && !IsWrite(read) && ExplicitParent(read) is not (IArgumentOperation { Parameter.RefKind: not RefKind.None } or IAddressOfOperation)
            && !IsCapturedAsSyntax(read, host) && !value.DescendantsAndSelf().Any(operation => operation is INameOfOperation
                || (operation is IArgumentOperation { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
                    && parameter.GetAttributes().Any(attribute => IsOneOf(attribute.AttributeClass, _callerInformation))))
            && !body.DescendantNodesAndSelf().OfType<BaseExpressionSyntax>().Any()
            && (IsOverflowChecked(read.Syntax) == IsOverflowChecked(body) || !value.DescendantsAndSelf().Any(static operation
                => operation is IBinaryOperation or IUnaryOperation or IConversionOperation or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
            && (!IsUnsafe(body) || IsUnsafe(read.Syntax))
            && (member is not IFieldSymbol { IsConst: false } || value.ConstantValue.HasValue || ((value.Type?.IsValueType is true || value is ITypeOfOperation) && RuntimeSymbols.IsTotal(value))
                || (!IsInside<IAnonymousFunctionOperation>(read) && FirstAncestor<ISymbolInitializerOperation>(read) switch {
                    IFieldInitializerOperation { InitializedFields: var fields } => fields.All(static field => field.IsStatic),
                    IPropertyInitializerOperation { InitializedProperties: var properties } => properties.All(static property => property.IsStatic),
                    _ => false,
                }))
            && (member is not IMethodSymbol { IsAsync: true } || (ExplicitParent(read) is IAwaitOperation && SkipConversions(value) is IAwaitOperation))
            && read.SemanticModel is { } model && host.Model(body.SyntaxTree) is var source
            && !DeclaredNames(body, source, token).Any(name => model.LookupSymbols(read.Syntax.SpanStart, name: name).Any(static symbol => symbol is IParameterSymbol or ILocalSymbol
                    or IRangeVariableSymbol or ITypeParameterSymbol or IMethodSymbol { MethodKind: MethodKind.LocalFunction })
                || arguments.Any(argument => argument.Value.DescendantsAndSelf().Any(part => part.Syntax is IdentifierNameSyntax id && string.Equals(id.Identifier.ValueText, name, StringComparison.Ordinal))))
            && !ChangesOverload(read, value) && KeepsArguments(value, arguments, sameReceiver)
                ? Edits.Fold(
                    member is IMethodSymbol { IsAsync: true } && ExplicitParent(read) is IAwaitOperation { Syntax: var wait } ? wait : read.Syntax, read, body, source, token)
                : [];

        private bool KeepsArguments(IOperation value, ImmutableArray<IArgumentOperation> arguments, bool sameReceiver)
            => value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                .ToLookup(static read => read.Parameter.OriginalDefinition, static IOperation (read) => read, SymbolEqualityComparer.Default) is var reads
            && ((sameReceiver && arguments.All(static argument => argument.Value.Syntax is IdentifierNameSyntax name
                    && string.Equals(name.Identifier.ValueText, argument.Parameter?.Name, StringComparison.Ordinal)))
                || !value.DescendantsAndSelf().Any(operation => operation is IInstanceReferenceOperation { IsImplicit: true }
                        or IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: not (MethodKind.AnonymousFunction or MethodKind.LocalFunction) } }
                    && IsCapturedAsSyntax(operation, host)))
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter.OriginalDefinition: { } parameter, Value: var supplied }
                && supplied is not IConversionOperation { IsImplicit: true }
                && KeepsValue([.. reads[parameter]], value, supplied) && (!reads[parameter].Any(IsAddressTaken) || IsUncapturedVariable(supplied)));

        private bool IsOverflowChecked(SyntaxNode node)
            => node.Ancestors().FirstOrDefault(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax) switch {
                { RawKind: (int)SyntaxKind.CheckedExpression or (int)SyntaxKind.CheckedStatement } => true,
                { } => false,
                _ => host.Compilation.Options.CheckOverflow,
            };

        // --- [SETS]

        private ImmutableArray<IOperation> SetElements(IOperation value)
            => SkipConversions(Iterate(value, operation => SkipConversions(operation)
                        is IInvocationOperation { Instance: null, Arguments: [{ Value: { Syntax.Parent: MemberAccessExpressionSyntax } source }, ..] arguments, TargetMethod: var method }
                    && IsOneOf(method, _setFactories) && arguments.Skip(1).All(static argument => IsNullConstant(argument.Value)) ? source : null).Last()) switch {
                        ICollectionExpressionOperation { Syntax: CollectionExpressionSyntax syntax } collection when syntax.Elements.All(static element => element is ExpressionElementSyntax)
                            => collection.Elements,
                        IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
                        IObjectCreationOperation { Arguments.IsEmpty: true, Initializer.Initializers: var additions }
                            when additions.All(static addition => addition is IInvocationOperation { Arguments.Length: 1 })
                            => [.. additions.OfType<IInvocationOperation>().Select(static addition => addition.Arguments[0].Value)],
                        _ => [],
                    };

        private ImmutableArray<Edit> MembershipEdits(IOperation read, IOperation value, ImmutableArray<IOperation> elements)
            => (ExplicitParent(read) switch {
                IInvocationOperation { Instance: not null, Arguments: [var argument] } contains when IsOneOf(contains.TargetMethod, _contains) => (contains, argument.Value),
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Arguments: [_, var argument] } contains } when IsOneOf(contains.TargetMethod, _contains)
                    => (contains, argument.Value),
                _ => default((IInvocationOperation Call, IOperation Item)?),
            }) is ( { } call, { } item) && !IsCapturedAsSyntax(read, host)
                && SymbolEqualityComparer.Default.Equals(SkipConversions(item).Type, SkipConversions(value).Type switch {
                    IArrayTypeSymbol { ElementType: var element } => element,
                    INamedTypeSymbol { TypeArguments: [var element] } => element,
                    _ => null,
                })
                ? [
                    ExplicitParent(call) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } negation
                        ? Edits.Replace(negation.Syntax, $"{item} is not {elements.Select(SkipConversions): and not}")
                        : Edits.Replace(call.Syntax, $"{item} is {elements.Select(SkipConversions): or}"),
                ]
                : [];
    }
}
