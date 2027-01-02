using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;
using Taraz.CSharp.LanguageExt;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class SingleReaderRule() : CompilationStartAnalyzer(Descriptors.SingleReader, Descriptors.ForwardingProperty, Descriptors.FoldedMember, Descriptors.ForwardingMethod) {
    private sealed class MemberFolding(CompilationStart host, IMethodSymbol? entryPoint) {
        private readonly bool _hasFriendAssembly = HasFriendAssembly(host);

        private readonly ImmutableArray<ISymbol> _cells = [
            .. new[] { typeof(Lazy<>), typeof(ThreadLocal<>), typeof(AsyncLocal<>), typeof(StrongBox<>) }.Select(host.Type).OfType<ISymbol>(),
            .. host.Members("T:System.Threading.Channels.Channel`1", "T:System.Threading.Channels.Channel`2"),
            .. LanguageExtSymbols.For(host).Atoms,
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

        private readonly ImmutableArray<INamedTypeSymbol> _callerInformation = [
            .. new[] { typeof(CallerMemberNameAttribute), typeof(CallerLineNumberAttribute), typeof(CallerFilePathAttribute) }.Select(host.Type).OfType<INamedTypeSymbol>(),
        ];

        // --- [SCOPES]

        internal ScopeAnalyzer<SymbolAnalysisContext>? Open(INamedTypeSymbol owner) {
            ImmutableHashSet<ISymbol> candidates = [
                with(DeclarationComparer.s_shared), .. owner.GetMembers().Where(member => member.DeclaredAccessibility is Accessibility.Private && IsFoldable(member)),
            ];
            IEnumerable<Diagnostic> FindPrivate(MemberUses uses, SymbolAnalysisContext end) {
                CancellationToken token = end.CancellationToken;
                ImmutableHashSet<Location> conditional = [
                    .. from part in owner.DeclaringSyntaxReferences
                       let declaration = part.GetSyntax(token)
                       where declaration.ContainsDirectives
                       from location in ConditionalReads(declaration, uses.Singles.Select(static pair => pair.Member.Name), token)
                       select location,
                ];
                return uses.Singles.Where(pair => !conditional.Contains(pair.Member.Locations[0]) && !uses.IsCyclic(pair.Member))
                    .Select(pair => Fold(Descriptors.SingleReader, pair.Member, pair.Read, static _ => false, token, pair.Member.Name, ReaderName(pair.Read.Reader))).OfType<Diagnostic>();
            }

            return candidates.IsEmpty ? null : new MemberReferences<SymbolAnalysisContext>(candidates.Contains, FindPrivate);
        }

        private IEnumerable<Location> ConditionalReads(SyntaxNode declaration, IEnumerable<string> candidates, CancellationToken token) {
            SyntaxTree source = declaration.SyntaxTree;
            ImmutableHashSet<string> names = [with(StringComparer.Ordinal), .. candidates];
            if (names.IsEmpty) return [];

            bool MayRead(SyntaxTrivia region) {
                token.ThrowIfCancellationRequested();
                return SyntaxFactory.ParseTokens(region.ToString(), options: (CSharpParseOptions)source.Options)
                    .Any(item => item.IsKind(SyntaxKind.InterpolatedStringToken) || (item.IsKind(SyntaxKind.IdentifierToken) && names.Contains(item.ValueText)));
            }

            ImmutableArray<SyntaxTrivia> trivia = [
                .. declaration.DescendantTrivia(static node => node.ContainsDirectives).Where(static item => item.Kind() is SyntaxKind.IfDirectiveTrivia or SyntaxKind.DisabledTextTrivia),
            ];
            ImmutableArray<TextSpan> disabled = [.. trivia.Where(item => item.IsKind(SyntaxKind.DisabledTextTrivia) && MayRead(item)).Select(static item => item.Span)];
            if (disabled.IsEmpty) return [];

            static TextChange Blank(TextSpan span) => new(span, new string(' ', span.Length));
            static bool Fixed(DirectiveTriviaSyntax directive, bool value)
                => directive is ConditionalDirectiveTriviaSyntax condition && condition.ConditionValue == value
                && !condition.Condition.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>().Any();

            ImmutableArray<(TextSpan Body, TextSpan Before, TextSpan After)> branches = [
                .. from opening in trivia.Select(static item => item.GetStructure()).OfType<IfDirectiveTriviaSyntax>()
                   let directives = opening.GetRelatedDirectives()
                   where directives[^1] is EndIfDirectiveTriviaSyntax
                   let last = directives.Find(static item => Fixed(item, value: true))
                   from pair in directives.Zip(directives.Skip(1), static (start, end) => (Start: start, End: end))
                   where pair.Start is BranchingDirectiveTriviaSyntax { BranchTaken: false }
                       && (last is null || pair.Start.SpanStart <= last.SpanStart) && !Fixed(pair.Start, value: false)
                   select (TextSpan.FromBounds(pair.Start.FullSpan.End, pair.End.SpanStart),
                       TextSpan.FromBounds(opening.SpanStart, pair.Start.Span.End), TextSpan.FromBounds(pair.End.SpanStart, directives[^1].Span.End)),
            ];
            return from span in disabled
                   let body = branches.LastOrDefault(branch => branch.Body.Contains(span)).Body
                   where !body.IsEmpty
                   group span by body into regions
                   let changes = branches.Where(branch => branch.Body.Contains(regions.Key)).SelectMany(static branch => new[] { Blank(branch.Before), Blank(branch.After) })
                   let alternate = source.WithChangedText(source.GetText(token).WithChanges(changes))
                   let root = alternate.GetRoot(token)
                   let model = new Lazy<SemanticModel>(() => host.Compilation.ReplaceSyntaxTree(source, alternate).GetSemanticModel(alternate))
                   from region in regions
                   from name in root.DescendantNodes(region).OfType<SimpleNameSyntax>()
                   where region.Contains(name.Identifier.Span) && names.Contains(name.Identifier.ValueText)
                   from target in ReferencedSymbols(model.Value.GetSymbolInfo(name, token))
                   from location in OriginalDeclaration(target).Locations
                   where location.IsInSource
                   select location.SourceTree == alternate ? Location.Create(source, location.SourceSpan) : location;
        }

        internal bool IsCandidate(ISymbol member)
            => IsSame(member.ContainingAssembly, host.Compilation.Assembly)
            && member is IFieldSymbol { DeclaredAccessibility: not Accessibility.Private } or IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary }
            && IsInSource(member) && IsAssemblyLocal(member);

        internal IEnumerable<Diagnostic> Find(MemberUses uses, CompilationAnalysisContext end) {
            CancellationToken token = end.CancellationToken;
            ImmutableArray<ISymbol> members = [
                .. uses.Members.Where(member => !member.IsImplicitlyDeclared && !member.DeclaringSyntaxReferences.Any(declaration => IsLinked(declaration.SyntaxTree))
                        && uses[member].All(read => !IsLinked(read.Site.SyntaxTree))),
            ];

            IEnumerable<ISymbol> Callees(ISymbol member)
                => ReturnedValue(member, token) is (_, var value) && SkipConversions(value) is IInvocationOperation { TargetMethod.OriginalDefinition: var callee } ? [callee] : [];

            bool IsReplaceable(IPropertySymbol property, IOperation value) {
                ImmutableArray<IMemberReferenceOperation> references = [.. value.DescendantsAndSelf().OfType<IMemberReferenceOperation>()];
                ImmutableArray<IParameterReferenceOperation> parameters = [
                    .. value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                        .Where(static reference => reference.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }),
                ];
                bool accessible = value is not IDelegateCreationOperation && property.DeclaredAccessibility is not Accessibility.Private && !IsExternallyVisible(property)
                    && parameters.IsEmpty && references.All(reference => IsPublic(reference.Member, property.ContainingType));
                return (accessible || !uses[property].IsEmpty) && uses[property].All(read => read is { Reader.ContainingType: { } reader }
                    && read.FindOperation(host, token) is IPropertyReferenceOperation access && !IsCapturedAsSyntax(access, host)
                    && (accessible || (IsReachable(property, access, reader, references, parameters, end.Compilation)
                        && (value is not IDelegateCreationOperation { Target: IMethodReferenceOperation method } || IsInvokedAs(access, method)))));
            }

            ImmutableArray<(IMethodSymbol Method, IMethodSymbol Target)> forwarders = [
                .. from method in members.OfType<IMethodSymbol>()
                   where !uses[method].IsEmpty && IsFoldable(method)
                   let target = ReturnedValue(method, token) is (_, var value) ? ForwardedMethod(method, value) : null
                   where target is not null && uses[method].All(read => read.FindOperation(host, token) is IInvocationOperation call
                           && !IsCapturedAsSyntax(call, host) && CanCall(call, target))
                       && !TraverseBreadthFirst([target], Callees, DeclarationComparer.s_shared).Any(callee => IsSame(callee, method))
                   select (method, target),
            ];
            ImmutableHashSet<ISymbol> forwardingMethods = [with(DeclarationComparer.s_shared), .. forwarders.Select(static forwarder => forwarder.Method)];
            return [
                .. forwarders.Select(static forwarder
                    => Diagnostic.Create(Descriptors.ForwardingMethod, forwarder.Method.Locations[0], DisplayName(forwarder.Method), DisplayName(forwarder.Target))),
                .. from property in members.OfType<IPropertySymbol>()
                   let value = ReturnedValue(property, token)?.Value
                   where value is not null && IsForwarding(property, value, token) && IsReplaceable(property, value)
                   select Diagnostic.Create(Descriptors.ForwardingProperty, property.Locations[0], property.Name, value.Syntax),
                .. (from member in members
                    where member.DeclaredAccessibility is not Accessibility.Private && !forwardingMethods.Contains(member)
                    let read = uses.OnlyRead(member)
                    where read is not null && !forwardingMethods.Contains(read.Reader) && IsFoldable(member) && !uses.IsCyclic(member)
                    select Fold(Descriptors.FoldedMember, member, read, reader => IsFoldable(reader) && uses.IsUnreferenced(reader),
                        token, DisplayName(member), $"{read.Reader.ContainingType?.Name}.{ReaderName(read.Reader)}"))
                    .OfType<Diagnostic>(),
            ];
        }

        // --- [ELIGIBILITY]

        private bool IsLinked(SyntaxTree tree)
            => _linked.GetOrAdd(tree, source
                => host.Options.AnalyzerConfigOptionsProvider.GetOptions(source).TryGetValue("build_metadata.Compile.Link", out string? link) && !string.IsNullOrEmpty(link));

        private bool IsAssemblyLocal(ISymbol symbol)
            => ContainingSymbols(symbol).TakeWhile(static container => container is not INamespaceSymbol).Any(container => container.DeclaredAccessibility is Accessibility.Private
                || (!_hasFriendAssembly && container.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal));

        private bool IsFoldable(ISymbol symbol)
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

        private bool IsForwarding(IPropertySymbol property, IOperation value, CancellationToken token) {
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

        // --- [VALUES]

        private (ExpressionSyntax Body, IOperation Value)? ReturnedValue(ISymbol member, CancellationToken token)
            => member.DeclaringSyntaxReferences is [var declaration] && host.Compilation.ContainsSyntaxTree(declaration.SyntaxTree)
                && ReturnedExpression(declaration.GetSyntax(token)) is { } body && DeclaredOperations.Expression(host.Model(body.SyntaxTree), body, token) is { } operation
                    ? (body, Iterate(operation, value => value.Parent is { Syntax: var syntax } parent && syntax == body
                        && parent is not (IReturnOperation or IBlockOperation or IExpressionStatementOperation or ISymbolInitializerOperation) ? parent : null).Last())
                    : null;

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

        // --- [FOLDS]

        private Diagnostic? Fold(
            DiagnosticDescriptor rule, ISymbol member, MemberRead read, Func<ISymbol, bool> isUnobserved, CancellationToken token, params ImmutableArray<object?> arguments)
            => ReturnedValue(member, token) is (var body, var value) && !IsLinked(body.SyntaxTree) && !IsLinked(read.Site.SyntaxTree)
            && !(member is IFieldSymbol && value.DescendantsAndSelf().All(static operation => operation is ILiteralOperation or IDefaultValueOperation
                or IFieldReferenceOperation { Field.IsConst: true } or IUnaryOperation { OperatorMethod: null } or IBinaryOperation { OperatorMethod: null }
                or IConversionOperation { OperatorMethod: null }))
            && !(member is IPropertySymbol property && IsForwarding(property, value, token)) && (member is not IMethodSymbol method || ForwardedMethod(method, value) is null)
            && read.FindOperation(host, token) is { SemanticModel: { } model } operation
            && (!member.IsStatic || IsSame(member.ContainingType, read.Reader.ContainingType) || member.ContainingType is { StaticConstructors.IsEmpty: true })
            && (operation is not IMethodReferenceOperation reference || KeepsDelegateIdentity(reference, isUnobserved(read.Reader)))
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
            && (instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                || (arguments.IsEmpty && instance is { Syntax: IdentifierNameSyntax } && Variable(instance) is not null
                    && (DereferencesOnce(value) || AlreadyDereferenced(read, instance))))
            && !IsWrite(read) && ExplicitParent(read) is not (IArgumentOperation { Parameter.RefKind: not RefKind.None } or IAddressOfOperation)
            && !IsCapturedAsSyntax(read, host) && !value.DescendantsAndSelf().Any(operation => operation is INameOfOperation
                || (operation is IArgumentOperation { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
                    && parameter.GetAttributes().Any(attribute => IsOneOf(attribute.AttributeClass, _callerInformation))))
            && !body.DescendantNodesAndSelf().OfType<BaseExpressionSyntax>().Any()
            && (IsOverflowChecked(read.Syntax) == IsOverflowChecked(body) || !value.DescendantsAndSelf().Any(static operation
                => operation is IBinaryOperation or IUnaryOperation or IConversionOperation or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
            && (!IsUnsafe(body) || IsUnsafe(read.Syntax))
            && (member is not IFieldSymbol { IsConst: false } || value.ConstantValue.HasValue || ((value.Type?.IsValueType is true || value is ITypeOfOperation) && ValueSemantics.IsTotal(value))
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
            && !ChangesOverload(read, value) && KeepsArguments(value, arguments)
                ? Edits.Fold(
                    member is IMethodSymbol { IsAsync: true } && ExplicitParent(read) is IAwaitOperation { Syntax: var wait } ? wait : read.Syntax, read, body, host, token)
                : [];

        private bool KeepsDelegateIdentity(IMethodReferenceOperation method, bool isUnobserved) {
            bool Invoked(IOperation value)
                => ExplicitParent(value) switch {
                    IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } receiver } => SkipConversions(receiver) == value,
                    IArgumentOperation { Parent: IInvocationOperation call }
                        => IsOneOf(call.TargetMethod, GetMethods(host.Type(typeof(Enumerable)), nameof(Enumerable.Select))),
                    _ => false,
                };
            return method.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                && !method.Method.IsGenericMethod && method.Parent is IDelegateCreationOperation creation && ExplicitParent(creation) switch {
                    IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                        => References(creation, local).All(Invoked),
                    IReturnOperation => isUnobserved,
                    _ => Invoked(creation),
                };
        }

        private static bool AlreadyDereferenced(IOperation read, IOperation receiver)
            => ExplicitParent(read) is IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
            && SkipConversions(right) == read && SkipConversions(left) is IInvocationOperation {
                TargetMethod: { IsStatic: false, IsExtensionMethod: false, ContainingType.IsExtension: false }, Arguments.IsEmpty: true, Instance: { } earlier,
            }
            && IsSameValue(earlier, receiver) && Variable(receiver) is { } variable && !References(read, variable).Any(IsMutated);

        private static bool DereferencesOnce(IOperation value)
            => !value.Descendants().OfType<IInstanceReferenceOperation>().Skip(1).Any()
            && Iterate(value, static operation => operation switch {
                IConversionOperation { OperatorMethod: null, Operand: var operand } => operand,
                IUnaryOperation { OperatorMethod: null, Operand: var operand } => operand,
                IBinaryOperation { OperatorMethod: null, LeftOperand: var first } => first,
                _ => null,
            }).Last() is IFieldReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } };

        private static bool KeepsArguments(IOperation value, ImmutableArray<IArgumentOperation> arguments)
            => arguments.IsEmpty || (value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                .ToLookup(static read => read.Parameter.OriginalDefinition, static IOperation (read) => read, SymbolEqualityComparer.Default) is var reads
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter.OriginalDefinition: { } parameter, Value: var supplied }
                && supplied is not IConversionOperation { IsImplicit: true }
                && KeepsValue([.. reads[parameter]], value, supplied) && (!reads[parameter].Any(IsAddressTaken) || IsUncapturedVariable(supplied))));

        private bool IsOverflowChecked(SyntaxNode node)
            => node.Ancestors().FirstOrDefault(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax) switch {
                { RawKind: (int)SyntaxKind.CheckedExpression or (int)SyntaxKind.CheckedStatement } => true,
                { } => false,
                _ => host.Compilation.Options.CheckOverflow,
            };

        // --- [SETS]

        private ImmutableArray<IOperation> SetElements(IOperation value)
            => SkipConversions(Iterate(value, operation => SkipConversions(operation)
                        is IInvocationOperation { Instance: null } call && IsOneOf(call.TargetMethod, _setFactories)
                    && call.Arguments.All(static argument => argument.Parameter?.Ordinal is 0 || IsNullConstant(argument.Value)) ? Argument(call, 0) : null).Last()) switch {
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
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Arguments.Length: 2 } contains }
                    when IsOneOf(contains.TargetMethod, _contains) && Argument(contains, 1) is { } argument => (contains, argument),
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

    private sealed record MemberRead(SyntaxReference Site, OperationKind Kind, ISymbol Reader, bool IsPinned) {
        internal IOperation? FindOperation(CompilationStart host, CancellationToken token)
            => Site.GetSyntax(token) is var node && host.Operation(node, token) is { } root
                ? root.DescendantsAndSelf(part => part.Syntax == node).FirstOrDefault(operation => operation.Kind == Kind && operation.Syntax == node)
                : null;
    }

    private sealed class MemberUses(ImmutableArray<(ISymbol Member, MemberRead? Read)> references) {
        private readonly ImmutableDictionary<ISymbol, ImmutableArray<MemberRead>> _reads = references.GroupBy(static reference => reference.Member, DeclarationComparer.s_shared)
            .ToImmutableDictionary(static group => group.Key, static group => group.Select(static reference => reference.Read).OfType<MemberRead>().ToImmutableArray(), DeclarationComparer.s_shared);

        internal IEnumerable<ISymbol> Members => _reads.Where(static entry => !entry.Value.Any(static read => read.IsPinned)).Select(static entry => entry.Key);
        internal IEnumerable<(ISymbol Member, MemberRead Read)> Singles => _reads.Where(static entry => entry.Value is [{ IsPinned: false }]).Select(static entry => (entry.Key, entry.Value[0]));

        internal ImmutableArray<MemberRead> this[ISymbol member] => _reads.GetValueOrDefault(member, []);

        internal bool IsUnreferenced(ISymbol member) => !_reads.ContainsKey(member);
        internal MemberRead? OnlyRead(ISymbol member) => this[member] is [var read] ? read : null;

        internal bool IsCyclic(ISymbol member)
            => TraverseBreadthFirst([member], reader => OnlyRead(reader) is { Reader: var caller } ? [caller] : [], DeclarationComparer.s_shared)
                .Any(reader => IsSame(OnlyRead(reader)?.Reader, member));
    }

    private sealed class MemberReferences<TEnd>(Func<ISymbol, bool> isCandidate, Func<MemberUses, TEnd, IEnumerable<Diagnostic>> find, params ImmutableArray<SymbolKind> declarations)
        : ScopeAnalyzer<(ISymbol Member, MemberRead? Read), TEnd> {
        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.MethodReference, OperationKind.NameOf];

        internal override ImmutableArray<SymbolKind> SymbolKinds => declarations;

        protected override IEnumerable<(ISymbol Member, MemberRead? Read)> Facts(ISymbol symbol, SymbolAnalysisContext analysis)
            => !analysis.IsGeneratedCode && symbol is IPropertySymbol { DeclaredAccessibility: not Accessibility.Private, SetMethod: null } && isCandidate(symbol) ? [(symbol, null)] : [];

        protected override IEnumerable<(ISymbol Member, MemberRead? Read)> Facts(IOperation operation, OperationAnalysisContext analysis)
            => operation is INameOfOperation { SemanticModel: { } model, Argument.Syntax: var name }
                ? ReferencedSymbols(model.GetSymbolInfo(name, analysis.CancellationToken)).Select(static symbol => AssociatedMember(OriginalDeclaration(symbol))).Where(isCandidate)
                    .Select((ISymbol, MemberRead?) (member) => (member, new(operation.Syntax.GetReference(), operation.Kind, AssociatedMember(EnclosingMember(analysis.ContainingSymbol)),
                        IsPinned: true)))
                : TargetSymbol(operation) is { } target && AssociatedMember(OriginalDeclaration(target)) is var member && isCandidate(member)
                    ? [(member, new(operation.Syntax.GetReference(), operation.Kind, AssociatedMember(EnclosingMember(analysis.ContainingSymbol)), analysis.IsGeneratedCode))]
                    : [];

        protected override IEnumerable<Diagnostic> Find(ImmutableArray<(ISymbol Member, MemberRead? Read)> facts, TEnd end) => find(new(facts), end);
    }

    internal override GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.Analyze;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        MemberFolding folding = new(host, host.Compilation.GetEntryPoint(token));
        return [
            new AnalyzerAction.NamedType(folding.Open),
            new AnalyzerAction.CompilationEnd(new MemberReferences<CompilationAnalysisContext>(folding.IsCandidate, folding.Find, SymbolKind.Property)),
        ];
    }

    private static string ReaderName(ISymbol reader) => reader is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } ? reader.ContainingType.Name : reader.Name;

    private static ImmutableArray<ISymbol> ReferencedSymbols(SymbolInfo info) => info.Symbol is { } symbol ? [symbol] : info.CandidateSymbols;

    private static IEnumerable<string> DeclaredNames(SyntaxNode node, SemanticModel model, CancellationToken token)
        => from identifier in node.DescendantTokens()
           where identifier.IsKind(SyntaxKind.IdentifierToken) && identifier.Parent is not SimpleNameSyntax
               && model.GetDeclaredSymbol(identifier.Parent!, token) is ILocalSymbol or IParameterSymbol or IRangeVariableSymbol or ITypeParameterSymbol or IMethodSymbol { MethodKind: MethodKind.LocalFunction }
           select identifier.ValueText;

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
            || (reads is [var read] && !IsDeferred(read, value) && ValueSemantics.IsTotal(argument) && ValueSemantics.IsTotal(value)));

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

    private static IMethodSymbol? ForwardedMethod(IMethodSymbol method, IOperation value)
        => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, ReturnsByRef: false, ReturnsByRefReadonly: false, ContainingType.StaticConstructors.IsEmpty: true }
            && SkipConversions(value) is IInvocationOperation {
                Instance: null, TargetMethod: { MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ContainingType.IsGenericType: false } target,
            } call
            && !IsSame(target.ContainingType, method.ContainingType) && method.Arity == target.Arity
            && method.HasSameResult(target) && method.HasParameters(target.Parameters)
            && method.GetReturnTypeAttributes().IsEmpty && target.GetReturnTypeAttributes().IsEmpty
            && target.TypeArguments.SequenceEqual<ITypeSymbol>(method.TypeParameters, SymbolEqualityComparer.Default)
            && call.Arguments.Length == method.Parameters.Length
            && call.Arguments.All(static argument => argument is {
                ArgumentKind: ArgumentKind.Explicit, Parameter: { RefKind: RefKind.None } parameter, Value: IParameterReferenceOperation source,
            }
                && parameter.Ordinal == source.Parameter.Ordinal && !source.Parameter.IsParams && !source.Parameter.HasExplicitDefaultValue
                && parameter.GetAttributes().IsEmpty)
            ? target
            : null;

    private static bool CanCall(IInvocationOperation invocation, IMethodSymbol target)
        => invocation.Syntax is InvocationExpressionSyntax call && invocation.SemanticModel is { } model
        && call.InvokedName is { } name
        && SyntaxFactory.ParseToken($"@{target.Name}") is var identifier
        && SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
            SyntaxFactory.ParseExpression(target.ContainingType.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat)),
            name is GenericNameSyntax generic ? generic.WithIdentifier(identifier) : SyntaxFactory.IdentifierName(identifier)) is var qualified
        && DeclaredOperations.RetargetedLabels(invocation, target).ToDictionary(static pair => pair.Label, static pair => pair.Target) is var labels
        && call.ArgumentList.ReplaceNodes(labels.Keys, (original, rewritten) => rewritten.WithIdentifier(SyntaxFactory.ParseToken($"@{labels[original].Name}"))) is var arguments
        && model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(qualified).WithArgumentList(arguments), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bound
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
        && reference.Method.HasSameResult(invoke) && reference.Method.HasParameters(invoke.Parameters)
        && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method,
            model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(method), SpeculativeBindingOption.BindAsExpression).Symbol);
}
