using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class OptionHandlers(LanguageExtTypes package) {
    internal LanguageExtTypes Package { get; } = package;

    internal ImmutableArray<INamedTypeSymbol> Results { get; }
        = [.. new[] { package.Fin, package.Option, package.Either, package.Validation, package.Try }.OfType<INamedTypeSymbol>()];

    // --- [FINDINGS]

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Handled(IInvocationOperation call, CancellationToken token)
        => Receiver(call) is { } receiver && call.TargetMethod.ContainingType is { } owner && Among(owner, Results)
        && call.Arguments.Where(argument => argument.Value != receiver).ToImmutableArray() is var handled
        && handled.FirstOrDefault(argument => Identity(argument, token)) is var kept
            ? (Same(owner, Package.Option), owner.TypeArguments[0], handled, kept, handled.FirstOrDefault(argument => argument != kept)) switch {
                (true, var element, [var only], _, _) when Among(call.TargetMethod, Package.Fallbacks) && Empty(only.Value) && Nulled(element, call.Type)
                    && Read(call, receiver, element) is { } read => read,
                (true, var element, { Length: 2 }, not null, { } other) when Among(call.TargetMethod, Package.Matches) && Empty(other.Value) && Nulled(element, call.Type)
                    && Read(call, receiver, element) is { } read => read,
                (_, _, { Length: 2 }, { Parameter: { Name: var named, Type: INamedTypeSymbol handler } }, { Parameter.Type: var accepted } other)
                    when Among(call.TargetMethod, Package.Matches) && handler.DelegateInvokeMethod is { Parameters: [var input] }
                    && SymbolEqualityComparer.Default.Equals(input.Type, call.TargetMethod.ReturnType)
                    && owner.GetMembers().OfType<IMethodSymbol>().Where(member => member is { IsStatic: false, Parameters: [var taken] } && !Same(member, call.TargetMethod)
                        && SymbolEqualityComparer.Default.Equals(taken.Type, accepted)
                            && (SymbolEqualityComparer.IncludeNullability.Equals(member.ReturnType, call.TargetMethod.ReturnType)
                            || (call.TargetMethod.ReturnType.NullableAnnotation is NullableAnnotation.None
                                && SymbolEqualityComparer.Default.Equals(member.ReturnType, call.TargetMethod.ReturnType)))).ToImmutableArray() is [var fit] =>
                    (Descriptors.s_optionHandlerPassed, Edits.Replace(call.Syntax, $"{receiver}.{fit}({other.Value})"),
                        [call.TargetMethod.Name, named, $"{receiver.Syntax}.{fit.Name}({other.Value.Syntax})"]),
                _ => null,
            }
            : null;

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Cast(IConversionOperation cast)
        => cast is { IsImplicit: false, Type: { } target }
        && Stripped(cast.Operand) is IPropertyReferenceOperation { Instance: { } holder, Property.ContainingType.TypeArguments: [var element] } reference
        && Same(reference.Property, Package.Case) && Nulled(element, target)
            ? Read(cast, holder, element)
            : null;

    internal (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Tested(IConditionalOperation conditional, CancellationToken token)
        => conditional is {
            Condition: IPropertyReferenceOperation { Instance: { } tested, Property.ContainingType.TypeArguments: [var element] } test,
            WhenTrue: var present,
            WhenFalse: { } absent,
        }
        && Same(test.Property.ContainingType, Package.Option)
        && ((Among(test.Property, Package.Succeeded) && Unwraps(present, tested, token) && Empty(absent))
            || (Among(test.Property, Package.Failed) && Unwraps(absent, tested, token) && Empty(present)))
        && Nulled(element, conditional.Type)
            ? Read(conditional, tested, element)
            : null;

    // --- [SHAPES]

    private (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? Read(IOperation site, IOperation holder, ITypeSymbol element)
        => (element.IsReferenceType
            ? Package.Unchecked.OfType<IMethodSymbol>().FirstOrDefault(method => method.Parameters is [{ Type: var held }, ..] && Same(held, Package.Option))
            : Package.Nullables.OfType<IMethodSymbol>().FirstOrDefault()) is { } reading
            ? (Descriptors.s_optionHandlerNullable, Edits.Replace(site.Syntax, $"{holder}.{reading}()"), [holder.Syntax, $"{holder.Syntax}.{reading.Name}()"])
            : null;

    private bool Identity(IArgumentOperation argument, CancellationToken token)
        => Stripped(argument.Value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters: [var parameter] } function } when
                (Sole(function.Body) switch {
                    IConversionOperation { OperatorMethod: null, Conversion.IsNullable: true, Operand: IParameterReferenceOperation reference } => reference.Parameter,
                    IParameterReferenceOperation reference => reference.Parameter,
                    _ => null,
                }) is { } returned && Same(returned, parameter) => true,
            IDelegateCreationOperation { Target: IMethodReferenceOperation reference } => Among(reference.Method, Package.Identities),
            { Syntax: ExpressionSyntax expression, SemanticModel: { } model } when argument.Parameter?.Type.TypeKind is TypeKind.Delegate
                => Among(model.GetSymbolInfo(expression, token).Symbol, Package.Identities),
            _ => false,
        };

    private static bool Empty(IOperation value)
        => Stripped(value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Symbol.Parameters.IsEmpty: true } function }
                => Sole(function.Body) is { } returned && Empty(returned),
            IDefaultValueOperation { Type: { IsReferenceType: true } or INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T } }
                or { ConstantValue: { HasValue: true, Value: null } } => true,
            _ => false,
        };

    private static bool Nulled(ITypeSymbol element, ITypeSymbol? produced)
        => element.IsReferenceType ? SymbolEqualityComparer.Default.Equals(produced, element)
        : produced is INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] }
            && SymbolEqualityComparer.Default.Equals(underlying, element);

    private static bool Unwraps(IOperation value, IOperation tested, CancellationToken token)
        => Stripped(value) is IConversionOperation { IsImplicit: false, Operand: var source } && Stable(source, tested, token);

    private static bool Stable(IOperation? first, IOperation? second, CancellationToken token)
        => (first, second) switch {
            (IMemberReferenceOperation one, IMemberReferenceOperation other) when Same(one.Member, other.Member) && one switch {
                IFieldReferenceOperation field => !field.Field.IsVolatile,
                IPropertyReferenceOperation property => property.Property.GetMethod is { } getter && FixedDispatch(getter)
                    && (getter.IsImplicitlyDeclared || (getter.DeclaringSyntaxReferences is { IsEmpty: false } declarations
                        && declarations.All(declared => declared.GetSyntax(token) is AccessorDeclarationSyntax { Body: null, ExpressionBody: null })))
                    && property.Property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property.Property)),
                _ => false,
            } => Stable(one.Instance, other.Instance, token),
            (ILocalReferenceOperation one, ILocalReferenceOperation other) => Same(one.Local, other.Local),
            (IParameterReferenceOperation one, IParameterReferenceOperation other) => Same(one.Parameter, other.Parameter),
            (IInstanceReferenceOperation, IInstanceReferenceOperation) or (null, null) => true,
            _ => false,
        };

}

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ResultLiftRule() : RuleSource(Descriptors.s_resultLift) {
    private readonly record struct Lift(IOperation Operation, SemanticModel Model, INamedTypeSymbol Target, IMethodSymbol Conversion, ExpressionSyntax Value, SyntaxNode Scope);

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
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
                IConversionOperation {
                    IsImplicit: false, Syntax: CastExpressionSyntax cast, OperatorMethod.Parameters: [var operand], Parent: IConditionalOperation or ISwitchExpressionArmOperation,
                } => (operand, cast.Expression),
                _ => default,
            } is ( { } parameter, { } value)
                && (operation.Parent is IConversionOperation { IsImplicit: true } converted ? converted.Type : operation.Type) is INamedTypeSymbol target
                && Among(target, targets)
                && operation.SemanticModel is { } model
                && model.ClassifyConversion(value, target) is { IsImplicit: true, IsUserDefined: true, MethodSymbol: { Parameters: [{ Type: var convertedFrom }] } conversion }
                && SymbolEqualityComparer.Default.Equals(convertedFrom, parameter.Type)
                && !operation.Syntax.ContainsDiagnostics && !Inferred(operation)
                && !Quoted(operation, host)
                && Scope(operation.Syntax) is { } scope
                ? new Lift(operation, model, target, conversion, value, scope)
                : null;
        return targets.IsEmpty ? [] : [new Rule.Body(block => {
            foreach (Lift lift in
                from scope in block.OperationBlocks.SelectMany(static root => root.DescendantsAndSelf())
                    .Where(static operation => operation.Kind is OperationKind.Invocation or OperationKind.ObjectCreation or OperationKind.Conversion)
                    .Select(Candidate).OfType<Lift>()
                    .GroupBy(static candidate => candidate.Scope)
                let lifts = scope.OrderByDescending(static lift => lift.Operation.Syntax.SpanStart).ThenBy(static lift => lift.Operation.Syntax.Span.Length).ToImmutableArray()
                let calls = Calls(lifts[0].Model.GetOperation(scope.Key, block.CancellationToken))
                from lift in Removable(scope.Key, calls, lifts, block.CancellationToken) ?? (lifts is [_] ? [] : lifts.Aggregate(ImmutableArray<Lift>.Empty,
                    (held, next) => Removable(scope.Key, calls, held.Add(next), block.CancellationToken) ?? held))
                select lift)
                block.ReportDiagnostic(Descriptors.s_resultLift.With(
                    lift.Operation.Syntax.GetLocation(), lift.Model, [Edits.Replace(lift.Operation.Syntax, $"{lift.Value}")], block.CancellationToken,
                    lift.Operation.Syntax, lift.Value, lift.Target.ToDisplayString(s_shown)));
        })];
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
                definition.TypeParameters.Any(type => Mentions(held.Type, type)
                    && !definition.Parameters.Any(other => !SymbolEqualityComparer.Default.Equals(other, held) && Mentions(other.Type, type))),
            _ => false,
        };

    private static SyntaxNode? Scope(SyntaxNode node)
        => Chain(node, static held => held.Ancestors()
                .FirstOrDefault(static above => above is AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax or MemberDeclarationSyntax or AttributeSyntax)
                as AnonymousFunctionExpressionSyntax)
            .Last().Ancestors().FirstOrDefault(static held => held is (StatementSyntax and not BlockSyntax)
                or ArrowExpressionClauseSyntax { Parent: not LocalFunctionStatementSyntax }
                or EqualsValueClauseSyntax { Parent: PropertyDeclarationSyntax or ParameterSyntax or VariableDeclaratorSyntax { Parent.Parent: FieldDeclarationSyntax } }
                or MemberDeclarationSyntax or AttributeSyntax) is { } scope and (StatementSyntax or ArrowExpressionClauseSyntax or EqualsValueClauseSyntax)
            ? scope
            : null;

    private static ImmutableArray<Lift>? Removable(
        SyntaxNode scope, ImmutableArray<(SyntaxNode Site, ISymbol? Symbol)> calls, ImmutableArray<Lift> removed, CancellationToken token)
        => removed is [{ Model: var model }, ..]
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
        && speculative.SyntaxTree.GetRoot(token).GetAnnotatedNodes(outer).FirstOrDefault() is { } rebound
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
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<ISymbol> filters = [.. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Where)}"), .. package.Filters];
        ISymbol? runtime = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        ISymbol? display = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<ISymbol> names = host.Members("P:System.Reflection.MemberInfo.Name", "P:System.Type.FullName");
        ISymbol? count = host.Members("P:LanguageExt.Common.Error.Count").FirstOrDefault();
        ISymbol? head = host.Members("P:LanguageExt.Common.Error.Head").FirstOrDefault();
        bool Shown(IInvocationOperation call)
            => Consumer(call) switch {
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } => Stripped(receiver) == call && Overridden(method).Any(held => Same(held, display)),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    => Stripped(receiver) == call && Overridden(property).Any(held => Among(held, names)),
                IInterpolationOperation or IArgumentOperation { Parent: IInvocationOperation { Parent: IInterpolatedStringAppendOperation } } => true,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                _ => false,
            };
        bool Single(IPatternOperation nested)
            => nested.Parent is IPropertySubpatternOperation { Member: IPropertyReferenceOperation { Property: var read }, Parent: IRecursivePatternOperation whole }
            && Overridden(read).Any(held => Same(held, head))
            && whole.PropertySubpatterns.Any(sibling => sibling is {
                Member: IPropertyReferenceOperation { Property: var tally },
                Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 1 } }
            }
                && Overridden(tally).Any(held => Same(held, count)));
        bool IsError(IOperation value) => Same(value.Type, package.Error);
        bool Many(ITypeSymbol? type) => Bases(type).Any(held => Same(held, package.ManyErrors));
        bool Case(ITypeSymbol? type) => !Many(type) && Bases(type).Skip(1).Any(held => Same(held, package.Error));
        bool Accumulated(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Any(nested => Same(nested.InputType, package.Error) && Many(nested.NarrowedType));
        bool CoversAggregate(IOperation? pattern)
            => pattern switch {
                ITypePatternOperation or IDeclarationPatternOperation => Accumulated(pattern),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => CoversAggregate(either.LeftPattern) || CoversAggregate(either.RightPattern),
                _ => false,
            };
        ITypeSymbol? Narrowed(IOperation pattern)
            => pattern.DescendantsAndSelf().OfType<IPatternOperation>().Where(nested => Same(nested.InputType, package.Error) && !Single(nested))
                .Select(static nested => nested.NarrowedType).FirstOrDefault(Case);
        bool Visits(ISymbol member) => Overridden(member).Any(held => Among(held, package.Leaves));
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
                    Ancestor<IAnonymousFunctionOperation>(reference, held => Same(held.Symbol, callback))
                        is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation call } } }
                    && (Visits(call.TargetMethod) || Iterated(Receiver(call))),
                ILocalReferenceOperation reference => Ancestor<IForEachLoopOperation>(reference, loop => loop.Locals.Any(local => Same(local, reference.Local))) is { } loop
                    && Iterated(loop.Collection),
                _ => false,
            };
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation)
            => operation switch {
                IIsTypeOperation test when IsError(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IIsPatternOperation test when IsError(test.Value) && Narrowed(test.Pattern) is { } type && !Accumulated(test.Pattern) => [(test, test.Value, type)],
                IConversionOperation { IsImplicit: false } cast when IsError(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when IsError(instance)
                    && Same(call.TargetMethod, runtime) && !Inside<INameOfOperation>(call) && !Shown(call) => [(call, instance, null)],
                _ when Dispatch(operation) is ( { } subject, var arms) && IsError(subject) =>
                    arms.TakeWhile(arm => !CoversAggregate(arm.Test) || arm.Guard is not (null or { ConstantValue.Value: true }))
                        .Select(static arm => arm.Test).OfType<IPatternOperation>()
                        .Select(pattern => (Site: (IOperation)pattern, Tested: subject, Type: Narrowed(pattern))).Where(static test => test.Type is not null),
                _ => [],
            };
        return package.Leaves.IsEmpty ? [] : [new Rule.Operation(
            [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.SwitchExpression, OperationKind.Switch],
            (operation, analysis) => {
                foreach ((IOperation site, IOperation tested, ITypeSymbol? type) in Tests(operation).Where(test => !Leaf(test.Tested)))
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_errorTypeTest, site.Syntax.GetLocation(), site.Syntax, tested.Syntax, type?.ToDisplayString(s_shown) ?? "E"));
            })];
    }
}

public sealed class ValidationRoundTripRule() : RuleSource(Descriptors.s_validationRoundTrip) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<IMethodSymbol> traversals = package.Methods("Traverse", "TraverseM");
        IOperation? Source(IOperation operation, INamedTypeSymbol? from, INamedTypeSymbol? to)
            => operation is IInvocationOperation call && Same(call.TargetMethod.ContainingAssembly, package.Fin?.ContainingAssembly) && Parameterless(call)
            && Receiver(call) is { } held && Same(held.Type, from) && Same(call.Type, to) ? Stripped(held) : null;
        ImmutableArray<IInvocationOperation>? Hops(IOperation operand, ImmutableArray<IInvocationOperation>? walked)
            => (Stripped(operand), walked) switch {
                (_, null) => null,
                (IInvocationOperation held, { } hops) when Source(held, package.Fin, package.Validation) is not null => hops.Add(held),
                (var held, { } hops) => Source(held, package.Kind, package.Validation) switch {
                    IInvocationOperation lifted when Among(lifted.TargetMethod, package.Applies) && Receiver(lifted) is { } tupled && Stripped(tupled) is ITupleOperation tuple =>
                        tuple.Elements.Aggregate(walked, (prior, element) => Hops(element, prior)),
                    IInvocationOperation lifted when Among(lifted.TargetMethod, traversals)
                        && lifted.Arguments.FirstOrDefault(static argument => argument.Parameter is { Type.TypeKind: TypeKind.Delegate })?.Value is { } mapped
                        && Lambda(mapped) is { } function && Sole(function.Body) is { } returned => Hops(returned, hops),
                    _ => null,
                },
            };
        ImmutableArray<ISymbol> rebound = [.. package.Methods("As"), .. traversals, .. package.Applies];
        return package is { Fin: null } or { Validation: null } or { Kind: null } ? [] : [new Rule.Operation([OperationKind.Invocation], (operation, analysis) => {
            if (operation is IInvocationOperation { SemanticModel: { } model } exit && !Quoted(exit, host) && Source(exit, package.Validation, package.Fin) is { } inner
                && Hops(inner, ImmutableArray<IInvocationOperation>.Empty) is { IsEmpty: false } hops
                && (Source(inner, package.Kind, package.Validation) ?? inner) is IInvocationOperation named) {
                ImmutableArray<object?> shown = [named.TargetMethod.Name, hops[0].TargetMethod.Name, exit.TargetMethod.Name];
                DiagnosticDescriptor rule = Descriptors.s_validationRoundTrip;
                Diagnostic? bare = hops is [var hop] && hop == inner && Receiver(hop)?.Syntax is ParenthesizedExpressionSyntax { Expression: var held }
                    ? rule.Fitted(Named(exit), model, [Edits.Replace(exit.Syntax, $"{held}")], analysis.CancellationToken, shown)
                    : null;
                analysis.ReportDiagnostic(bare ?? rule.With(Named(exit), model, [
                    Edits.Replace(exit.Syntax, $"{inner}") with { Rebound = rebound },
                    .. hops.Select(static call => Edits.Replace(call.Syntax, $"{Receiver(call)!}")),
                ], analysis.CancellationToken, shown));
            }
        })];
    }
}

public sealed class DiscardedValueRule() : RuleSource(Descriptors.s_discardedValue) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<IMethodSymbol> lifts = [
            .. Members(package.IOModule, "pure"), .. Members(LanguageExtTypes.Module(package.Fin), "Succ"), .. package.Somes.OfType<IMethodSymbol>(),
        ];
        ImmutableArray<IMethodSymbol> maps = package.Methods("Map");
        ITypeSymbol? Carried(ITypeSymbol? type)
            => type is INamedTypeSymbol named
                ? named.AllInterfaces.Prepend(named).FirstOrDefault(face => Same(face.OriginalDefinition, package.Kind))?.TypeArguments[1]
                : null;
        bool Discards(IMethodSymbol? method)
            => method is { OriginalDefinition.Parameters: [{ Type: INamedTypeSymbol kept }, { Type: INamedTypeSymbol { TypeArguments: [_, ITypeParameterSymbol] } next }] }
            && Same(method.ContainingAssembly, package.Kind?.ContainingAssembly)
            && Same(kept.OriginalDefinition, package.Kind) && Same(next.OriginalDefinition, package.Kind);
        Diagnostic? Dropped(IBinaryOperation sequence, SemanticModel model, CancellationToken token)
            => Stripped(sequence.LeftOperand) switch {
                IInvocationOperation { Arguments: [{ Value: var lifted }] } call when Among(call.TargetMethod, lifts) && Runtime.Total(lifted)
                    && (!Among(call.TargetMethod, package.Somes) || lifted.Type?.IsValueType is true || lifted.ConstantValue is { HasValue: true, Value: not null })
                    => Descriptors.s_discardedValue.With(
                        call.Syntax.GetLocation(), model, [Edits.Replace(sequence.Syntax, $"{sequence.RightOperand}")], token, call.Syntax, sequence.RightOperand.Syntax),
                IInvocationOperation { Instance: { } source, Arguments: [{ Value: var mapper }] } call when Among(call.TargetMethod, maps)
                    && Lambda(mapper) is { Body: var body } && Sole(body) is { } mapped && Runtime.Total(mapped)
                    => Descriptors.s_discardedValue.With(call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{source}")], token, call.Syntax, source.Syntax),
                _ => null,
            };
        return package.Kind is null ? [] : [new Rule.Operation([OperationKind.Binary], (found, analysis) => {
            if (found is IBinaryOperation { OperatorKind: BinaryOperatorKind.RightShift, OperatorMethod: var method, LeftOperand: var left, SemanticModel: { } model } sequence
                && Discards(method) && !Quoted(sequence, host)
                && Carried(Stripped(left).Type) is { } value && !Same(value, package.Unit) && Dropped(sequence, model, analysis.CancellationToken) is { } finding)
                analysis.ReportDiagnostic(finding);
        })];
    }
}

public sealed class SeqSpreadRule() : RuleSource(Descriptors.s_seqSpread) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        static bool Stepped(IOperation operation, ISymbol held)
            => Ancestor<IOperation>(operation, static step => step is IAnonymousFunctionOperation { Symbol.Parameters.Length: > 1 } or ILoopOperation) switch {
                IAnonymousFunctionOperation { Symbol: { Parameters: var parameters } folder } =>
                    Same(parameters[0], held) && SymbolEqualityComparer.Default.Equals(parameters[0].Type, folder.ReturnType),
                ILoopOperation => held is ILocalSymbol,
                _ => false,
            };
        return package.Seq is not { } seq ? [] : [new Rule.Operation([OperationKind.CollectionExpression], (operation, analysis) => {
            if (operation is ICollectionExpressionOperation { SemanticModel: { } model } collection && Same(collection.Type, seq)
                && collection.Elements.OfType<ISpreadOperation>().ToImmutableArray() is [{ Operand: var spread } copied]
                && collection.Elements.Remove(copied) is { IsEmpty: false } added
                && (collection.Elements[0] == copied || collection.Elements[^1] == copied)
                && SymbolEqualityComparer.Default.Equals(spread.Type, collection.Type) && Variable(Stripped(spread)) is { } held && Stepped(collection, held)
                && !Quoted(collection, host)
                && (held is IParameterSymbol || (Consumer(collection) is ISimpleAssignmentOperation { Target: ILocalReferenceOperation target } && Same(target.Local, held))))
                analysis.ReportDiagnostic(Descriptors.s_seqSpread.With(
                    collection.Syntax.GetLocation(), model,
                    (collection.Elements[0] == copied, package.Add, package.Cons, added) switch {
                        (true, { } grown, _, _) => [Edits.Replace(collection.Syntax, $"{spread}.{grown}({added:).Add(})")],
                        (false, _, { } prepended, [var item]) => [Edits.Replace(collection.Syntax, $"{item}.{prepended}({spread})")],
                        _ => [],
                    },
                    analysis.CancellationToken, collection.Syntax, held.Name, added[0].Syntax));
        })];
    }
}

public sealed class RedundantNarrowingRule() : RuleSource(Descriptors.s_redundantNarrowing) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Table(static held => new LanguageExtTypes(held)) is { Kind: { } kind } package
            ? [new Rule.Operation([OperationKind.Invocation, OperationKind.Unary, OperationKind.Binary], (operation, analysis) => {
                if (package.Narrowed(operation) is IConversionOperation { IsImplicit: true, Type: var trait, Operand: { Type: { } held } narrowed }
                    && Same(trait, kind) && !Quoted(operation, host) && SymbolEqualityComparer.Default.Equals(held, operation.Type) && operation.SemanticModel is { } model)
                    analysis.ReportDiagnostic(Descriptors.s_redundantNarrowing.With(
                        Named(operation), model, [Edits.Replace(operation.Syntax, $"{narrowed}")], analysis.CancellationToken,
                        operation.Syntax, held.ToDisplayString(s_shown), narrowed.Syntax));
            })]
            : [];
}

public sealed class OptionHandlerRule() : RuleSource(Descriptors.s_optionHandlerPassed, Descriptors.s_optionHandlerNullable) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        OptionHandlers handlers = host.Table(static held => new OptionHandlers(held.Table(static package => new LanguageExtTypes(package))));
        void Report(IOperation operation, (DiagnosticDescriptor Rule, Edit Edit, ImmutableArray<object?> Arguments)? found, OperationAnalysisContext analysis) {
            if (found is { } held && !Quoted(operation, host) && operation.SemanticModel is { } model)
                analysis.ReportDiagnostic(held.Rule.With(operation.Syntax.GetLocation(), model, [held.Edit], analysis.CancellationToken, held.Arguments));
        }

        return handlers.Results.IsEmpty ? [] : [
            new Rule.Call([.. handlers.Package.Matches, .. handlers.Package.Fallbacks], (operation, analysis)
                => Report(operation, operation is IInvocationOperation call ? handlers.Handled(call, analysis.CancellationToken) : null, analysis)),
            new Rule.Operation([OperationKind.Conversion, OperationKind.Conditional], (operation, analysis)
                => Report(operation, operation switch {
                    IConversionOperation cast => handlers.Cast(cast),
                    IConditionalOperation conditional => handlers.Tested(conditional, analysis.CancellationToken),
                    _ => null,
                }, analysis)),
        ];
    }
}

public sealed class MapFlattenRule() : RuleSource(Descriptors.s_mapFlatten) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        (ImmutableArray<IMethodSymbol> maps, ImmutableArray<IMethodSymbol> flattens) = (package.Methods("Map"), package.Methods("Flatten"));
        ImmutableArray<IMethodSymbol> binds = package.Methods("Bind");
        return maps.IsEmpty || flattens.IsEmpty || binds.IsEmpty ? [] : [new Rule.Call([.. flattens], (operation, analysis) => {
            if (operation is IInvocationOperation { SemanticModel: { } model } flatten && Parameterless(flatten) && Receiver(flatten) is { } receiver
                && Stripped(receiver) is IInvocationOperation map && Among(map.TargetMethod, maps) && Receiver(map) is { } source
                && map.Arguments.Where(argument => argument.Value != source).ToImmutableArray()
                    is [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: 1 }, Value.Syntax: ExpressionSyntax step }]
                && source.Syntax is ExpressionSyntax held && !Quoted(flatten, host))
                analysis.ReportDiagnostic(model.GetSpeculativeSymbolInfo(flatten.Syntax.SpanStart, SyntaxFactory.InvocationExpression(
                    SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression,
                        SyntaxFactory.ParenthesizedExpression(held), SyntaxFactory.IdentifierName(binds[0].Name)),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(step)))),
                    SpeculativeBindingOption.BindAsExpression).Symbol is IMethodSymbol bind
                && Among(bind, binds) && SymbolEqualityComparer.IncludeNullability.Equals(bind.ReturnType, flatten.Type)
                    ? Descriptors.s_mapFlatten.With(
                        flatten.Syntax.GetLocation(), model, [Edits.Replace(flatten.Syntax, $"{source}.{bind}({step})")], analysis.CancellationToken, flatten.Syntax)
                    : Diagnostic.Create(Descriptors.s_mapFlatten, flatten.Syntax.GetLocation(), flatten.Syntax));
        })];
    }
}

public sealed class ErrorMessageMatchRule() : RuleSource(Descriptors.s_errorMessageMatch) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        INamedTypeSymbol text = host.Compilation.GetSpecialType(SpecialType.System_String);
        ImmutableArray<ISymbol> messages = [.. package.Failures.SelectMany(static root => root.GetMembers(nameof(Exception.Message))).OfType<IPropertySymbol>()];
        ISymbol? rendered = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<IMethodSymbol> transforms = Members(text,
            nameof(string.Trim), nameof(string.TrimStart), nameof(string.TrimEnd), nameof(string.ToLower), nameof(string.ToLowerInvariant), nameof(string.ToUpper),
            nameof(string.ToUpperInvariant), nameof(string.Normalize), nameof(string.Substring));
        ImmutableArray<IMethodSymbol> searches = [
            .. Members(text,
                nameof(string.Contains), nameof(string.StartsWith), nameof(string.EndsWith), nameof(string.Equals), nameof(string.IndexOf), nameof(string.LastIndexOf),
                nameof(string.IndexOfAny), nameof(string.CompareTo), nameof(string.Compare), nameof(string.CompareOrdinal)),
            .. Members(host.Type(typeof(Regex)), nameof(Regex.IsMatch), nameof(Regex.Match), nameof(Regex.Matches)),
            .. Members(host.Type("T:System.MemoryExtensions"), "Contains", "StartsWith", "EndsWith", "Equals", "SequenceEqual", "IndexOf"),
        ];
        IOperation? Transformed(IOperation held)
            => held is IInvocationOperation { Instance: { } inner } call && Among(call.TargetMethod, transforms) ? inner : null;
        IOperation? Message(IEnumerable<IOperation> values, Flow flow)
            => Reached(values.SelectMany(value => flow.Origins(value, Transformed)), origin => origin is IInterpolatedStringOperation interpolated
                ? interpolated.Parts.OfType<IInterpolationOperation>().SelectMany(part => flow.Origins(part.Expression, Transformed))
                : [])
                .Select(origin => origin switch {
                    IPropertyReferenceOperation { Instance: { } failure } reference when Overridden(reference.Property).Any(held => Among(held, messages)) => failure,
                    IInvocationOperation { Arguments.IsEmpty: true, Instance: { } failure } call
                        when package.Failure(failure.Type) && Overridden(call.TargetMethod).Any(held => Same(held, rendered)) => failure,
                    _ => null,
                })
                .FirstOrDefault(static found => found is not null);
        static bool Literal(IOperation value) => Stripped(value).ConstantValue.Value is string;
        static bool Textual(IOperation pattern)
            => Literal(pattern) || pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Literal(constant.Value));
        return [new Rule.Operation(
            [OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                IEnumerable<IOperation>? values = operation switch {
                    IBinaryOperation {
                        OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                        LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
                    } binary when !Null(Stripped(binary.LeftOperand)) && !Null(Stripped(binary.RightOperand)) =>
                        [binary.LeftOperand, binary.RightOperand],
                    IInvocationOperation call when Among(call.TargetMethod, searches) =>
                        (call.Instance is { } instance ? [instance] : Enumerable.Empty<IOperation>()).Concat(call.Arguments.Select(static argument => argument.Value)),
                    IIsPatternOperation { Pattern: var pattern, Value: var tested } when Textual(pattern) => [tested],
                    _ when Dispatch(operation) is ({ } tested, var arms) && arms.Any(static arm => arm.Test is { } test && Textual(test)) => [tested],
                    _ => null,
                };
                if (values is not null && Message(values, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } failure)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_errorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax));
            })];
    }
}

public sealed class ErrorMessageTemplateRule() : RuleSource(Descriptors.s_errorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"(?<=(?<!\{)\{)[^{}]+(?=\}(?!\}))", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ImmutableArray<INamedTypeSymbol> roots = [.. new[] { package.Expected, package.Exceptional }.OfType<INamedTypeSymbol>()];
        ConcurrentDictionary<IParameterSymbol, bool> messages = new(SymbolEqualityComparer.Default);
        IEnumerable<IParameterSymbol> Forwarded(IParameterSymbol parameter, CancellationToken cancellation)
            => from reference in parameter.ContainingSymbol.DeclaringSyntaxReferences
               let model = host.Compilation.GetSemanticModel(reference.SyntaxTree)
               from argument in reference.GetSyntax(cancellation) switch {
                   ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer.ArgumentList.Arguments.AsEnumerable(),
                   TypeDeclarationSyntax { BaseList: { } bases } => bases.Types.OfType<PrimaryConstructorBaseTypeSyntax>().SelectMany(static type => type.ArgumentList.Arguments),
                   _ => [],
               }
               let passed = model.GetOperation(argument, cancellation) as IArgumentOperation
               where passed?.Parameter is not null && Same(Variable(Stripped(passed.Value)), parameter)
               select passed!.Parameter!;
        bool Message(IParameterSymbol parameter, CancellationToken cancellation)
            => messages.GetOrAdd(parameter, input => Reached<IParameterSymbol>([input], held => Forwarded(held, cancellation), SymbolEqualityComparer.Default)
                .Any(held => Among(held.ContainingType, roots) || Among(held.ContainingSymbol, package.Errors)));
        void Report(IOperation operation, OperationAnalysisContext analysis) {
            foreach (IOperation literal in
                from argument in operation switch {
                    IInvocationOperation call => call.Arguments,
                    IObjectCreationOperation creation => creation.Arguments,
                    _ => [],
                }
                where argument.Parameter is { Type.SpecialType: SpecialType.System_String }
                select (Argument: argument, Value: Stripped(argument.Value)) into supplied
                where supplied.Value is ILiteralOperation { ConstantValue: { HasValue: true, Value: string written } }
                    && s_placeholder.Matches(written).Cast<Match>().Any(static match => SyntaxFacts.IsValidIdentifier(match.Value.Split([':', ','], count: 2)[0]))
                    && Message(supplied.Argument.Parameter!, analysis.CancellationToken)
                select supplied.Value)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_errorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax));
        }

        return package.Errors.IsEmpty ? [] : [
            new Rule.Call([.. package.Errors, .. roots.SelectMany(static root => root.InstanceConstructors)], Report),
            new Rule.Operation([OperationKind.ObjectCreation], (operation, analysis) => {
                if (operation is IObjectCreationOperation { Constructor.ContainingType: var made }
                    && !Among(made, roots) && roots.Any(root => Derives(made, root)))
                    Report(operation, analysis);
            }),
        ];
    }
}

public sealed class OptionalFailureFieldRule() : RuleSource(Descriptors.s_optionalFailureField) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        bool Optional(ITypeSymbol? type)
            => type switch {
                { IsReferenceType: true, NullableAnnotation: NullableAnnotation.Annotated } annotated => package.Failure(annotated),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Option) => package.Failure(element),
                INamedTypeSymbol { TypeArguments: [var element] } named when Same(named, package.Fin) => Same(element, package.Unit),
                INamedTypeSymbol { TypeArguments: [var left, var right] } named when Same(named, package.Either) || Same(named, package.Validation) =>
                    package.Failure(left) && Same(right, package.Unit),
                _ => false,
            };
        static bool Stored(ISymbol member)
            => member is IFieldSymbol { IsReadOnly: true, IsStatic: false }
            || (member is IPropertySymbol { IsStatic: false, IsIndexer: false, GetMethod: { } getter, SetMethod: null } property && FixedDispatch(getter)
                && property.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, property)));
        ConcurrentDictionary<IParameterSymbol, ImmutableArray<ISymbol>> storage = new(SymbolEqualityComparer.Default);
        IEnumerable<ISymbol> StoredInputs(IParameterSymbol input, CancellationToken cancellation)
            => storage.GetOrAdd(input, parameter => [
                .. from member in parameter.ContainingType.GetMembers()
                   where Stored(member)
                   from reference in member.DeclaringSyntaxReferences
                   let initializer = reference.GetSyntax(cancellation) switch {
                       VariableDeclaratorSyntax field => field.Initializer,
                       PropertyDeclarationSyntax property => property.Initializer,
                       _ => null,
                   }
                   where initializer is not null && host.Compilation.GetSemanticModel(reference.SyntaxTree).GetOperation(initializer.Value, cancellation) is { } value
                       && Same(Variable(Stripped(value)), parameter)
                   select member,
            ]);
        static IOperation Unnegated(IOperation value)
            => Stripped(value) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var inner } => Stripped(inner),
                var held => held,
            };
        IOperation? Tested(IOperation value)
            => Unnegated(value) switch {
                IPropertyReferenceOperation test when Among(test.Property, package.Succeeded) || Among(test.Property, package.Failed) => test.Instance,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when Null(test.RightOperand) =>
                    Stripped(test.LeftOperand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: null } test when Null(test.LeftOperand) =>
                    Stripped(test.RightOperand),
                IIsPatternOperation { Pattern: IConstantPatternOperation nil, Value: var operand } when Null(nil.Value) => Stripped(operand),
                IIsPatternOperation { Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation nil }, Value: var operand } when Null(nil.Value) => Stripped(operand),
                _ => null,
            };
        bool? Present(IOperation value)
            => Stripped(value) switch {
                var held when Null(held) => false,
                IDefaultValueOperation held when Same(held.Type, package.Option) => false,
                IFieldReferenceOperation field when Among(field.Field, package.Nones) => false,
                IConversionOperation { Operand: IFieldReferenceOperation field, OperatorMethod.ContainingType: var owner }
                    when Same(owner, package.Option) && Among(field.Field, package.Nones) => false,
                IInvocationOperation call when Among(call.TargetMethod, package.Somes) => true,
                IObjectCreationOperation made when package.Failure(made.Type) => true,
                _ => null,
            };
        static (ISymbol Target, IOperation Value)? Assignment(IOperation operation)
            => operation switch {
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value
                } => (member, Stripped(value)),
                IFieldInitializerOperation { InitializedFields: [var field], Value: var value } => (field, Stripped(value)),
                IPropertyInitializerOperation { InitializedProperties: [var property], Value: var value } => (property, Stripped(value)),
                _ => null,
            };
        ISymbol? Source(IOperation operation, CancellationToken cancellation)
            => operation switch {
                IMemberReferenceOperation { Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } read
                    when Stored(read.Member) => read.Member,
                IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.Constructor } } input
                    => StoredInputs(input.Parameter, cancellation).FirstOrDefault(),
                _ => null,
            };
        return [new Rule.Operation([OperationKind.SimpleAssignment, OperationKind.FieldInitializer, OperationKind.PropertyInitializer], (operation, analysis) => {
            if (Assignment(operation) is ({ } target, var value) && Stored(target)
                && (Typed(target), value) switch {
                    ({ SpecialType: SpecialType.System_Boolean }, _) when Tested(value) is { } tested && Optional(tested.Type)
                        => (Source(tested, analysis.CancellationToken), target),
                    (var type, IConditionalOperation { WhenFalse: { } otherwise } choice) when Optional(type)
                        && (Present(choice.WhenTrue), Present(otherwise)) is (true, false) or (false, true)
                        && Unnegated(choice.Condition) is { Type.SpecialType: SpecialType.System_Boolean } test
                        => (target, Source(test, analysis.CancellationToken)),
                    _ => default,
                } is ({ } member, { } flag))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_optionalFailureField, operation.Syntax.GetLocation(), member.Name, flag.Name));
        })];
    }
}
