using System.Collections.Concurrent;
using System.Collections.Immutable;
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
    private static readonly ImmutableArray<OperationKind> s_kinds = [
        OperationKind.FieldReference, OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.MethodReference, OperationKind.NameOf,
    ];

    internal override GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.Analyze;

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        Folds folds = host.Table(held => new Folds(held, held.Compilation.GetEntryPoint(token)));
        ConcurrentDictionary<INamedTypeSymbol, ConcurrentQueue<(ISymbol Member, IOperation? Read, ISymbol Reader)>> sightings = new(SymbolEqualityComparer.Default);
        return [new AnalyzerAction.SymbolStart(scope => Scoped(scope, folds, sightings)), new AnalyzerAction.CompilationEnd(() => new Assembled(folds))];
    }

    // --- [TYPES]

    private static void Scoped(
        SymbolStartAnalysisContext scope, Folds folds, ConcurrentDictionary<INamedTypeSymbol, ConcurrentQueue<(ISymbol Member, IOperation? Read, ISymbol Reader)>> sightings) {
        INamedTypeSymbol type = (INamedTypeSymbol)scope.Symbol;
        IEnumerable<ISymbol> Private(INamedTypeSymbol owner) => owner.GetMembers().Where(member => member.DeclaredAccessibility is Accessibility.Private && folds.Eligible(member));
        ImmutableArray<ISymbol> owned = [.. Private(type)];
        ImmutableArray<ISymbol> candidates = [.. owned, .. ContainingSymbols(type.ContainingType).OfType<INamedTypeSymbol>().SelectMany(Private)];
        if (candidates.IsEmpty) return;

        scope.RegisterOperationAction(analysis => {
            foreach ((ISymbol member, IOperation? read) in Sighted(analysis.Operation, analysis.IsGeneratedCode, analysis.CancellationToken)
                .Where(row => IsOneOf(row.Member, candidates)))
                sightings.GetOrAdd(member.ContainingType, static _ => new()).Enqueue((member, read, AssociatedMember(EnclosingMember(analysis.ContainingSymbol))));
        }, s_kinds);
        if (owned.IsEmpty) return;

        scope.RegisterSymbolEndAction(end => {
            ILookup<ISymbol, (IOperation? Read, ISymbol Reader)> reads = (sightings.TryRemove(type, out ConcurrentQueue<(ISymbol Member, IOperation? Read, ISymbol Reader)>? seen)
                ? seen : new())
                .ToLookup(static row => row.Member, static row => (row.Read, row.Reader), DeclarationComparer.s_shared);
            ImmutableArray<(IOperation Read, ISymbol Reader)> Lone(ISymbol member) => reads[member].Take(2).ToImmutableArray() is [{ Read: { } read, Reader: var reader }] ? [(read, reader)] : [];
            foreach (Diagnostic found in (
                from member in owned
                from single in Lone(member)
                where !Cyclic(member, held => Lone(held) is [var next] ? next.Reader : null)
                select folds.Folded(Descriptors.SingleReader, member, single.Read, end.CancellationToken, member.Name, Title(single.Reader))).OfType<Diagnostic>())
                end.ReportDiagnostic(found);
        });
    }

    // --- [ASSEMBLIES]

    private sealed class Assembled(Folds folds) : CompilationAnalyzer {
        private readonly ConcurrentQueue<(ISymbol Member, Sighting Seen)> _seen = new();

        private readonly ConcurrentDictionary<ISymbol, bool> _held = new(SymbolEqualityComparer.Default);

        internal override ImmutableArray<OperationKind> Kinds => s_kinds;

        internal override void Analyze(IOperation found, OperationAnalysisContext analysis) {
            ISymbol holder = AssociatedMember(EnclosingMember(analysis.ContainingSymbol));
            if (!analysis.IsGeneratedCode) _held.TryAdd(holder, value: true);

            foreach ((ISymbol member, IOperation? read) in Sighted(found, analysis.IsGeneratedCode, analysis.CancellationToken)
                .Where(static row => IsInSource(row.Member) && row.Member is IFieldSymbol or IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary }))
                _seen.Enqueue((member, read is null ? new Sighting.Pin() : new Sighting.Read(read.Syntax.GetReference(), read.Kind, holder)));
        }

        internal override void End(CompilationAnalysisContext end) {
            CancellationToken token = end.CancellationToken;
            ILookup<ISymbol, Sighting> seen = _seen.ToLookup(static row => row.Member, static row => row.Seen, DeclarationComparer.s_shared);
            bool Pinned(ISymbol member)
                => member.DeclaringSyntaxReferences.Any(site => folds.Linked(site.SyntaxTree))
                || seen[member].Any(use => use is not Sighting.Read read || folds.Linked(read.Site.SyntaxTree));
            ImmutableArray<Sighting.Read> Reads(ISymbol member) => [.. seen[member].OfType<Sighting.Read>()];
            ImmutableArray<Sighting.Read> Lone(ISymbol member) => seen[member].Take(2).ToImmutableArray() is [Sighting.Read read] ? [read] : [];
            IEnumerable<IOperation> Rebind(Sighting.Read read)
                => read.Site.GetSyntax(token) is var node && folds.Host.Operation(node, token) is { } found
                    ? found.DescendantsAndSelf().Where(held => held.Kind == read.Kind && held.Syntax == node).Take(1)
                    : [];
            ConcurrentDictionary<ISymbol, ImmutableArray<IOperation>> values = new(DeclarationComparer.s_shared);
            ImmutableArray<IOperation> Values(ISymbol member)
                => values.GetOrAdd(member, held => held.DeclaringSyntaxReferences is [var declared] && Body(declared.GetSyntax(token)) is { } body
                    && Valued(body, folds.Host.Model(body.SyntaxTree), token) is { } value
                    ? [value]
                    : []);
            IEnumerable<ISymbol> Next(ISymbol held) => Values(held).Select(SkipConversions).OfType<IInvocationOperation>().Select(static call => (ISymbol)call.TargetMethod.OriginalDefinition);
            ImmutableArray<(IPropertyReferenceOperation Access, INamedTypeSymbol? Reader)> Uses(IPropertySymbol property)
                => [
                    .. from read in Reads(property)
                       where read.Kind is OperationKind.PropertyReference
                       from access in Rebind(read).OfType<IPropertyReferenceOperation>()
                       select (access, read.Reader.ContainingType),
                ];
            bool Readable(IPropertySymbol property, IOperation value)
                => value.DescendantsAndSelf().OfType<IMemberReferenceOperation>().ToImmutableArray() is var members
                && value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).ToImmutableArray() is var parameters
                && ((value is not IDelegateCreationOperation && property.DeclaredAccessibility is not Accessibility.Private && !IsExternallyVisible(property) && parameters.IsEmpty
                        && members.All(member => Public(member.Member, property.ContainingType)))
                    || (folds.Hidden(property) && Uses(property) is { IsEmpty: false } held
                        && held.All(use => use.Reader is { } reader && Visible(property, use.Access, reader, members, parameters, end.Compilation)
                            && (value is not IDelegateCreationOperation { Target: IMethodReferenceOperation method } || Invoked(use.Access, method)))));
            ImmutableArray<(IMethodSymbol Method, IMethodSymbol Target)> relays = [
                .. from method in _held.Keys.OfType<IMethodSymbol>()
                   where folds.Eligible(method) && !Pinned(method)
                   from value in Values(method)
                   from target in Relays(method, value)
                   let reads = Reads(method)
                   where !reads.IsEmpty && reads.All(read => Rebind(read).Any(site => site is IInvocationOperation call && !IsCapturedAsSyntax(call, folds.Host) && Rebound(call, target)))
                       && !TraverseBreadthFirst(Next(target), Next, DeclarationComparer.s_shared).Any(held => IsSame(held, method))
                   select (method, target),
            ];
            ImmutableArray<(IPropertySymbol Property, IOperation Returned)> forwards = [
                .. from property in _held.Keys.OfType<IPropertySymbol>()
                   where !Pinned(property)
                   from returned in Values(property)
                   where Forwarding(property, returned, folds.Cells, token) && Readable(property, returned)
                   select (property, returned),
            ];
            ISymbol? Reader(ISymbol member) => Lone(member) is [var read] ? read.Reader : null;
            IEnumerable<Diagnostic> folded = (
                from member in seen.Select(static bucket => bucket.Key)
                where member.DeclaredAccessibility is not Accessibility.Private && folds.Eligible(member) && !relays.Any(relay => IsSame(relay.Method, member))
                    && !Pinned(member)
                from read in Lone(member)
                where !relays.Any(relay => IsSame(relay.Method, read.Reader)) && !Cyclic(member, Reader)
                from site in Rebind(read)
                select folds.Folded(Descriptors.FoldedMember, member, site, token, DisplayName(member), $"{read.Reader.ContainingType?.Name}.{Title(read.Reader)}"))
                .OfType<Diagnostic>();
            foreach (Diagnostic found in relays.Select(static relay => Diagnostic.Create(Descriptors.ForwardingMethod, relay.Method.Locations[0], DisplayName(relay.Method),
                    DisplayName(relay.Target)))
                .Concat(forwards.Select(static forward => Diagnostic.Create(Descriptors.ForwardingProperty, forward.Property.Locations[0], forward.Property.Name,
                    forward.Returned.Syntax)))
                .Concat(folded))
                end.ReportDiagnostic(found);
        }
    }

    private abstract record Sighting {
        private Sighting() { }

        internal sealed record Read(SyntaxReference Site, OperationKind Kind, ISymbol Reader) : Sighting;

        internal sealed record Pin : Sighting;
    }

    // --- [SIGHTINGS]

    private static IEnumerable<(ISymbol Member, IOperation? Read)> Sighted(IOperation operation, bool generated, CancellationToken token)
        => (operation, TargetSymbol(operation)) switch {
            (INameOfOperation { SemanticModel: { } model } name, _) => Mentioned(model.GetSymbolInfo(name.Argument.Syntax, token))
                .Select(static symbol => (AssociatedMember(OriginalDeclaration(symbol)), (IOperation?)null)),
            (_, { } target) => [(AssociatedMember(OriginalDeclaration(target)), generated ? null : operation)],
            _ => [],
        };

    private static ImmutableArray<ISymbol> Mentioned(SymbolInfo info) => info.Symbol is { } found ? [found] : info.CandidateSymbols;

    private static bool Cyclic(ISymbol member, Func<ISymbol, ISymbol?> reader) {
        IEnumerable<ISymbol> Step(ISymbol held) => reader(held) is { } next ? [next] : [];
        return TraverseBreadthFirst(Step(member), Step, DeclarationComparer.s_shared).Any(held => IsSame(held, member));
    }

    private static string Title(ISymbol symbol)
        => symbol is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } constructor ? constructor.ContainingType.Name : AssociatedMember(symbol).Name;

    private static bool Plain(IParameterSymbol parameter) => parameter is { RefKind: RefKind.None, IsParams: false, HasExplicitDefaultValue: false } && parameter.GetAttributes().IsEmpty;

    private static bool Backed(IPropertySymbol property) => property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, property));

    // --- [BODIES]

    private static ExpressionSyntax? Body(SyntaxNode declaration)
        => declaration switch {
            VariableDeclaratorSyntax { Initializer.Value: var value } => value,
            MethodDeclarationSyntax { ExpressionBody.Expression: var value } => value,
            MethodDeclarationSyntax { Body: { } block } => Returned(block),
            PropertyDeclarationSyntax { ExpressionBody.Expression: var value } => value,
            IndexerDeclarationSyntax { ExpressionBody.Expression: var value } => value,
            BasePropertyDeclarationSyntax { AccessorList.Accessors: [{ RawKind: (int)SyntaxKind.GetAccessorDeclaration } getter] }
                => getter.ExpressionBody?.Expression ?? (getter.Body is { } block ? Returned(block) : null),
            _ => null,
        };

    private static ExpressionSyntax? Returned(BlockSyntax block)
        => block.Statements is [var sole]
            ? sole switch {
                ReturnStatementSyntax { Expression: { } value } => value,
                ExpressionStatementSyntax { Expression: var value } => value,
                _ => null,
            }
            : null;

    private static IOperation? Valued(ExpressionSyntax body, SemanticModel model, CancellationToken token)
        => model.GetOperation(body, token) is { } found
            ? Iterate(found, held => held.Parent is { Syntax: var syntax } parent && syntax == body
                && parent is not (IReturnOperation or IBlockOperation or IExpressionStatementOperation or ISymbolInitializerOperation) ? parent : null).Last()
            : null;

    private static SyntaxNode Removed(SyntaxNode declaration)
        => declaration is VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1, Parent: FieldDeclarationSyntax field } } ? field : declaration;

    private static SyntaxNode Site(ISymbol member, IOperation read) => member is IMethodSymbol { IsAsync: true } && ExplicitParent(read) is IAwaitOperation awaited ? awaited.Syntax : read.Syntax;

    private static (IOperation? Instance, ImmutableArray<IArgumentOperation> Arguments) Received(IOperation read)
        => read switch {
            IInvocationOperation call => (call.Instance, call.Arguments),
            IMemberReferenceOperation reference => (reference.Instance, []),
            _ => (null, []),
        };

    private static ITypeSymbol? Element(IOperation value)
        => SkipConversions(value).Type switch {
            IArrayTypeSymbol array => array.ElementType,
            INamedTypeSymbol { TypeArguments: [var element] } => element,
            _ => null,
        };

    // --- [EVALUATION]

    private static bool Constant(ISymbol member, IOperation value)
        => member is IFieldSymbol { IsConst: true } or IFieldSymbol { IsStatic: true, IsReadOnly: true }
        && value.DescendantsAndSelf().All(static held => held is ILiteralOperation or IDefaultValueOperation or IFieldReferenceOperation { Field.IsConst: true }
            or IUnaryOperation { OperatorMethod: null } or IBinaryOperation { OperatorMethod: null } or IConversionOperation { OperatorMethod: null });

    private static bool Inert(IOperation value)
        => !value.DescendantsAndSelf().Any(static held => held is IInvocationOperation or IObjectCreationOperation or ITypeParameterObjectCreationOperation
            or IAnonymousObjectCreationOperation
            or IArrayCreationOperation or ICollectionExpressionOperation or IAssignmentOperation or IIncrementOrDecrementOperation or IAwaitOperation or IAnonymousFunctionOperation
            or IDelegateCreationOperation or IThrowOperation or IDynamicInvocationOperation or IDynamicMemberReferenceOperation or IDynamicIndexerAccessOperation
            or IArrayElementReferenceOperation or IPropertyReferenceOperation or IEventReferenceOperation or IFieldReferenceOperation { ConstantValue.HasValue: false }
            or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsImplicit: false, IsTryCast: false }
            or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
            or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
            or IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder });

    private static bool Deferred(SyntaxNode node, SyntaxNode root)
        => node.AncestorsAndSelf().TakeWhile(held => held != root).Any(static held => held.Parent switch {
            ConditionalExpressionSyntax conditional => conditional.Condition != held,
            BinaryExpressionSyntax binary => binary.Right == held
                && binary.Kind() is SyntaxKind.LogicalAndExpression or SyntaxKind.LogicalOrExpression or SyntaxKind.CoalesceExpression,
            ConditionalAccessExpressionSyntax access => access.WhenNotNull == held,
            IfStatementSyntax branch => branch.Condition != held,
            CommonForEachStatementSyntax each => each.Expression != held,
            SwitchExpressionArmSyntax or AnonymousFunctionExpressionSyntax or QueryExpressionSyntax or ForStatementSyntax or WhileStatementSyntax or DoStatementSyntax
                or SwitchSectionSyntax or CatchClauseSyntax or LocalFunctionStatementSyntax => true,
            _ => false,
        });

    private static bool Mutated(IOperation value)
        => Iterate(value, static part => part.Type is { IsReferenceType: false } && part.Parent is IFieldReferenceOperation { Instance: var receiver } field
                && receiver == part ? field : null)
            .Any(static part => IsWrite(part) || (part.Type is { IsReferenceType: false } && part.Parent switch {
                IInvocationOperation { Instance: var receiver, TargetMethod.IsReadOnly: false } => receiver == part,
                IPropertyReferenceOperation { Instance: var receiver } property => receiver == part && (IsWrite(property) || property.Property.GetMethod is { IsReadOnly: false }),
                _ => false,
            }));

    private static bool Unchanged(ILookup<ISymbol?, IOperation> used, IOperation value, IOperation passed, ISymbol parameter)
        => !used[parameter].Any(Mutated) && (passed.ConstantValue.HasValue
            || (passed.Syntax is IdentifierNameSyntax && Variable(passed) is { } held and not IParameterSymbol { RefKind: not RefKind.None }
                && !References(passed, held).Any(Mutated))
            || (used[parameter].Take(2).ToImmutableArray() is [var use] && !Deferred(use.Syntax, value.Syntax) && Inert(passed) && Inert(value)));

    private static bool Addressed(IOperation use)
        => Iterate(use, static held => held.Parent is IFieldReferenceOperation { Instance: var receiver } field && receiver == held ? field : null)
            .Last().Parent is IAddressOfOperation;

    private static bool Fixed(IOperation passed)
        => Variable(passed) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and { } held
        && References(passed, held).All(reference => FirstAncestor<IOperation>(reference, static scope => scope is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => IsSame(function.Symbol, held.ContainingSymbol),
            ILocalFunctionOperation function => IsSame(function.Symbol, held.ContainingSymbol),
            _ => true,
        });

    private static bool Once(IOperation read)
        => !IsInside<IAnonymousFunctionOperation>(read) && FirstAncestor<ISymbolInitializerOperation>(read, static _ => true) switch {
            IFieldInitializerOperation initializer => initializer.InitializedFields.All(static field => field.IsStatic),
            IPropertyInitializerOperation initializer => initializer.InitializedProperties.All(static property => property.IsStatic),
            _ => false,
        };

    private static bool Rebinds(IOperation read, IOperation value)
        => value.DescendantsAndSelf().OfType<IAnonymousFunctionOperation>().Any() is var nested
        && (nested || read is IMethodReferenceOperation)
        && Iterate(read, static held => held.Parent).Where(held => held is IAnonymousFunctionOperation || (nested && held == read && held is IMethodReferenceOperation))
            .Select(static held => Iterate(held.Parent, static outer => outer is IDelegateCreationOperation or IConversionOperation ? outer.Parent : null).LastOrDefault())
            .OfType<IArgumentOperation>().Select(static argument => argument.Parent).OfType<IInvocationOperation>().Any(Overloaded);

    private static bool Overloaded(IInvocationOperation call)
        => call is { TargetMethod: var method, SemanticModel: { } model }
        && (method.IsGenericMethod || method.ContainingType is { IsExtension: true, IsGenericType: true })
        && model.LookupSymbols(call.Syntax.SpanStart, (method.IsExtensionMethod ? Receiver(call) : call.Instance) is { } receiver ? SkipConversions(receiver).Type : method.ContainingType,
            method.Name, includeReducedExtensionMethods: true).OfType<IMethodSymbol>().Skip(1).Any();

    private static bool Unsafe(SyntaxNode node)
        => node.AncestorsAndSelf().Any(static held => held is UnsafeStatementSyntax || (held is MemberDeclarationSyntax member && member.Modifiers.Any(SyntaxKind.UnsafeKeyword)));

    // --- [SCOPES]

    private static IEnumerable<string> Declared(SyntaxNode node)
        => node.DescendantNodesAndSelf().Select(static declared => declared switch {
            ParameterSyntax parameter => parameter.Identifier,
            VariableDeclaratorSyntax variable => variable.Identifier,
            SingleVariableDesignationSyntax designation => designation.Identifier,
            LocalFunctionStatementSyntax local => local.Identifier,
            ForEachStatementSyntax each => each.Identifier,
            CatchDeclarationSyntax caught => caught.Identifier,
            FromClauseSyntax range => range.Identifier,
            LetClauseSyntax range => range.Identifier,
            JoinClauseSyntax range => range.Identifier,
            JoinIntoClauseSyntax range => range.Identifier,
            QueryContinuationSyntax range => range.Identifier,
            TypeParameterSyntax parameter => parameter.Identifier,
            _ => default,
        }).Where(static token => !token.IsKind(SyntaxKind.None)).Select(static token => token.ValueText);

    private static IEnumerable<IdentifierNameSyntax> Referenced(SyntaxNode node) {
        ImmutableHashSet<string> own = [with(StringComparer.Ordinal), .. Declared(node)];
        return node.DescendantNodesAndSelf().OfType<IdentifierNameSyntax>().Where(used => !own.Contains(used.Identifier.ValueText)
            && used.Parent switch {
                MemberAccessExpressionSyntax access => access.Name != used,
                MemberBindingExpressionSyntax or NameColonSyntax or NameEqualsSyntax => false,
                _ => true,
            });
    }

    // --- [FORWARDS]

    private static ImmutableArray<IMethodSymbol> Relays(IMethodSymbol method, IOperation value)
        => method is { IsStatic: true, MethodKind: MethodKind.Ordinary, ReturnsByRef: false, ReturnsByRefReadonly: false, ContainingType.StaticConstructors.IsEmpty: true }
            && SkipConversions(value) is IInvocationOperation {
                Instance: null, TargetMethod: { MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ContainingType.IsGenericType: false } target,
            } call
            && !IsSame(target.ContainingType, method.ContainingType) && method.Arity == target.Arity
            && SymbolEqualityComparer.IncludeNullability.Equals(method.ReturnType, target.ReturnType) && method.ReturnNullableAnnotation == target.ReturnNullableAnnotation
            && method.GetReturnTypeAttributes().IsEmpty && target.GetReturnTypeAttributes().IsEmpty
            && method.TypeParameters.Zip(target.TypeArguments, static (parameter, supplied) => SymbolEqualityComparer.Default.Equals(parameter, supplied)).All(static same => same)
            && call.Arguments.Length == method.Parameters.Length
            && call.Arguments.All(static argument => argument is {
                ArgumentKind: ArgumentKind.Explicit, Parameter: { RefKind: RefKind.None } parameter, Value: IParameterReferenceOperation source,
            }
                && parameter.Ordinal == source.Parameter.Ordinal && !source.Parameter.IsParams && !source.Parameter.HasExplicitDefaultValue
                && parameter.GetAttributes().IsEmpty && parameter.NullableAnnotation == source.Parameter.NullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(parameter.Type, source.Parameter.Type))
            ? [target]
            : [];

    private static bool Rebound(IInvocationOperation invocation, IMethodSymbol target)
        => invocation.Syntax is InvocationExpressionSyntax call && invocation.SemanticModel is { } model
        && (call.Expression switch { MemberAccessExpressionSyntax access => access.Name, SimpleNameSyntax simple => simple, _ => null }) is { } name
        && SyntaxFactory.ParseToken($"@{target.Name}") is var identifier
        && SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
            SyntaxFactory.ParseExpression(target.ContainingType.ToDisplayString(SymbolDisplayFormat.FullyQualifiedFormat)),
            name is GenericNameSyntax generic ? generic.WithIdentifier(identifier) : SyntaxFactory.IdentifierName(identifier)) is var qualified
        && model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(qualified), SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bound
        && IsSame(bound, target)
        && SymbolEqualityComparer.IncludeNullability.Equals(bound.ContainingType, target.ContainingType)
        && bound.TypeArguments.Zip(invocation.TargetMethod.TypeArguments, static (actual, expected) => SymbolEqualityComparer.IncludeNullability.Equals(actual, expected))
            .All(static same => same);

    private static bool Forwarding(IPropertySymbol property, IOperation returned, ImmutableArray<ISymbol> cells, CancellationToken token) {
        bool Rooted(IOperation value)
            => Iterate(value, static held => held switch {
                IConditionalAccessInstanceOperation conditional
                    => FirstAncestor<IConditionalAccessOperation>(conditional, outer => outer.Operation.Syntax == conditional.Syntax)?.Operation,
                IMemberReferenceOperation { Instance: { } instance and not IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
                    => instance,
                _ => null,
            }).Last() switch {
                IMemberReferenceOperation { Instance: null } member
                    => member.Member.IsStatic && (!IsSame(member.Member.ContainingType, property.ContainingType) || !IsOneOf(member.Type, cells)),
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } member
                    => !IsOneOf(member.Type, cells),
                IParameterReferenceOperation parameter => parameter.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor } constructor
                    && IsSame(constructor.ContainingType, property.ContainingType) && !IsOneOf(parameter.Type, cells),
                _ => false,
            };
        bool Parameter(IOperation value, int ordinal)
            => value is IParameterReferenceOperation parameter && IsSame(AssociatedMember(parameter.Parameter.ContainingSymbol), property) && parameter.Parameter.Ordinal == ordinal;
        bool Indexed(ImmutableArray<IArgumentOperation> arguments)
            => arguments.Length == property.Parameters.Length
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter } && Parameter(argument.Value, parameter.Ordinal));
        return property is {
            SetMethod: null, IsVirtual: false, IsAbstract: false, IsOverride: false, IsExtern: false, IsPartialDefinition: false, PartialDefinitionPart: null,
            ReturnsByRef: false, ReturnsByRefReadonly: false,
        }
            && property.GetAttributes().IsEmpty && property.GetMethod is { } getter && getter.GetAttributes().IsEmpty && getter.GetReturnTypeAttributes().IsEmpty
            && !property.DeclaringSyntaxReferences.Any(declared => declared.GetSyntax(token) is BasePropertyDeclarationSyntax syntax && syntax.Modifiers.Any(SyntaxKind.NewKeyword))
            && !ImplementsInterfaceMember(property)
            && Iterate(returned is IDelegateCreationOperation { IsImplicit: true } creation ? creation.Target : returned,
                    static held => (held as IConditionalAccessOperation)?.WhenNotNull)
                .ToImmutableArray() is var chain && chain.OfType<IConditionalAccessOperation>().All(access => Rooted(access.Operation))
            && chain.Last() switch {
                IPropertyReferenceOperation { Instance: { } instance, Property.IsIndexer: true } indexer => Rooted(instance) && Indexed(indexer.Arguments),
                IArrayElementReferenceOperation element => Rooted(element.ArrayReference) && element.Indices.Length == property.Parameters.Length
                    && element.Indices.Select(Parameter).All(static same => same),
                IMemberReferenceOperation member when member is IFieldReferenceOperation or IPropertyReferenceOperation or IMethodReferenceOperation
                    => member.Instance is { } instance
                    ? Rooted(instance)
                    : member.Member.IsStatic && !IsSame(member.Member.ContainingType, property.ContainingType),
                _ => false,
            };
    }

    private static bool Public(ISymbol symbol, INamedTypeSymbol owner)
        => symbol switch {
            _ when symbol is ITypeParameterSymbol or IDynamicTypeSymbol || SymbolEqualityComparer.Default.Equals(symbol, owner) => true,
            IArrayTypeSymbol array => Public(array.ElementType, owner),
            IErrorTypeSymbol or { DeclaredAccessibility: not Accessibility.Public } or IPropertySymbol { GetMethod: null } => false,
            { ContainingType: { } containing } when !Public(containing, owner) => false,
            INamedTypeSymbol type => type.TypeArguments.All(argument => Public(argument, owner)),
            IMethodSymbol method => method.TypeArguments.All(argument => Public(argument, owner)),
            IPropertySymbol { GetMethod: { } getter } => Public(getter, owner),
            _ => true,
        };

    private static bool Binds(IPropertyReferenceOperation access, ISymbol symbol, SyntaxNode syntax)
        => syntax is ExpressionSyntax expression && access.SemanticModel is { } model
        && model.GetSpeculativeSymbolInfo(access.Syntax.SpanStart, expression, SpeculativeBindingOption.BindAsExpression) is var binding
        && (SymbolEqualityComparer.Default.Equals(binding.Symbol, symbol)
            || (symbol is IMethodSymbol && binding.CandidateReason is CandidateReason.MemberGroup && binding.CandidateSymbols.Contains(symbol, SymbolEqualityComparer.Default)));

    private static bool Visible(
        IPropertySymbol property, IPropertyReferenceOperation access, INamedTypeSymbol reader, ImmutableArray<IMemberReferenceOperation> members,
        ImmutableArray<IParameterReferenceOperation> parameters, Compilation compilation)
        => (SymbolEqualityComparer.Default.Equals(reader, property.ContainingType)
            && access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) is var own
        && parameters.All(parameter => own && Binds(access, parameter.Parameter, parameter.Syntax))
        && members.All(member => compilation.IsSymbolAccessibleWithin(member.Member, reader, member.Instance?.Type)
            && (member is not IPropertyReferenceOperation getter
                || (getter.Property.GetMethod is { } method && compilation.IsSymbolAccessibleWithin(method, reader, getter.Instance?.Type)))
            && (!own || member.Instance is not (null or IInstanceReferenceOperation) || Binds(access, member.Member, member.Syntax)));

    private static bool Invoked(IPropertyReferenceOperation access, IMethodReferenceOperation reference)
        => access.Instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
        && ExplicitParent(access) is IInvocationOperation {
            TargetMethod: { MethodKind: MethodKind.DelegateInvoke } invoke, Syntax: InvocationExpressionSyntax call, SemanticModel: { } model,
        }
        && reference.Syntax is ExpressionSyntax method
        && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method.ReturnType, invoke.ReturnType)
        && reference.Method.Parameters.Length == invoke.Parameters.Length
        && reference.Method.Parameters.Zip(invoke.Parameters, static (target, source) => target.RefKind == source.RefKind
                && SymbolEqualityComparer.IncludeNullability.Equals(target.Type, source.Type))
            .All(static same => same)
        && SymbolEqualityComparer.IncludeNullability.Equals(reference.Method,
            model.GetSpeculativeSymbolInfo(call.SpanStart, call.WithExpression(method), SpeculativeBindingOption.BindAsExpression).Symbol);

    // --- [TABLES]

    private sealed record Folds(CompilationStart Host, IMethodSymbol? Entry) {
        internal ImmutableArray<ISymbol> Cells { get; } = [
            .. Host.Members(
                "T:System.Lazy`1", "T:System.Threading.ThreadLocal`1", "T:System.Threading.AsyncLocal`1", "T:System.Runtime.CompilerServices.StrongBox`1",
                "T:System.Threading.Channels.Channel`1", "T:System.Threading.Channels.Channel`2"),
            .. Host.Table(static held => new LanguageExtSymbols(held)).Atoms,
        ];

        internal ImmutableArray<ISymbol> Sets { get; } = Host.Members(
            "T:System.Collections.Generic.HashSet`1", "T:System.Collections.Frozen.FrozenSet`1", "T:System.Collections.Immutable.ImmutableHashSet`1");

        internal ImmutableArray<ISymbol> Contains { get; } = Host.Members(
            "O:System.Collections.Generic.HashSet`1.Contains", "O:System.Collections.Frozen.FrozenSet`1.Contains", "O:System.Collections.Immutable.ImmutableHashSet`1.Contains",
            "O:System.Collections.Generic.ICollection`1.Contains", "O:System.Collections.Generic.IReadOnlySet`1.Contains",
            "M:System.Linq.Enumerable.Contains``1(System.Collections.Generic.IEnumerable{``0},``0)",
            "M:System.MemoryExtensions.Contains``1(System.Span{``0},``0)", "M:System.MemoryExtensions.Contains``1(System.ReadOnlySpan{``0},``0)");

        internal ImmutableArray<ISymbol> Factories { get; } = Host.Members(
            "O:System.Collections.Frozen.FrozenSet.ToFrozenSet", "O:System.Collections.Immutable.ImmutableHashSet.ToImmutableHashSet",
            "O:System.Linq.Enumerable.ToHashSet", "O:System.Linq.Enumerable.ToArray");

        internal INamedTypeSymbol? Captioned { get; } = Host.Type(id: "T:System.Runtime.CompilerServices.CallerArgumentExpressionAttribute");

        internal ImmutableArray<ISymbol> Callers { get; } = Host.Members(
            "T:System.Runtime.CompilerServices.CallerMemberNameAttribute", "T:System.Runtime.CompilerServices.CallerLineNumberAttribute",
            "T:System.Runtime.CompilerServices.CallerFilePathAttribute");

        internal bool Closed { get; } = !HasFriendAssembly(Host);

        // --- [ELIGIBILITY]

        internal bool Hidden(ISymbol symbol)
            => ContainingSymbols(symbol).TakeWhile(static held => held is not INamespaceSymbol).Any(held => held.DeclaredAccessibility is Accessibility.Private
                || (Closed && held.DeclaredAccessibility is Accessibility.Internal or Accessibility.ProtectedAndInternal));

        internal bool Eligible(ISymbol symbol)
            => symbol is {
                IsImplicitlyDeclared: false, IsExtern: false, IsVirtual: false, IsAbstract: false, IsOverride: false,
                ContainingType: { IsExtension: false, IsAnonymousType: false, TypeKind: not TypeKind.Enum } owner,
            }
            && (symbol.IsStatic || !owner.IsValueType) && symbol.GetAttributes().IsEmpty && Hidden(symbol) && symbol switch {
                IFieldSymbol field => field.IsConst || field is { IsStatic: true, IsReadOnly: true },
                IPropertySymbol property => property is {
                    IsIndexer: false, SetMethod: null, ReturnsByRef: false, ReturnsByRefReadonly: false, IsPartialDefinition: false, PartialDefinitionPart: null,
                    ExplicitInterfaceImplementations.IsEmpty: true,
                } && !Backed(property),
                IMethodSymbol method => method is {
                    MethodKind: MethodKind.Ordinary, IsExtensionMethod: false, ReturnsByRef: false, ReturnsByRefReadonly: false,
                    IsPartialDefinition: false, PartialDefinitionPart: null,
                } && method.GetReturnTypeAttributes().IsEmpty && method.Parameters.All(Plain) && !IsSame(method, Entry),
                _ => false,
            } && !ImplementsInterfaceMember(symbol);

        internal bool Linked(SyntaxTree tree)
            => Host.Options.AnalyzerConfigOptionsProvider.GetOptions(tree).TryGetValue(key: "build_metadata.Compile.Link", out string? link) && !string.IsNullOrEmpty(link);

        // --- [FOLDS]

        internal Diagnostic? Folded(DiagnosticDescriptor rule, ISymbol member, IOperation read, CancellationToken token, params ImmutableArray<object?> arguments)
            => read.SemanticModel is { } model && member.DeclaringSyntaxReferences is [var declared]
            && !Linked(declared.SyntaxTree) && !Linked(read.Syntax.SyntaxTree) && declared.GetSyntax(token) is var declaration && Body(declaration) is { } body
            && Host.Model(body.SyntaxTree) is var source
            && Valued(body, source, token) is { } value && !Constant(member, value) && !Forwards(member, value, token)
            && Edited(member, declaration, body, value, read, source, token) is { IsEmpty: false } edits
                ? rule.Fitted(member.Locations[0], model, edits, token, arguments)
                : null;

        private bool Forwards(ISymbol member, IOperation value, CancellationToken token)
            => member switch {
                IPropertySymbol property => Forwarding(property, value, Cells, token),
                IMethodSymbol method => !Relays(method, value).IsEmpty,
                _ => false,
            };

        private ImmutableArray<Edit> Edited(
            ISymbol member, SyntaxNode declaration, ExpressionSyntax body, IOperation value, IOperation read, SemanticModel source, CancellationToken token)
            => member is IFieldSymbol { IsConst: false } && (SkipConversions(value).Type is IArrayTypeSymbol || IsOneOf(SkipConversions(value).Type, Sets))
                && Elements(value) is { IsEmpty: false } elements && elements.All(static element => element.ConstantValue.HasValue)
                ? Contained(read, value) is ( { } target, { } tested, var negated) && !IsCapturedAsSyntax(read, Host)
                    ? [
                        negated
                            ? Edits.Replace(target, $"{tested} is not {elements.Select(SkipConversions): and not}")
                            : Edits.Replace(target, $"{tested} is {elements.Select(SkipConversions): or}"),
                        Edits.Remove(Removed(declaration), token),
                    ]
                    : []
                : Admitted(member, value, read, body)
                    ? [.. Edits.Fold(Site(member, read), read, body, source, token), Edits.Remove(Removed(declaration), token)]
                    : [];

        private bool Admitted(ISymbol member, IOperation value, IOperation read, ExpressionSyntax body)
            => Received(read) is var (instance, arguments)
            && (instance is null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }
                || (read is not IMethodReferenceOperation && instance.Syntax is IdentifierNameSyntax && Variable(instance) is not null))
            && !IsWrite(read) && ExplicitParent(read) is not (IArgumentOperation { Parameter.RefKind: not RefKind.None } or IAddressOfOperation)
            && !IsCapturedAsSyntax(read, Host) && !UsesCallerInfo(value)
            && !value.DescendantsAndSelf().OfType<INameOfOperation>().Any() && !body.DescendantNodesAndSelf().OfType<BaseExpressionSyntax>().Any()
            && (Checked(read.Syntax) == Checked(body) || !value.DescendantsAndSelf().Any(static part =>
                part is IBinaryOperation or IUnaryOperation or IConversionOperation or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
            && (!Unsafe(body) || Unsafe(read.Syntax))
            && (member is not IFieldSymbol { IsConst: false } || Once(read) || value.ConstantValue.HasValue || Inert(value))
            && (member is not IMethodSymbol { IsAsync: true } || (ExplicitParent(read) is IAwaitOperation && SkipConversions(value) is IAwaitOperation))
            && read.Syntax.FirstAncestorOrSelf<MemberDeclarationSyntax>() is { } site
            && ImmutableHashSet.CreateRange(StringComparer.Ordinal, Declared(site).Append(element: "value")
                .Concat(arguments.SelectMany(static argument => Referenced(argument.Syntax)).Select(static name => name.Identifier.ValueText))) is var taken
            && !Declared(body).Any(taken.Contains)
            && !Rebinds(read, value)
            && Passed(value, arguments);

        private bool Passed(IOperation value, ImmutableArray<IArgumentOperation> arguments)
            => value.DescendantsAndSelf().Where(static held => held is IParameterReferenceOperation
                    or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance })
                .ToLookup(static held => Variable(held)?.OriginalDefinition, SymbolEqualityComparer.Default) is var used
            && (arguments.All(static argument => argument.Value.Syntax is IdentifierNameSyntax name
                    && string.Equals(name.Identifier.ValueText, argument.Parameter?.Name, StringComparison.Ordinal))
                || !Captures(value))
            && arguments.All(argument => argument is { ArgumentKind: ArgumentKind.Explicit, Parameter: { } parameter, Value: var passed }
                && passed is not IConversionOperation { IsImplicit: true }
                && Unchanged(used, value, passed, parameter.OriginalDefinition) && (!used[parameter.OriginalDefinition].Any(Addressed) || Fixed(passed)));

        private bool Captures(IOperation value)
            => (from call in value.DescendantsAndSelf().OfType<IInvocationOperation>()
                from supplied in call.Arguments
                where supplied.ArgumentKind is ArgumentKind.DefaultValue
                from mark in supplied.Parameter?.GetAttributes() ?? []
                where IsSame(mark.AttributeClass, Captioned) && mark.ConstructorArguments.Length is 1
                from shown in call.Arguments
                where string.Equals(shown.Parameter?.Name, mark.ConstructorArguments[0].Value as string, StringComparison.Ordinal)
                from held in shown.Value.DescendantsAndSelf()
                where held is IInstanceReferenceOperation { IsImplicit: true }
                    or IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: not (MethodKind.AnonymousFunction or MethodKind.LocalFunction) } }
                select held).Any();

        private bool UsesCallerInfo(IOperation value)
            => value.DescendantsAndSelf().OfType<IArgumentOperation>().Any(argument => argument is { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
                && parameter.GetAttributes().Any(mark => IsOneOf(mark.AttributeClass, Callers)));

        private bool Checked(SyntaxNode node)
            => node.Ancestors().FirstOrDefault(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax) switch {
                { RawKind: (int)SyntaxKind.CheckedExpression or (int)SyntaxKind.CheckedStatement } => true,
                { } => false,
                _ => Host.Compilation.Options.CheckOverflow,
            };

        // --- [SETS]

        private ImmutableArray<IOperation> Elements(IOperation value)
            => SkipConversions(Iterate(value, held => SkipConversions(held) is IInvocationOperation { Instance: null, Arguments: { IsEmpty: false } arguments, TargetMethod: var method }
                && IsOneOf(method, Factories)
                && arguments[0].Value is { Syntax.Parent: MemberAccessExpressionSyntax } origin
                && arguments.Skip(1).All(static argument => IsNullConstant(argument.Value)) ? origin : null).Last()) switch {
                    ICollectionExpressionOperation { Syntax: CollectionExpressionSyntax written } collection
                        when written.Elements.All(static element => element is ExpressionElementSyntax)
                        => collection.Elements,
                    IArrayCreationOperation { Initializer: { } initializer } => initializer.ElementValues,
                    IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: { } initializer }
                        when initializer.Initializers.All(static added => added is IInvocationOperation { Arguments.Length: 1 })
                        => [.. initializer.Initializers.OfType<IInvocationOperation>().Select(static added => added.Arguments[0].Value)],
                    _ => [],
                };

        private (SyntaxNode Target, IOperation Tested, bool Negated)? Contained(IOperation read, IOperation value)
            => (ExplicitParent(read) switch {
                IInvocationOperation { Instance: not null, Arguments: [var tested] } call when IsOneOf(call.TargetMethod, Contains) => (call, tested.Value),
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation { Arguments: [_, var tested] } call } when IsOneOf(call.TargetMethod, Contains)
                    => (call, tested.Value),
                _ => default((IInvocationOperation Call, IOperation Tested)?),
            }) is ( { } found, { } argument) && SymbolEqualityComparer.Default.Equals(SkipConversions(argument).Type, Element(value))
                ? ExplicitParent(found) is IUnaryOperation { OperatorKind: UnaryOperatorKind.Not } negation ? (negation.Syntax, argument, true) : (found.Syntax, argument, false)
                : null;
    }
}
