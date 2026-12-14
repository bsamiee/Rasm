using System.Collections.Immutable;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text.RegularExpressions;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ResultLiftRule() : RuleSource(Descriptors.s_resultLift) {
    private readonly record struct Lift(IOperation Operation, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<(INamedTypeSymbol? Owner, ImmutableArray<(string Name, int Arity)> Factories)> rows = [
            (LanguageExtTypes.Module(package.Fin), [("Succ", 1), ("Fail", 1)]),
            (LanguageExtTypes.Module(package.Either), [("Right", 2), ("Left", 2)]),
            (LanguageExtTypes.Module(package.Validation), [("Success", 2), ("Fail", 2)]),
            (LanguageExtTypes.Module(package.Try), [("Fail", 1)]),
            (package.Prelude, [("Right", 1), ("Left", 1), ("Pure", 1), ("Fail", 1), ("Success", 2), ("Fail", 2)]),
        ];
        ImmutableArray<IMethodSymbol> factories = [
            .. from row in rows
               let owner = row.Owner
               from factory in row.Factories
               from method in Members(owner, factory.Name)
               where method is { IsStatic: true, Parameters: [{ Type: var lifted }] } && method.Arity == factory.Arity
                   && (lifted is ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } || Same(lifted, package.Error))
               select method,
        ];
        ImmutableArray<INamedTypeSymbol> targets = [.. new[] { package.Fin, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        ImmutableArray<INamedTypeSymbol> cases = [.. targets.SelectMany(static target => target.GetTypeMembers().Where(nested => Derives(nested, target)))];
        Lift? Candidate(IOperation operation)
            => operation switch {
                IInvocationOperation { Arguments: [{ Parameter: var argument, Syntax: ArgumentSyntax supplied }] } call
                    when Among(call.TargetMethod, factories) => (argument, supplied.Expression),
                IObjectCreationOperation { Arguments: [{ Parameter: var argument, Syntax: ArgumentSyntax supplied }], Initializer: null, Constructor: { } made }
                    when Among(made.ContainingType, cases) => (argument, supplied.Expression),
                IConversionOperation { IsImplicit: false, Syntax: CastExpressionSyntax cast, OperatorMethod.Parameters: [var operand], Parent: IConditionalOperation or ISwitchExpressionArmOperation }
                    => (operand, cast.Expression),
                _ => default,
            } is ( { } parameter, { } value)
                && (operation.Parent is IConversionOperation { IsImplicit: true } converted ? converted.Type : operation.Type) is INamedTypeSymbol target
                && Among(target, targets)
                && operation.SemanticModel?.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: [{ Type: var convertedFrom }] } conversion }
                && SymbolEqualityComparer.Default.Equals(convertedFrom, parameter.Type)
                && !Inferred(operation)
                && !Quoted(operation)
                && Scope(operation.Syntax) is { } scope
                ? new Lift(operation, target, conversion, value, scope)
                : null;
        return targets.IsEmpty ? [] : [new BlockRule(block =>
                from scope in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                    .Where(static operation => operation.Kind is OperationKind.Invocation or OperationKind.ObjectCreation or OperationKind.Conversion)
                    .Select(Candidate).OfType<Lift>()
                    .GroupBy(static candidate => candidate.Scope)
                let lifts = scope.OrderByDescending(static lift => lift.Operation.Syntax.SpanStart).ThenBy(static lift => lift.Operation.Syntax.Span.Length).ToImmutableArray()
                let calls = Calls(lifts[0].Operation.SemanticModel?.GetOperation(scope.Key, block.CancellationToken))
                from lift in Removable(scope.Key, calls, lifts, block.CancellationToken) ?? (lifts is [_] ? [] : lifts.Aggregate(ImmutableArray<Lift>.Empty,
                    (held, next) => Removable(scope.Key, calls, held.Add(next), block.CancellationToken) ?? held))
                let site = lift.Operation.Syntax.GetLocation()
                select Edit.Report(Descriptors.s_resultLift, site, $"{lift.Value}", lift.Operation.Syntax, lift.Value, lift.Target.ToDisplayString(s_shown)))];
    }

    // --- [LIFTS]

    private static bool Inferred(IOperation lift)
        => Consumer(lift) switch {
            IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation function } } when Sole(function.Body) == lift =>
                Consumer(function) is IDelegateCreationOperation creation ? Consumer(creation) : null,
            var consumer => consumer,
        } switch {
            IVariableInitializerOperation { Parent.Syntax: VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Type.IsVar: true } } } => true,
            IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { IsGenericMethod: true } method } call, Parameter: { } parameter }
                when call.Syntax is InvocationExpressionSyntax { Expression: not (GenericNameSyntax or MemberAccessExpressionSyntax { Name: GenericNameSyntax }) }
                && (method.ReducedFrom ?? method).OriginalDefinition is { } definition
                && definition.Parameters[parameter.Ordinal + (method.ReducedFrom is null ? 0 : 1)] is var held =>
                definition.TypeParameters.Any(type => Mentions(held.Type, type) && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Mentions(other.Type, type))),
            _ => false,
        };

    private static SyntaxNode? Scope(SyntaxNode node)
        => Chain(node, static held => held.Ancestors().FirstOrDefault(static above => above is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax) as AnonymousFunctionExpressionSyntax)
            .Last().Ancestors().FirstOrDefault(static held => held is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
                ? scope
                : null;

    private static ImmutableArray<Lift>? Removable(SyntaxNode scope, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, ImmutableArray<Lift> removed, CancellationToken token)
        => removed is [{ Operation.SemanticModel: { } model }, ..]
        && scope.TrackNodes(removed.SelectMany(static lift => new[] { lift.Operation.Syntax, lift.Value })) is var tracked
        && removed.ToImmutableDictionary(static lift => lift.Operation.Syntax, static lift => (Lift: lift, Mark: new SyntaxAnnotation())) is var marked
        && marked.ToImmutableDictionary(pair => tracked.GetCurrentNode(pair.Key)!, static pair => pair.Value) is var sites
        && new SyntaxAnnotation() is var outer
        && tracked.ReplaceNodes(sites.Keys, (site, rewritten) =>
                rewritten.GetCurrentNode(sites[site].Lift.Value) is { } kept
                    ? rewritten.CopyAnnotationsTo(SyntaxFactory.ParenthesizedExpression(kept.WithoutTrivia()).WithTriviaFrom(rewritten))
                        .WithAdditionalAnnotations(sites[site].Mark)
                    : rewritten)
            .WithAdditionalAnnotations(outer) switch {
                StatementSyntax statement when model.TryGetSpeculativeSemanticModel(scope.SpanStart, statement, out SemanticModel? bound) => bound,
                ArrowExpressionClauseSyntax arrow when model.TryGetSpeculativeSemanticModel(scope.SpanStart, arrow, out SemanticModel? bound) => bound,
                EqualsValueClauseSyntax initializer when model.TryGetSpeculativeSemanticModel(scope.SpanStart, initializer, out SemanticModel? bound) => bound,
                _ => null,
            } is { } speculative
        && speculative.SyntaxTree.GetRoot(token).GetAnnotatedNodes(outer).First() is var rebound
        && marked.Values.Select(mark => (mark.Lift, Site: rebound.GetAnnotatedNodes(mark.Mark).OfType<ExpressionSyntax>().FirstOrDefault()))
            .All(site => site.Site is not null
                && speculative.GetConversion(site.Site, token) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: var conversion }
                && SymbolEqualityComparer.Default.Equals(conversion, site.Lift.Conversion)
                && SymbolEqualityComparer.Default.Equals(speculative.GetTypeInfo(site.Site, token).ConvertedType, site.Lift.Target))
        && calls.Where(call => !marked.ContainsKey(call.Site)).Select(static call => call.Symbol).SequenceEqual(
            Calls(speculative.GetOperation(rebound, token)).Select(static call => call.Symbol), SymbolEqualityComparer.Default)
            ? removed
            : null;

    private static ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> Calls(IOperation? scope)
        => scope is null ? [] : [.. scope.DescendantsAndSelf().SelectMany<IOperation, (SyntaxNode Site, ISymbol? Symbol)>(static operation => operation switch {
            IInvocationOperation { Syntax: InvocationExpressionSyntax site } call => [(site, call.TargetMethod)],
            IObjectCreationOperation { Syntax: BaseObjectCreationExpressionSyntax site } made => [(site, made.Constructor)],
            _ => [],
        })];
}

public sealed class ErrorTypeTestRule() : RuleSource(Descriptors.s_errorTypeTest) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<ISymbol> leaves = [
            .. package.Error?.GetMembers("Head").OfType<IPropertySymbol>() ?? [],
            .. Members(package.Error, "AsIterable", "FoldM", "ForAllM"),
            .. package.ManyErrors?.GetMembers("Errors").OfType<IPropertySymbol>() ?? [],
        ];
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<IMethodSymbol> filters = [
            .. Members(types.Resolved(typeof(Enumerable)), nameof(Enumerable.Where)),
            .. Members(types.GetOrCreateTypeByMetadataName("LanguageExt.Iterable`1"), "Filter", "Where"),
        ];
        ISymbol? runtime = compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        bool Typed(IOperation value) => Same(value.Type, package.Error);
        bool Many(ITypeSymbol? type) => Bases(type).Any(held => Same(held, package.ManyErrors));
        bool Case(ITypeSymbol? type) => !Many(type) && Bases(type).Skip(1).Any(held => Same(held, package.Error));
        bool Accumulated(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Any(nested => Same(nested.InputType, package.Error) && Many(nested.NarrowedType));
        bool CoversAggregate(IOperation? pattern) => pattern switch {
            ITypePatternOperation or IDeclarationPatternOperation => Accumulated(pattern),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => CoversAggregate(either.LeftPattern) || CoversAggregate(either.RightPattern),
            _ => false,
        };
        ITypeSymbol? Narrowed(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Where(nested => Same(nested.InputType, package.Error)).Select(static nested => nested.NarrowedType).FirstOrDefault(Case);
        bool Visits(ISymbol member) => Overridden(member).Any(held => Among(held, leaves));
        bool Iterated(IOperation? source)
            => source is not null && Stripped(source) switch {
                IInvocationOperation call => Visits(call.TargetMethod) || (Among(call.TargetMethod, filters) && Iterated(Receiver(call))),
                IPropertyReferenceOperation reference => Visits(reference.Property),
                _ => false,
            };
        bool Leaf(IOperation tested)
            => Stripped(tested) switch {
                IPropertyReferenceOperation reference => Visits(reference.Property),
                IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback } reference =>
                    Ancestor<IAnonymousFunctionOperation>(reference, held => Same(held.Symbol, callback)) is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } }
                    && (Visits(call.TargetMethod) || Iterated(Receiver(call))),
                ILocalReferenceOperation reference => Ancestor<IForEachLoopOperation>(reference, loop => loop.Locals.Any(local => Same(local, reference.Local))) is { } loop && Iterated(loop.Collection),
                _ => false,
            };
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation)
            => operation switch {
                IIsTypeOperation test when Typed(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IIsPatternOperation test when Typed(test.Value) && Narrowed(test.Pattern) is { } type && !Accumulated(test.Pattern) => [(test, test.Value, type)],
                IConversionOperation { IsImplicit: false } cast when Typed(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when Typed(instance) && Same(call.TargetMethod, runtime) => [(call, instance, null)],
                _ when Dispatch(operation) is ( { } subject, var arms) && Typed(subject) =>
                    arms.TakeWhile(arm => !CoversAggregate(arm.Test) || arm.Guard is not (null or { ConstantValue.Value: true }))
                        .Select(static arm => arm.Test).OfType<IPatternOperation>()
                        .Select(pattern => (Site: (IOperation)pattern, Tested: subject, Type: Narrowed(pattern))).Where(static test => test.Type is not null),
                _ => [],
            };
        return leaves.IsEmpty ? [] : [new Rule.Operations<IOperation>(
            [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.SwitchExpression, OperationKind.Switch],
            (operation, _) => Tests(operation).Where(test => !Leaf(test.Tested)).Select(static test =>
                Edit.Report(Descriptors.s_errorTypeTest, test.Site.Syntax.GetLocation(),
                    test.Site is IIsTypeOperation { IsNegated: false } or IIsPatternOperation { Pattern: ITypePatternOperation or IDeclarationPatternOperation { DeclaredSymbol: null } }
                        ? Edit.Bound(test.Site, $"{test.Tested}.IsType<{test.Type}>()") : [], test.Site.Syntax, test.Tested.Syntax, test.Type?.ToDisplayString(s_shown) ?? "E")))];
    }
}

public sealed class ValidationRoundTripRule() : RuleSource(Descriptors.s_validationRoundTrip) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<IMethodSymbol> applies = Members(package.ApplicativeExtensions, "Apply");
        ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
        IOperation? Source(IOperation operation, INamedTypeSymbol? from, INamedTypeSymbol? to)
            => operation is IInvocationOperation call && Same(call.TargetMethod.ContainingAssembly, package.Fin?.ContainingAssembly) && Parameterless(call)
            && Receiver(call) is { } held && Same(held.Type, from) && Same(call.Type, to) ? Stripped(held) : null;
        ImmutableArray<IInvocationOperation>? Hops(IOperation operand, ImmutableArray<IInvocationOperation>? walked)
            => (Stripped(operand), walked) switch {
                (_, null) => null,
                (IInvocationOperation held, { } hops) when Source(held, package.Fin, package.Validation) is not null => hops.Add(held),
                (var held, { } hops) => Source(held, package.Kind, package.Validation) switch {
                    IInvocationOperation lifted when Among(lifted.TargetMethod, applies) && Receiver(lifted) is { } tupled && Stripped(tupled) is ITupleOperation tuple =>
                        tuple.Elements.Aggregate(walked, (prior, element) => Hops(element, prior)),
                    IInvocationOperation lifted when Among(lifted.TargetMethod, traversals)
                        && lifted.Arguments.FirstOrDefault(static argument => argument.Parameter is { Type.TypeKind: TypeKind.Delegate })?.Value is { } mapped
                        && Lambda(mapped) is { } function && Sole(function.Body) is { } returned => Hops(returned, hops),
                    _ => null,
                },
            };
        return package is { Fin: null } or { Validation: null } or { Kind: null } ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (exit, _) =>
            Source(exit, package.Validation, package.Fin) is { } inner && Hops(inner, ImmutableArray<IInvocationOperation>.Empty) is { IsEmpty: false } hops
            && (Source(inner, package.Kind, package.Validation) ?? inner) is IInvocationOperation named
                ? [Edit.Report(
                    Descriptors.s_validationRoundTrip,
                    Named(exit),
                    [.. hops.Add(exit).Select(static hop => (hop.Syntax.GetLocation(), (FormattableString)$"{Receiver(hop)}"))],
                    named.TargetMethod.Name,
                    hops[0].TargetMethod.Name,
                    exit.TargetMethod.Name)]
                : [])];
    }
}

public sealed class SeqSpreadRule() : RuleSource(Descriptors.s_seqSpread) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        static bool Stepped(IOperation operation, ISymbol held)
            => Ancestor<IOperation>(operation, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation) switch {
                IAnonymousFunctionOperation { Symbol: { Parameters: var parameters } folder } => Same(parameters[0], held) && SymbolEqualityComparer.Default.Equals(parameters[0].Type, folder.ReturnType),
                ILoopOperation => held is ILocalSymbol,
                _ => false,
            };
        return LanguageExtTypes.For(compilation).Seq is not { } seq ? [] : [new Rule.Operations<ICollectionExpressionOperation>([OperationKind.CollectionExpression], (collection, _) =>
            Same(collection.Type, seq) && collection.Elements.OfType<ISpreadOperation>().ToImmutableArray() is [{ Operand: var spread } copied] && collection.Elements.Remove(copied) is { IsEmpty: false } added
            && (added.Length + 1 == collection.Elements.Length) && (collection.Elements[0] == copied || (added.Length is 1 && collection.Elements[1] == copied))
            && SymbolEqualityComparer.Default.Equals(spread.Type, collection.Type) && Variable(Stripped(spread)) is { } held && Stepped(collection, held)
            && (held is IParameterSymbol || (Consumer(collection) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation target } && Same(target.Local, held)))
            && (collection.Elements[0] == copied
                ? FormattableStringFactory.Create($"{{0}}{string.Concat(added.Select(static (_, index) => $".Add({{{(index + 1).ToString(CultureInfo.InvariantCulture)}}})"))}", [spread, .. added])
                : $"{spread}.Cons({added[0]})") is var grown
                ? [Edit.Report(Descriptors.s_seqSpread, collection.Syntax.GetLocation(), grown, collection.Syntax, held.Name, added[0].Syntax)]
                : [])];
    }
}

public sealed class RedundantNarrowingRule() : RuleSource(Descriptors.s_redundantNarrowing) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => LanguageExtTypes.For(compilation) is { Kind: { } kind } package
            ? [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.Unary, OperationKind.Binary], (operation, _) =>
                package.Narrowed(operation) is IConversionOperation { IsImplicit: true, Type: var trait, Operand: { Type: { } held } narrowed }
                && Same(trait, kind) && SymbolEqualityComparer.Default.Equals(held, operation.Type)
                    ? [Edit.Report(Descriptors.s_redundantNarrowing, Named(operation), operation.Syntax.GetLocation(), $"{narrowed}", operation.Syntax, held.ToDisplayString(s_shown), narrowed.Syntax)]
                    : [])]
            : [];
}

public sealed class OptionHandlerRule() : RuleSource(Descriptors.s_optionHandlerPassed, Descriptors.s_optionHandlerNullable) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<IMethodSymbol> identities = Members(package.Prelude, "identity");
        IPropertySymbol? Exposing(string name) => package.Option?.GetMembers(name).OfType<IPropertySymbol>().FirstOrDefault();
        (IPropertySymbol? matched, IPropertySymbol? some, IPropertySymbol? none) = (Exposing("Case"), Exposing("IsSome"), Exposing("IsNone"));
        IMethodSymbol? toNullable = Members(package.OptionExtensions, "ToNullable").SingleOrDefault();
        IMethodSymbol? unsafeValue = Members(package.UnsafeValueAccessExtensions, "ValueUnsafe").FirstOrDefault(method => method.Parameters is [{ Type: var held }, ..] && Same(held, package.Option));
        ImmutableArray<INamedTypeSymbol> results = [.. new[] { package.Fin, package.Option, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        ImmutableArray<IMethodSymbol> matches = [.. results.SelectMany(static result => Members(result, "Match"))];
        ImmutableArray<IMethodSymbol> fallbacks = Members(package.Option, "IfNone");
        ITypeSymbol? Identity(IOperation value)
            => Stripped(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter] } function } when
                    (Sole(function.Body) switch {
                        IConversionOperation { OperatorMethod: null, Conversion.IsNullable: true, Operand: IParameterReferenceOperation reference } => reference.Parameter,
                        IParameterReferenceOperation reference => reference.Parameter,
                        _ => null,
                    }) is { } returned && Same(returned, parameter) => parameter.Type,
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: { Parameters: [var parameter] } method } } when Among(method, identities) => parameter.Type,
                _ => null,
            };
        static bool Empty(IOperation value)
            => Stripped(value) switch {
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function } => Sole(function.Body) is { } returned && Empty(returned),
                IDefaultValueOperation or { ConstantValue: { HasValue: true, Value: null } } => true,
                _ => false,
            };
        bool Nulled(ITypeSymbol element, ITypeSymbol? produced)
            => element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(produced, element)
            : produced is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } && SymbolEqualityComparer.Default.Equals(underlying, element);
        (DiagnosticDescriptor Rule, FormattableString Written, object[] Arguments)? Read(IOperation holder, ITypeSymbol element)
            => (element.IsReferenceType ? unsafeValue : toNullable) is { } reading
                ? (Descriptors.s_optionHandlerNullable, Edit.Call(reading, holder), [holder.Syntax, $"{holder.Syntax}.{reading.Name}()"]) : null;
        bool Held(IOperation? first, IOperation? second, CancellationToken token)
            => (first, second) switch {
                (IMemberReferenceOperation one, IMemberReferenceOperation other) when Same(one.Member, other.Member) && one switch {
                    IFieldReferenceOperation field => !field.Field.IsVolatile,
                    IPropertyReferenceOperation property => property.Property.GetMethod is { } getter && FixedDispatch(getter)
                        && (getter.IsImplicitlyDeclared || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                            && declarations.All(declared => declared.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null })))
                        && property.Property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property.Property)),
                    _ => false,
                } => Held(one.Instance, other.Instance, token),
                (ILocalReferenceOperation one, ILocalReferenceOperation other) => Same(one.Local, other.Local),
                (IParameterReferenceOperation one, IParameterReferenceOperation other) => Same(one.Parameter, other.Parameter),
                (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
                _ => false,
            };
        bool Unwraps(IOperation value, IOperation tested, CancellationToken token) => Stripped(value) is IConversionOperation { IsImplicit: false, Operand: var source } && Held(source, tested, token);
        static bool Compatible(ITypeSymbol? left, ITypeSymbol? right)
            => left is not null && right is not null
            && SymbolEqualityComparer.Default.Equals(left, right)
            && (left.NullableAnnotation is NullableAnnotation.Annotated) == (right.NullableAnnotation is NullableAnnotation.Annotated)
            && (left, right) switch {
                (INamedTypeSymbol first, INamedTypeSymbol second) => first.TypeArguments.Zip(second.TypeArguments, Compatible).All(static same => same),
                (IArrayTypeSymbol first, IArrayTypeSymbol second) => Compatible(first.ElementType, second.ElementType),
                _ => true,
            };
        (DiagnosticDescriptor Rule, FormattableString Written, object[] Arguments)? Handled(IInvocationOperation call)
            => Receiver(call) is { } receiver && call.TargetMethod.ContainingType is { } owner && Among(owner, results)
            && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is var handled && handled.FirstOrDefault(argument => Identity(argument.Value) is not null) is var kept
                ? (Same(owner, package.Option), owner.TypeArguments[0], handled, kept, handled.FirstOrDefault(argument => argument != kept)) switch {
                    (true, var element, [var only], _, _) when Among(call.TargetMethod, fallbacks) && Empty(only.Value) && Nulled(element, call.Type) && Read(receiver, element) is { } read => read,
                    (true, var element, { Length: 2 }, not null, { } other) when Among(call.TargetMethod, matches) && Empty(other.Value) && Nulled(element, call.Type) && Read(receiver, element) is { } read => read,
                    (_, _, { Length: 2 }, { Value: var value, Parameter.Name: var named }, { Parameter.Type: var accepted } other)
                        when Among(call.TargetMethod, matches) && SymbolEqualityComparer.Default.Equals(Identity(value), call.Type)
                        && owner.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters: [var taken] } && !Same(member, call.TargetMethod)
                            && Compatible(taken.Type, accepted) && Compatible(member.ReturnType, call.Type)).ToImmutableArray() is [var fit] =>
                        (Descriptors.s_optionHandlerPassed, Edit.Call(receiver, fit.Name, other.Value), [call.TargetMethod.Name, named, $"{receiver.Syntax}.{fit.Name}({other.Value.Syntax})"]),
                    _ => null,
                }
                : null;
        return results.IsEmpty ? [] : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.Conversion, OperationKind.Conditional], (operation, analysis) =>
            (operation switch {
                IInvocationOperation call => Handled(call),
                IConversionOperation { IsImplicit: false, Type: { } target } cast
                    when Stripped(cast.Operand) is IPropertyReferenceOperation { Instance: { } holder, Property.ContainingType.TypeArguments: [var element] } reference
                    && Same(reference.Property, matched) && Nulled(element, target) => Read(holder, element),
                IConditionalOperation { Condition: IPropertyReferenceOperation { Instance: { } tested, Property.ContainingType.TypeArguments: [var element] } test } conditional
                    when conditional is { WhenTrue: var present, WhenFalse: { } absent }
                        && ((Same(test.Property, some) && Unwraps(present, tested, analysis.CancellationToken) && Empty(absent))
                            || (Same(test.Property, none) && Unwraps(absent, tested, analysis.CancellationToken) && Empty(present)))
                        && Nulled(element, conditional.Type) => Read(tested, element),
                _ => null,
            }) is { } found
                ? [Edit.Report(found.Rule, operation.Syntax.GetLocation(), Edit.Bound(operation, found.Written), found.Arguments)]
                : [])];
    }
}

public sealed class LiftedContinuationRule() : RuleSource(Descriptors.s_liftedContinuation) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        (ImmutableArray<IMethodSymbol> lifts, ImmutableArray<IMethodSymbol> binds, ImmutableArray<IMethodSymbol> maps) = (Members(package.IOModule, "lift"), Members(package.IO, "Bind"), Members(package.IO, "Map"));
        ImmutableArray<IMethodSymbol> pures = [.. Members(package.IOModule, "pure"), .. Members(package.Prelude, "Pure")];
        ImmutableArray<IMethodSymbol> continuations = [.. binds, .. Members(package.IO, "SelectMany")];
        ImmutableArray<ITypeSymbol> values = [
            .. lifts.SelectMany(static lift => lift.Parameters is [{ Type: { TypeKind: not TypeKind.Delegate } accepted }] ? [accepted.OriginalDefinition] : Enumerable.Empty<ITypeSymbol>()),
        ];
        bool Valued(ITypeSymbol? type) => type is not null && values.Contains(type.OriginalDefinition, SymbolEqualityComparer.Default);
        static ITypeSymbol Produced(IInvocationOperation step)
            => step.TargetMethod.OriginalDefinition.Parameters[0].Type switch {
                INamedTypeSymbol { DelegateInvokeMethod: { } invoke } => invoke.ReturnType,
                var accepted => accepted,
            };
        (IOperation Body, ExpressionSyntax Syntax)? Lifted(IInvocationOperation step)
            => (step.Arguments is [var argument] ? Lambda(argument.Value) : null) switch {
                { Syntax: LambdaExpressionSyntax { ExpressionBody: { } thunked } and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null } } thunk
                    when !thunk.Body.Descendants().OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter.ContainingSymbol, thunk.Symbol)) =>
                    Among(step.TargetMethod, lifts) && Sole(thunk.Body) is { } body ? (body, thunked) : null,
                _ => Among(step.TargetMethod, pures) && step.Arguments is [{ Value: { Syntax: ExpressionSyntax given } value }] ? (Stripped(value), given) : null,
            };
        (IAnonymousFunctionOperation Outer, IInvocationOperation Bind)? Continued(IInvocationOperation step)
            => Consumer(step) is IReturnOperation { Parent: IBlockOperation { Parent: IAnonymousFunctionOperation outer } } && Sole(outer.Body) == step
            && Consumer(outer) is IDelegateCreationOperation creation && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation bind } && Among(bind.TargetMethod, continuations)
                ? (outer, bind)
                : null;
        (string Text, Location Location, ImmutableArray<(Location Target, FormattableString Replacement)> Edits)? Written(
            IInvocationOperation step, IOperation body, ExpressionSyntax syntax, IAnonymousFunctionOperation outer, IInvocationOperation bind)
            => (Produced: Produced(step), Shown: syntax.ToString(), Projected: !body.DescendantsAndSelf().Any(static operation => operation is IInvocationOperation or IDynamicInvocationOperation
                or IAssignmentOperation or IIncrementOrDecrementOperation or IEventAssignmentOperation or IRaiseEventOperation or IDynamicObjectCreationOperation
                or ITypeParameterObjectCreationOperation or IObjectCreationOperation)) is var held
            && (held.Produced is ITypeParameterSymbol && held.Projected
                && outer.Syntax is LambdaExpressionSyntax { AsyncKeyword.RawKind: 0, ExpressionBody: { } lifted } continuation and not ParenthesizedLambdaExpressionSyntax { ReturnType: not null }
                && Among(bind.TargetMethod, binds) && bind.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } && bind.TargetMethod.TypeArguments is [var bound]
                    ? (Continuation: continuation, Lifted: lifted, Receiver: access.Expression, Name: access.Name.GetLocation(), Bound: bound, Inferred: SymbolEqualityComparer.Default.Equals(body.Type, bound))
                    : default((LambdaExpressionSyntax Continuation, ExpressionSyntax Lifted, ExpressionSyntax Receiver, Location Name, ITypeSymbol Bound, bool Inferred)?)) is var mapped
                ? (held.Produced, step.Syntax.Parent, mapped, body) switch {
                    (ITypeParameterSymbol, FromClauseSyntax { Type: null, Parent: QueryBodySyntax } clause, _, _)
                        when held.Projected && !Among(bind.TargetMethod, binds) && SymbolEqualityComparer.Default.Equals(body.Type, step.TargetMethod.TypeArguments[0]) =>
                        ($"let {clause.Identifier.Text} = {held.Shown}", step.Syntax.GetLocation(), [(clause.GetLocation(), $"let {clause.Identifier.Text} = {syntax}")]),
                    (_, _, { Inferred: true } map, IParameterReferenceOperation reference) when Same(reference.Parameter, outer.Symbol.Parameters.FirstOrDefault()) =>
                        (map.Receiver.ToString(), Named(bind), [(bind.Syntax.GetLocation(), $"{map.Receiver}")]),
                    (_, _, { Inferred: true } map, _) =>
                        ($"{maps[0].Name}({map.Continuation.ToString()[..(map.Lifted.SpanStart - map.Continuation.SpanStart)]}{held.Shown})",
                            Named(bind), [(map.Name, $"{maps[0].Name}"), (step.Syntax.GetLocation(), $"{syntax}")]),
                    (_, _, { } map, _) when step.SemanticModel is { } model && map.Bound.ToMinimalDisplayString(model, step.Syntax.SpanStart) is var type =>
                        ($"{maps[0].Name}<{type}>({map.Continuation.ToString()[..(map.Lifted.SpanStart - map.Continuation.SpanStart)]}{held.Shown})",
                            Named(bind), [(map.Name, $"{maps[0].Name}<{map.Bound}>"), (step.Syntax.GetLocation(), $"{syntax}")]),
                    (INamedTypeSymbol, _, _, _) when Valued(held.Produced) && Variable(body) is { } value
                        && step.Syntax is InvocationExpressionSyntax { ArgumentList.Arguments: [{ NameColon: null, Expression: var supplied }] } lift
                        && !References(step, value).Any(static reference => Semantics.Written(reference) || reference.Parent is IAddressOfOperation || reference.Syntax.Parent is RefExpressionSyntax) =>
                        (lift.WithArgumentList(SyntaxFactory.ParseArgumentList($"({held.Shown})")).ToString(), step.Syntax.GetLocation(), [(supplied.GetLocation(), $"{syntax}")]),
                    _ => null,
                }
                : null;
        return lifts.IsEmpty || maps.IsEmpty ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (step, _) =>
            Lifted(step) is { } lifted && Continued(step) is { } continued
            && Written(step, lifted.Body, lifted.Syntax, continued.Outer, continued.Bind) is { } written
                ? [Edit.Report(Descriptors.s_liftedContinuation, written.Location, written.Edits, continued.Bind.TargetMethod.Name, step.Syntax, written.Text)]
                : [])];
    }
}

public sealed class MapFlattenRule() : RuleSource(Descriptors.s_mapFlatten) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        (ImmutableArray<IMethodSymbol> maps, ImmutableArray<IMethodSymbol> flattens) = (package.Methods("Map"), package.Methods("Flatten"));
        return maps.IsEmpty || flattens.IsEmpty ? [] : [new Rule.Members<IInvocationOperation>([.. flattens], (flatten, _) =>
            Parameterless(flatten) && Receiver(flatten) is { } receiver && Stripped(receiver) is IInvocationOperation map && Among(map.TargetMethod, maps)
            && map.Arguments.Where(argument => argument.Value != Receiver(map)).ToImmutableArray() is { Length: 1 } stepped
            && stepped[0].Parameter?.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }
            && Receiver(map) is { } source
            && (Lambda(stepped[0].Value), stepped[0].Value.Syntax) switch {
                ({ Symbol.ReturnType: var bound }, SimpleLambdaExpressionSyntax { AttributeLists.Count: 0 } function) => (FormattableString)$"{source}.Bind({function.Modifiers.ToString()} {bound} ({function.Parameter}) => {function.Body})",
                _ => Edit.Call(source, "Bind", stepped[0].Value),
            } is var joined
                ? [Edit.Report(Descriptors.s_mapFlatten, flatten.Syntax.GetLocation(), Edit.Bound(flatten, joined), flatten.Syntax)]
                : [])];
    }
}

public sealed class CatchPredicateRule() : RuleSource(Descriptors.s_catchPredicate) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        IMethodSymbol? recovery = Members(package.Prelude, "catch").FirstOrDefault(method => method is { Arity: 2, Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean } }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var caught } }] }
            && Same(caught, package.Kind));
        ImmutableArray<IParameterSymbol> predicates = [.. Members(package.IO, "Catch").SelectMany(static method => method.Parameters)
            .Where(static parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean })];
        ImmutableArray<IMethodSymbol> suspended = [
            .. Members(package.IOModule, "pure"),
            .. Members(package.IOModule, "lift", "liftAsync", "liftVAsync").Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
            .. Members(package.IO, "Uninterruptible", "Timeout", "ApplyBack"),
        ];
        ImmutableArray<IMethodSymbol> recoveries = Members(package.IO, "Catch", "IfFail", "Match", "Combine");
        bool Evaluated(IOperation source, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, IOperation>([ControlFlow.At(source)], current => current.Operation switch {
                IConversionOperation { OperatorMethod.ContainingType: { } owner } when Same(owner, package.IO) => ([], []),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation handler } creation
                    when Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation caught } && Among(caught.TargetMethod, recoveries) && Sole(handler.Body) is { } returned =>
                    ([ControlFlow.At(returned)], []),
                IInvocationOperation call when Among(call.TargetMethod, suspended) => ([], []),
                IInvocationOperation call when Among(call.TargetMethod, recoveries) => (call.Arguments
                    .Where(argument => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol parameter &&
                        (Same(parameter, package.IO) || (parameter.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned &&
                            (Same(returned, package.IO) || Same(returned, package.Kind)))))
                    .Select(argument => current.With(argument.Value)), []),
                IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, package.IO) => ([current.With(receiver)], []),
                _ when package.Narrowed(current.Operation) is { } narrowed => ([current.With(narrowed)], []),
                _ when flow.Sources(current, token) is var sources && sources.All(static source => source.HasValue) => (sources.Select(static source => source.Value), []),
                _ => ([], [current.Operation]),
            }, depthFirst: true, token).Any();
        return predicates.IsEmpty || recovery is null ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            call is { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax }, Instance: { } source }
            && call.Arguments.FirstOrDefault(argument => Among(argument.Parameter, predicates)) is { } predicate
            && !(Lambda(predicate.Value) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
            && Evaluated(source, analysis.CancellationToken)
            && call.TargetMethod.Parameters[1].Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType: INamedTypeSymbol { TypeArguments: [var held, var result] } }
            && call.Arguments.OrderBy(static argument => argument.Syntax.SpanStart).ToImmutableArray() is [var first, var second]
                ? [Edit.Report(Descriptors.s_catchPredicate, call.Syntax.GetLocation(),
                    $"{source} | {recovery.ContainingType}.@{recovery.Name}<{held}, {result}>({recovery.Parameters[first.Parameter!.Ordinal].Name}: {first.Value}, {recovery.Parameters[second.Parameter!.Ordinal].Name}: {second.Value})")]
                : [])];
    }
}

public sealed class SkippedFinalizerRule() : RuleSource(Descriptors.s_skippedFinalizer) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<IMethodSymbol> finalizers = Members(package.IO, "Finally");
        ImmutableArray<IMethodSymbol> failed = Members(package.IOModule, "fail");
        ImmutableArray<IMethodSymbol> forwarded = [.. finalizers, .. Members(package.IO, "Bind", "BindAsync", "Map", "Select", "SelectMany", "Post", "Bracket", "BracketFail", "Local")];
        ImmutableArray<IMethodSymbol> evaluated = [.. Members(package.IOModule, "lift")
            .Where(method => method.Parameters is [{ Type: var type }] && (Same(type, package.Fin) || Same(type, package.Either)))];
        ImmutableArray<IMethodSymbol> rejected = [
            .. Members(LanguageExtTypes.Module(package.Fin), "Fail"),
            .. Members(LanguageExtTypes.Module(package.Either), "Left"),
            .. Members(package.Prelude, "Left").Where(method => Same(method.ReturnType, package.Either)),
        ];
        ImmutableArray<INamedTypeSymbol> cases = [.. package.Fin?.GetTypeMembers("Fail") ?? [], .. package.Either?.GetTypeMembers("Left") ?? []];
        ControlFlow flow = ControlFlow.For(compilation);
        bool Rejected(ControlFlow.Value value) => value.Operation switch {
            IInvocationOperation call => Among(call.TargetMethod, rejected),
            IObjectCreationOperation creation => Among(creation.Type, cases),
            IConversionOperation { OperatorMethod: { ContainingType: var target, Parameters: [{ Type: var input }] } } => Same(target, package.Fin) && Same(input, package.Error),
            _ => false,
        };
        return finalizers.IsEmpty ? [] : [new Rule.Members<IInvocationOperation>([.. finalizers], (call, analysis) =>
            call.Instance is { } source && ControlFlow.Trace<ControlFlow.Value, IInvocationOperation>([ControlFlow.At(source)], current => current.Operation switch {
                IInvocationOperation step when Among(step.TargetMethod, failed) => ([], [step]),
                IInvocationOperation { Arguments: [var argument] } step when Among(step.TargetMethod, evaluated)
                    && flow.Origins(current.With(argument.Value), analysis.CancellationToken).Any(Rejected) => ([], [step]),
                IInvocationOperation { Instance: { } receiver } step when Among(step.TargetMethod, forwarded) => ([current.With(receiver)], []),
                _ => (flow.Sources(current, analysis.CancellationToken).Where(static origin => origin.HasValue).Select(static origin => origin.Value), []),
            }, depthFirst: true, analysis.CancellationToken).Any()
                ? [Diagnostic.Create(Descriptors.s_skippedFinalizer, Named(call))]
                : [])];
    }
}

public sealed class AtomUnderLockRule() : RuleSource(Descriptors.s_atomUnderLock) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        Mutations mutations = Mutations.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? gate = types.GetOrCreateTypeByMetadataName("System.Threading.Lock");
        ImmutableArray<IMethodSymbol> scopes = Members(gate, "EnterScope");
        ImmutableArray<IMethodSymbol> enters = Members(types.Resolved(typeof(Monitor)), nameof(Monitor.Enter));
        ImmutableArray<IMethodSymbol> exits = Members(types.Resolved(typeof(Monitor)), nameof(Monitor.Exit));
        bool Fresh(IOperation value)
            => Stripped(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } held }
                && (held.SpecialType is SpecialType.System_Object || Same(held, gate));
        bool Unshared(IOperation value, int sites, CancellationToken token)
            => Fresh(value) || (Stripped(value) is ILocalReferenceOperation { Local: { RefKind: RefKind.None, DeclaringSyntaxReferences: [var declared] } local, SemanticModel: { } model }
                && model.GetOperation(declared.GetSyntax(token), token) is IVariableDeclaratorOperation { Initializer.Value: var initializer }
                && Fresh(initializer)
                && References(value, local).Take(sites + 1).Count() == sites);
        IOperation? Scoped(IOperation resource)
            => (resource is IVariableDeclarationGroupOperation { Declarations: [{ Declarators: [{ Initializer.Value: var initial }] }] } ? initial : resource)
                is IInvocationOperation { Instance: { } receiver } call && Among(call.TargetMethod, scopes) ? receiver : null;
        (IOperation Gate, int Sites, IEnumerable<IOperation> Body)? Protected(IOperation operation)
            => operation switch {
                ILockOperation locked => (locked.LockedValue, 1, [locked.Body]),
                IUsingOperation used when Scoped(used.Resources) is { } held => (held, 1, [used.Body]),
                IUsingDeclarationOperation { DeclarationGroup: var declaration, Parent: IBlockOperation block } used when Scoped(declaration) is { } held =>
                    (held, 1, block.Operations.SkipWhile(step => step != used).Skip(1)),
                ITryOperation { Catches.IsEmpty: true, Finally.Operations: [IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var released] } exit }], Parent: IBlockOperation block } guarded
                    when Among(exit.TargetMethod, exits) && Stripped(released.Value) is ILocalReferenceOperation { Local: var held }
                    && block.Operations.TakeWhile(step => step != guarded).LastOrDefault() is IExpressionStatementOperation { Operation: IInvocationOperation { Arguments: [var acquired] } enter }
                    && Among(enter.TargetMethod, enters) && Same(Variable(Stripped(acquired.Value)), held) => (released.Value, 2, [guarded.Body]),
                _ => null,
            };
        return LanguageExtTypes.For(compilation).Atoms.IsEmpty ? [] : [new Rule.Operations<IOperation>(
            [OperationKind.Lock, OperationKind.Using, OperationKind.UsingDeclaration, OperationKind.Try], (operation, analysis) =>
                Protected(operation) is (var held, var sites, var body) && Unshared(held, sites, analysis.CancellationToken)
                && ControlFlow.Trace<IOperation, IInvocationOperation>(body, step => step switch {
                    ILocalFunctionOperation or IAnonymousFunctionOperation => ([], []),
                    IInvocationOperation call when mutations.Mutated(call) is not null => ([], [call]),
                    _ => (step.ChildOperations, []),
                }, depthFirst: false, analysis.CancellationToken).FirstOrDefault() is { } call
                    ? [Diagnostic.Create(Descriptors.s_atomUnderLock, call.Syntax.GetLocation(), [operation.Syntax.GetLocation()], call.Syntax)]
                    : [])];
    }
}

public sealed class ErrorMessageMatchRule() : RuleSource(Descriptors.s_errorMessageMatch) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> failures = [.. new[] { types.Resolved(typeof(Exception)), LanguageExtTypes.For(compilation).Error }.OfType<INamedTypeSymbol>()];
        INamedTypeSymbol text = compilation.GetSpecialType(SpecialType.System_String);
        ImmutableArray<IPropertySymbol> messages = [.. failures.SelectMany(static root => root.GetMembers(nameof(Exception.Message))).OfType<IPropertySymbol>()];
        ISymbol? rendered = compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<IMethodSymbol> transforms = Members(text,
            nameof(string.Trim), nameof(string.TrimStart), nameof(string.TrimEnd), nameof(string.ToLower), nameof(string.ToLowerInvariant), nameof(string.ToUpper), nameof(string.ToUpperInvariant),
            nameof(string.Normalize), nameof(string.Substring));
        ImmutableArray<IMethodSymbol> searches = [
            .. Members(text,
                nameof(string.Contains), nameof(string.StartsWith), nameof(string.EndsWith), nameof(string.Equals), nameof(string.IndexOf), nameof(string.LastIndexOf), nameof(string.IndexOfAny),
                nameof(string.CompareTo), nameof(string.Compare), nameof(string.CompareOrdinal)),
            .. Members(types.Resolved(typeof(Regex)), nameof(Regex.IsMatch), nameof(Regex.Match), nameof(Regex.Matches)),
            .. Members(types.GetOrCreateTypeByMetadataName("System.MemoryExtensions"), "Contains", "StartsWith", "EndsWith", "Equals", "SequenceEqual", "IndexOf"),
        ];
        bool Failure(ITypeSymbol? type) => failures.Any(root => Derives(type, root));
        ControlFlow flow = ControlFlow.For(compilation);
        IOperation? Message(IOperation value, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, IOperation>([ControlFlow.At(value)], current => current.Operation switch {
                IPropertyReferenceOperation { Instance: { } failure } reference when Overridden(reference.Property).Any(held => Among(held, messages)) => ([], [failure]),
                IInvocationOperation { Arguments.IsEmpty: true, Instance: { } failure } call when Failure(failure.Type) && Overridden(call.TargetMethod).Any(held => Same(held, rendered)) => ([], [failure]),
                IInvocationOperation { Instance: { } held } call when Among(call.TargetMethod, transforms) => ([current.With(held)], []),
                IConditionalAccessOperation { WhenNotNull: var read } => ([current.With(read)], []),
                IInterpolatedStringOperation interpolated => (interpolated.Parts.OfType<IInterpolationOperation>().Select(part => current.With(part.Expression)), []),
                _ => (flow.Sources(current, token).Where(static origin => origin.HasValue).Select(static origin => origin.Value), []),
            }, depthFirst: true, token).FirstOrDefault();
        static bool Literal(IOperation value) => Stripped(value).ConstantValue.Value is string;
        static bool Textual(IOperation pattern) => Literal(pattern) || pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Literal(constant.Value));
        return [new Rule.Operations<IOperation>([OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) =>
            (operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand.Type.SpecialType: SpecialType.System_String,
                    RightOperand.Type.SpecialType: SpecialType.System_String } binary
                    when Stripped(binary.LeftOperand).ConstantValue is not { HasValue: true, Value: null } && Stripped(binary.RightOperand).ConstantValue is not { HasValue: true, Value: null } =>
                    Message(binary.LeftOperand, analysis.CancellationToken) ?? Message(binary.RightOperand, analysis.CancellationToken),
                IInvocationOperation call when Among(call.TargetMethod, searches) =>
                    (call.Instance is { } instance ? [instance] : Enumerable.Empty<IOperation>()).Concat(call.Arguments.Select(static argument => argument.Value))
                        .Select(held => Message(held, analysis.CancellationToken)).FirstOrDefault(static found => found is not null),
                IIsPatternOperation { Pattern: var pattern, Value: var tested } when Textual(pattern) => Message(tested, analysis.CancellationToken),
                _ when Dispatch(operation) is ({ } tested, var arms) && arms.Any(static arm => arm.Test is { } test && Textual(test)) =>
                    Message(tested, analysis.CancellationToken),
                _ => null,
            }) is { } failure
                ? [Diagnostic.Create(Descriptors.s_errorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax)]
                : [])];
    }
}

public sealed class ErrorMessageTemplateRule() : RuleSource(Descriptors.s_errorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"\{[_\p{L}\p{Nl}][\p{L}\p{Nl}\p{Mn}\p{Mc}\p{Nd}\p{Pc}\p{Cf}]*\}", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options)
        => LanguageExtTypes.For(compilation).Error is { } error
            ? [new Rule.Operations<IArgumentOperation>([OperationKind.Argument], (argument, _) =>
                argument is { Value: ILiteralOperation { ConstantValue: { HasValue: true, Value: string message } } literal, Parameter.Type.SpecialType: SpecialType.System_String, Parent: { } owner }
                && Target(owner) is IMethodSymbol { ContainingType: var type } && Derives(type, error) && s_placeholder.IsMatch(message)
                    ? [Diagnostic.Create(Descriptors.s_errorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax)]
                    : [])]
            : [];
}

public sealed class FinInEffectRule() : RuleSource(Descriptors.s_finInEffect) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<INamedTypeSymbol> results = [.. new[] { package.Fin, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];
        bool Result(ITypeSymbol type) => type is INamedTypeSymbol named && (Among(named, results) || (Same(named, package.Either) && Same(named.TypeArguments[0], package.Error)));
        bool Doubled(ITypeSymbol? type) => package.Effect(type) && type is INamedTypeSymbol { TypeArguments: [.., var value] } && Result(value);
        return results.IsEmpty ? [] : [
            new SymbolRule([SymbolKind.Method, SymbolKind.Property, SymbolKind.Field, SymbolKind.Parameter], (symbol, _) =>
                (symbol switch {
                    IMethodSymbol { MethodKind: MethodKind.Ordinary, IsOverride: false } method when !Contracted(method) => [(method.ReturnType, method.Locations.FirstOrDefault())],
                    IPropertySymbol { IsOverride: false } property when !Contracted(property) => [(property.Type, property.Locations.FirstOrDefault())],
                    IFieldSymbol { IsImplicitlyDeclared: false } field => [(field.Type, field.Locations.FirstOrDefault())],
                    IParameterSymbol { ContainingSymbol: IMethodSymbol { IsOverride: false } owner } parameter when !Contracted(owner) => [(parameter.Type, parameter.Locations.FirstOrDefault())],
                    _ => Enumerable.Empty<(ITypeSymbol Type, Location? At)>(),
                }).Where(held => Doubled(held.Type)).Select(static held => Diagnostic.Create(Descriptors.s_finInEffect, held.At, held.Type.ToDisplayString(s_shown)))),
            new Rule.Operations<IOperation>([OperationKind.VariableDeclarator, OperationKind.Invocation], (operation, _) =>
                operation switch {
                    IVariableDeclaratorOperation { Symbol.Type: var type } declarator when Doubled(type) => [Diagnostic.Create(Descriptors.s_finInEffect, declarator.Syntax.GetLocation(), type.ToDisplayString(s_shown))],
                    IInvocationOperation { Type: { } type } call when Doubled(type) && call.Arguments.Any(argument => argument.Value.Type is { } value && Result(value))
                        && Consumer(call) is not (IReturnOperation or IVariableInitializerOperation) => [Diagnostic.Create(Descriptors.s_finInEffect, call.Syntax.GetLocation(), type.ToDisplayString(s_shown))],
                    _ => [],
                }),
        ];
    }
}

public sealed class OptionalFailureFieldRule() : RuleSource(Descriptors.s_optionalFailureField) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<INamedTypeSymbol> failures = [.. new[] { types.Resolved(typeof(Exception)), package.Error }.OfType<INamedTypeSymbol>()];
        ImmutableArray<ISymbol> discriminators = Declared(compilation,
            "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Fin`1.IsFail",
            "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsSuccess", "P:LanguageExt.Validation`2.IsFail");
        ImmutableArray<ISymbol> none = Declared(compilation, "F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");
        ImmutableArray<IMethodSymbol> some = Members(package.Prelude, "Some");
        bool Failure(ITypeSymbol? type) => failures.Any(root => Derives(type, root));
        bool Optional(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } annotated => Failure(annotated),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Option) => Failure(element),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Fin) => Same(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } named when Same(named, package.Either) || Same(named, package.Validation) => Failure(left) && Same(right, package.Unit),
                _ => false,
            };
        static IMemberReferenceOperation? Stored(IOperation value, CancellationToken token)
            => value is IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } read
            && read.Member switch {
                IFieldSymbol { IsReadOnly: true } => true,
                IPropertySymbol { IsIndexer: false, GetMethod: { } getter, SetMethod: null } =>
                    getter.IsImplicitlyDeclared || getter.DeclaringSyntaxReferences.Any(declaration =>
                        declaration.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null }),
                _ => false,
            }
                ? read
                : null;
        static IOperation Unnegated(IOperation value)
            => Stripped(value) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => Stripped(inner),
                var held => held,
            };
        static bool Null(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };
        IOperation? Tested(IOperation value)
            => Unnegated(value) switch {
                IPropertyReferenceOperation test when Among(test.Property, discriminators) => test.Instance,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when Null(test.RightOperand) => Stripped(test.LeftOperand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when Null(test.LeftOperand) => Stripped(test.RightOperand),
                IIsPatternOperation { Pattern: IConstantPatternOperation nil, Value: var operand } when Null(nil.Value) => Stripped(operand),
                IIsPatternOperation { Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation nil }, Value: var operand } when Null(nil.Value) => Stripped(operand),
                _ => null,
            };
        bool? Present(IOperation value) => Stripped(value) switch {
            var held when Null(held) => false,
            IDefaultValueOperation held when Same(held.Type, package.Option) => false,
            IFieldReferenceOperation field when Among(field.Field, none) => false,
            IConversionOperation { Operand: IFieldReferenceOperation field, OperatorMethod.ContainingType: var owner } when Same(owner, package.Option) && Among(field.Field, none) => false,
            IInvocationOperation call when Among(call.TargetMethod, some) => true,
            IObjectCreationOperation made when Failure(made.Type) => true,
            _ => null,
        };
        return [new Rule.Operations<ISimpleAssignmentOperation>([OperationKind.SimpleAssignment], (assignment, analysis) =>
            (assignment.Target.Type, Stripped(assignment.Value)) switch {
                ({ SpecialType: SpecialType.System_Boolean }, var value) when Tested(value) is { } tested && Optional(tested.Type)
                    && Stored(tested, analysis.CancellationToken) is { } member && Stored(assignment.Target, analysis.CancellationToken) is { } flag =>
                    [Diagnostic.Create(Descriptors.s_optionalFailureField, assignment.Syntax.GetLocation(), member.Member.Name, flag.Member.Name)],
                (var type, IConditionalOperation { WhenFalse: { } otherwise } choice) when Optional(type)
                    && (Present(choice.WhenTrue), Present(otherwise)) is (true, false) or (false, true)
                    && Stored(Unnegated(choice.Condition), analysis.CancellationToken) is { Type.SpecialType: SpecialType.System_Boolean } flag
                    && Stored(assignment.Target, analysis.CancellationToken) is { } member =>
                    [Diagnostic.Create(Descriptors.s_optionalFailureField, assignment.Syntax.GetLocation(), member.Member.Name, flag.Member.Name)],
                _ => [],
            })];
    }
}

public sealed class PreludeShadowRule() : RuleSource(Descriptors.s_preludeShadow) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        INamedTypeSymbol? prelude = LanguageExtTypes.For(compilation).Prelude;
        ImmutableHashSet<string> values = [
            with(StringComparer.Ordinal),
            .. (prelude?.GetMembers() ?? []).Where(static member => member is IFieldSymbol { IsStatic: true, DeclaredAccessibility: Accessibility.Public } or IPropertySymbol { IsStatic: true, DeclaredAccessibility: Accessibility.Public }).Select(static member => member.Name),
            .. Members(prelude, "identity").Select(static member => member.Name),
        ];
        return prelude is null ? [] : [new SyntaxRule([
            SyntaxKind.VariableDeclarator, SyntaxKind.Parameter, SyntaxKind.SingleVariableDesignation, SyntaxKind.ForEachStatement, SyntaxKind.FromClause, SyntaxKind.LetClause,
            SyntaxKind.JoinClause, SyntaxKind.JoinIntoClause, SyntaxKind.QueryContinuation, SyntaxKind.LocalFunctionStatement, SyntaxKind.PropertyDeclaration, SyntaxKind.CatchDeclaration,
        ], (declared, node) => {
            SyntaxToken name = declared switch {
                VariableDeclaratorSyntax declarator => declarator.Identifier,
                ParameterSyntax parameter => parameter.Identifier,
                SingleVariableDesignationSyntax designation => designation.Identifier,
                ForEachStatementSyntax each => each.Identifier,
                FromClauseSyntax range => range.Identifier,
                LetClauseSyntax range => range.Identifier,
                JoinClauseSyntax range => range.Identifier,
                JoinIntoClauseSyntax range => range.Identifier,
                QueryContinuationSyntax range => range.Identifier,
                LocalFunctionStatementSyntax local => local.Identifier,
                PropertyDeclarationSyntax propertyName => propertyName.Identifier,
                CatchDeclarationSyntax caught => caught.Identifier,
                _ => default,
            };
            return values.Contains(name.ValueText)
                && node.SemanticModel.GetImportScopes(declared.SpanStart, node.CancellationToken).SelectMany(static scope => scope.Imports).Any(import => Same(import.NamespaceOrType, prelude))
                && !(declared is PropertyDeclarationSyntax property
                    && node.SemanticModel.GetDeclaredSymbol(property, node.CancellationToken) is { } member
                    && (member.IsOverride || Contracted(member)))
                ? [Diagnostic.Create(Descriptors.s_preludeShadow, name.GetLocation(), name.ValueText)]
                : [];
        })];
    }
}

public sealed class ReadThenSwapRule() : RuleSource(Descriptors.s_readThenSwap) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        Mutations mutations = Mutations.For(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<IMethodSymbol> transactions = Members(package.Prelude, "atomic", "atomicIO", "snapshot", "serial");
        INamedTypeSymbol? transactionalRef = compilation.GetTypeByMetadataName("LanguageExt.Ref`1");
        ImmutableArray<IMethodSymbol> reads = [
            .. package.Atoms.SelectMany(static owner => Members(owner, "Find", "FindSeq", "FindVersion", "ContainsKey", "Peek", "HeadOrNone", "ToHashMap", "ToSeq", "ToDictionary")),
        ];
        ImmutableArray<string> observations = ["Value", "Item", "Keys", "Values", "Count", "Head", "IsEmpty"];
        ImmutableArray<IPropertySymbol> values = [.. from owner in package.Atoms
                                                   from name in observations
                                                   from property in owner.GetMembers(name).OfType<IPropertySymbol>()
                                                   select property];
        ImmutableArray<IMethodSymbol> convertedReads = [.. package.Atoms.SelectMany(static owner => Members(owner, WellKnownMemberNames.ImplicitConversionName))];
        static IOperation? Unconverted(ControlFlow.Value? value)
            => value is { Operation: var operation } ? Stripped(operation) : null;
        bool SameCell(ControlFlow.Value? first, ControlFlow.Value? second, CancellationToken token)
            => (Unconverted(first), Unconverted(second)) switch {
                (null, null) => true,
                (IMemberReferenceOperation left, IMemberReferenceOperation right)
                    when first is { } before && second is { } after && Same(left.Member, right.Member)
                    && (left.Member is IFieldSymbol { IsReadOnly: true }
                        || (left.Member is IPropertySymbol { IsReadOnly: true, GetMethod: { } getter } property && FixedDispatch(getter)
                            && property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)))) =>
                    SameCell(left.Instance is { } owner ? before.With(owner) : null, right.Instance is { } target ? after.With(target) : null, token),
                (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var left },
                    IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: var right }) => Same(left, right),
                ( { } left, { } right) when first is { } before && second is { } after && Variable(left) is not null && Variable(right) is not null
                    && flow.Origins(before.With(left), token) is [{ Operation: var origin }] && flow.Origins(after.With(right), token) is [{ Operation: var target }] =>
                    (origin, target) switch {
                        (IParameterReferenceOperation { Parameter.RefKind: RefKind.None } source, IParameterReferenceOperation sink) => Same(source.Parameter, sink.Parameter),
                        (ILocalReferenceOperation or IParameterReferenceOperation or IFlowCaptureReferenceOperation, _) => false,
                        _ => origin.Syntax.SyntaxTree == target.Syntax.SyntaxTree && origin.Syntax.Span == target.Syntax.Span,
                    },
                _ => false,
            };
        IOperation? Source(IOperation operation)
            => operation switch {
                IInvocationOperation call when Among(call.TargetMethod, reads) => Receiver(call),
                IPropertyReferenceOperation { Instance: { } held, Property: var property } when Among(property, values) => held,
                IConversionOperation { OperatorMethod: { } method, Operand: var held } when Among(method, convertedReads) => held,
                _ => null,
            };
        IOperation? Read(IInvocationOperation call, IOperation receiver, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, IOperation>(
                call.Arguments.Where(argument => argument.Value != receiver).Select(static argument => ControlFlow.At(argument.Value)),
                current => current.Operation switch {
                    var operation when Source(operation) is { } held && SameCell(current.With(held), ControlFlow.At(receiver), token) => ([], [operation]),
                    ILocalReferenceOperation => (flow.Values(current, [call], token).Where(static source => source.HasValue).Select(static source => source.Value), []),
                    IAnonymousFunctionOperation function => (Sole(function.Body) is { } returned ? [current.With(returned)] : [], []),
                    ILocalFunctionOperation => ([], []),
                    var operation => (operation.ChildOperations.Select(current.With), []),
                }, depthFirst: true, token).FirstOrDefault();
        return package.Atoms.IsEmpty ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            mutations.Mutated(call) is { } receiver
            && !(Same(receiver.Type, transactionalRef) && Ancestor<IOperation>(call, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation)
                is IAnonymousFunctionOperation { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation transaction } } }
                && Among(transaction.TargetMethod, transactions))
            && Read(call, receiver, analysis.CancellationToken) is { } read
                ? [Diagnostic.Create(Descriptors.s_readThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name)]
                : [])];
    }
}

public sealed class ThrownFailureInLiftRule() : RuleSource(Descriptors.s_thrownFailureInLift) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ControlFlow flow = ControlFlow.For(compilation);
        ImmutableArray<ISymbol> succeeded = Declared(compilation, "P:LanguageExt.Fin`1.IsSucc", "P:LanguageExt.Option`1.IsSome", "P:LanguageExt.Either`2.IsRight", "P:LanguageExt.Validation`2.IsSuccess");
        ImmutableArray<ISymbol> failed = Declared(compilation, "P:LanguageExt.Fin`1.IsFail", "P:LanguageExt.Option`1.IsNone", "P:LanguageExt.Either`2.IsLeft", "P:LanguageExt.Validation`2.IsFail");
        bool Proven(IInvocationOperation call, IOperation held, CancellationToken token)
            => Variable(Stripped(held)) is { } read && !References(call, read).Any(Written) && flow.Guarded(call, (condition, holds) =>
                Stripped(condition.Operation) is IPropertyReferenceOperation { Instance: { } tested, Property: var outcome }
                && Same(Variable(Stripped(tested)), read) && Among(outcome, holds ? succeeded : failed), token);
        INamedTypeSymbol? fallible = WellKnownTypeProvider.GetOrCreate(compilation).GetOrCreateTypeByMetadataName("LanguageExt.Traits.Fallible`2");
        bool Fallible(INamedTypeSymbol carrier)
            => carrier.AllInterfaces.Prepend(carrier).Any(face => Same(face, package.Kind) && face.TypeArguments is [var trait, ..] && trait.AllInterfaces.Any(held => Same(held, fallible)));
        bool Throws(IInvocationOperation call, ITypeSymbol element)
            => (call.TargetMethod.AssociatedExtensionImplementation ?? call.TargetMethod) is var method && package.Unwrap(method)
                ? (method.ReducedFrom ?? method).OriginalDefinition.ReturnType.NullableAnnotation is not NullableAnnotation.Annotated
                : SymbolEqualityComparer.Default.Equals(call.Type, element)
                    && call.Arguments.Any(static argument => Lambda(argument.Value) is { } handler && Sole(handler.Body) is IThrowOperation);
        ITypeSymbol? Carried(IInvocationOperation call, INamedTypeSymbol carrier, CancellationToken token)
            => Returning(call, token) is { } returned && (package.Result(returned) || package.Effect(returned))
                ? returned
                : Ancestor<IAnonymousFunctionOperation>(call, static _ => true) is { } thunk && Sole(thunk.Body) == call
                    && Consumer(thunk) is IDelegateCreationOperation creation
                    && Consumer(creation) is IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var consumer }, Parameter.Ordinal: var ordinal }
                    && consumer.ContainingType.GetMembers(consumer.Name).OfType<IMethodSymbol>().Any(sibling => sibling.Parameters.Length == consumer.Parameters.Length
                        && sibling.Parameters[ordinal].Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters: var taken, ReturnType: var accepted } }
                        && taken.Length == thunk.Symbol.Parameters.Length && Same(accepted, carrier))
                    ? carrier
                    : call.SemanticModel?.GetEnclosingSymbol(call.Syntax.SpanStart, token) is IMethodSymbol {
                        IsStatic: false, MethodKind: MethodKind.PropertyGet, AssociatedSymbol: IPropertySymbol { IsOverride: false } property,
                    } && !Contracted(property)
                        ? carrier.ConstructedFrom.Construct([.. carrier.TypeArguments.Take(carrier.TypeArguments.Length - 1), property.Type])
                        : null;
        return fallible is null ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (call, analysis) =>
            Receiver(call) is { Type: INamedTypeSymbol { TypeArguments: [.., var element] } carrier } held && Throws(call, element) && Fallible(carrier)
            && Carried(call, carrier, analysis.CancellationToken) is { } carried && !Proven(call, held, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.s_thrownFailureInLift, call.Syntax.GetLocation(), call.Syntax, carried.ToDisplayString(s_shown), held.Syntax)]
                : [])];
    }
}

public sealed class TriedDisposeRule() : RuleSource(Descriptors.s_triedDispose) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        ImmutableArray<IMethodSymbol> lifts = Members(types.GetOrCreateTypeByMetadataName("LanguageExt.Try"), "lift");
        ImmutableArray<IMethodSymbol> runs = Members(types.GetOrCreateTypeByMetadataName("LanguageExt.TryExtensions"), "Run");
        ImmutableArray<IMethodSymbol> releases = [
            .. Members(compilation.GetSpecialType(SpecialType.System_IDisposable), nameof(IDisposable.Dispose)),
            .. Members(types.GetOrCreateTypeByMetadataName("System.IAsyncDisposable"), "DisposeAsync"),
        ];
        IOperation? Released(IOperation value)
            => Stripped(value) switch {
                IDelegateCreationOperation { Target: IMethodReferenceOperation { Method: var method, Instance: { } instance } } when releases.Any(release => Implements(method, release)) => instance,
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function }
                    when function.Body.Descendants().Where(static step => step is IInvocationOperation or IObjectCreationOperation).ToImmutableArray() is [IInvocationOperation { Instance: { } released } called]
                        && releases.Any(release => Implements(called.TargetMethod, release)) => released,
                _ => null,
            };
        return lifts.IsEmpty || runs.IsEmpty ? [] : [new Rule.Members<IInvocationOperation>([.. runs], (run, _) =>
            Receiver(run) is { } tried && Stripped(tried) is IInvocationOperation { Arguments: [var argument] } lift && Among(lift.TargetMethod, lifts)
            && Released(argument.Value) is { } released
                ? [Diagnostic.Create(Descriptors.s_triedDispose, run.Syntax.GetLocation(), run.Syntax, released.Syntax)]
                : [])];
    }
}

public sealed class QuadraticTraversalRule() : RuleSource(Descriptors.s_quadraticTraversal) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        IAssemblySymbol? owner = package.Seq?.ContainingAssembly;
        ImmutableArray<IMethodSymbol> acquisitions = package.Methods("use");
        Lazy<ImmutableArray<IMethodSymbol>> linear = new(() => [
            .. from assembly in compilation.SourceModule.ReferencedAssemblySymbols.Prepend(compilation.Assembly)
               where owner is not null && !Same(assembly, owner) && assembly.Modules.Any(module => module.ReferencedAssemblySymbols.Contains(owner, SymbolEqualityComparer.Default))
               from type in Types(assembly.GlobalNamespace)
               where type.IsStatic
               from method in type.GetMembers().OfType<IMethodSymbol>()
               where method is { IsStatic: true, Parameters: [{ Type: var items }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: INamedTypeSymbol { TypeArguments: [var produced] } stepped } }] }
                   && Same(items, package.Seq) && Same(stepped, package.IO) && Same(method.ReturnType, package.IO)
                   && method.ReturnType is INamedTypeSymbol { TypeArguments: [INamedTypeSymbol { TypeArguments: [var held] } collected] }
                   && Same(collected, package.Seq) && SymbolEqualityComparer.Default.Equals(produced, held)
               select method,
        ]);
        return package.IO is null ? [] : [new Rule.Members<IInvocationOperation>([.. package.Methods("TraverseM")], (call, _) =>
            Receiver(call) is { } items && Same(items.Type, package.Seq) && call.TargetMethod.TypeArguments.Any(type => Same(type, package.IOModule))
            && (Consumer(call) is { } narrowing && package.Narrowed(narrowing) is { } narrowed && Stripped(narrowed) == call ? narrowing : call) is var site
            && call.Arguments.LastOrDefault()?.Value is { } step
            && (step.DescendantsAndSelf().OfType<IInvocationOperation>().Any(inner => Among(inner.TargetMethod, acquisitions)) ? []
                : linear.Value.SelectMany(method => Edit.Bound(site, Edit.Call(items, method.Name, step))).Take(1).ToImmutableArray()) is var edits
                ? [Edit.Report(
                    Descriptors.s_quadraticTraversal, Named(call), edits, call.Syntax is InvocationExpressionSyntax { Expression: var called } ? called : call.Syntax,
                    linear.Value.Select(static method => $"call `{method.Name}`").FirstOrDefault() ?? "await each step in one loop inside `IO.liftAsync`")]
                : [])];

        static IEnumerable<INamedTypeSymbol> Types(INamespaceSymbol space) => space.GetTypeMembers().Concat(space.GetNamespaceMembers().SelectMany(Types));
    }
}
