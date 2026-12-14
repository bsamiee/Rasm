using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Globalization;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class TypeNameTextRule() : RuleSource(Descriptors.s_typeNameText) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? type = types.GetOrCreateTypeByMetadataName("System.Type");
        ControlFlow flow = ControlFlow.For(compilation);
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<INamedTypeSymbol> rendered = [.. new[] { types.GetOrCreateTypeByMetadataName("System.Exception"), package.Error }.OfType<INamedTypeSymbol>()];
        ImmutableArray<IMethodSymbol> failures = package.Methods("ToFin", "ToValidation", "ToEither", "Fail", "fail", "guard", "guardnot");
        ImmutableArray<ISymbol> names = [
            .. Bases(type).OfType<INamedTypeSymbol>().SelectMany(static owner => owner.GetMembers()).Where(static member => member is IPropertySymbol { Name: nameof(Type.Name) or nameof(Type.FullName) or nameof(Type.AssemblyQualifiedName) }),
            .. Members(type, nameof(ToString)).Where(static method => method.Parameters.IsEmpty),
        ];
        ImmutableArray<IMethodSymbol> transforms = Members(compilation.GetSpecialType(SpecialType.System_String), nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.Trim), nameof(string.TrimEnd), nameof(string.TrimStart));
        bool Rendered(ITypeSymbol made) => !Sourced(made) || rendered.Any(root => Derives(made, root))
            || made.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion => conversion.Parameters is { Length: 1 } held && held[0].Type.SpecialType is SpecialType.System_String);
        bool Failure(IOperation value) => Inside<IThrowOperation>(value) || Ancestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation call && Among(call.TargetMethod, failures)) is not null;
        bool Typed(IOperation? receiver) => receiver is not null && type is not null && Derives(Stripped(receiver).Type, type);
        IEnumerable<ControlFlow.Value> Reads(ISymbol symbol, ControlFlow.Value at, Func<ISymbol, ImmutableArray<IOperation>> bodies, CancellationToken token) {
            ImmutableArray<IOperation> uses = [.. (symbol is IParameterSymbol parameter ? bodies(parameter.ContainingSymbol) : [Root(at.Operation)])
                .SelectMany(root => References(root, symbol.OriginalDefinition)).Distinct()];
            bool unchanged = !uses.Any(static used => Written(used) || used.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } });
            return from used in uses
                   where !Written(used)
                   from reading in flow.Evaluations(used, token)
                   from definition in flow.Values(reading, token)
                   where !definition.HasValue
                   ? unchanged || (symbol is IParameterSymbol captured
                       && (Ancestor<IOperation>(used, static owner => owner is IAnonymousFunctionOperation or ILocalFunctionOperation) is not { } function
                           || (function is IAnonymousFunctionOperation lambda && Same(lambda.Symbol, captured.ContainingSymbol))
                           || (function is ILocalFunctionOperation local && Same(local.Symbol, captured.ContainingSymbol))))
                   : symbol is ILocalSymbol && definition.Value.Originates(at, token)
                   select reading;
        }

        IEnumerable<INamedTypeSymbol> Stored(IOperation source, Func<ISymbol, ImmutableArray<IOperation>> bodies, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, INamedTypeSymbol?>(flow.Evaluations(source, token), current => Consumer(current.Operation) switch {
                IArgumentOperation { Parent: IObjectCreationOperation { Type: INamedTypeSymbol created } } when !Rendered(created) && !Failure(current.Operation) => ([], [created]),
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation, Parent: IObjectOrCollectionInitializerOperation { Parent.Type: INamedTypeSymbol created } } when !Rendered(created) && !Failure(current.Operation) => ([], [created]),
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: { IsStatic: false, ContainingType: { IsRecord: true } record } stored } }
                    when (stored is IFieldSymbol || record.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, stored)))
                        && !Rendered(record) && !Failure(current.Operation) => ([], [record]),
                IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declarator } => (Reads(declarator.Symbol, current, bodies, token), []),
                ISimpleAssignmentOperation { Target: ILocalReferenceOperation local } => (Reads(local.Local, current, bodies, token), []),
                IArgumentOperation { Parameter: { } parameter, Parent: IInvocationOperation call } when !Failure(current.Operation) && !Rendered(call.TargetMethod.ReturnType) => (Reads(parameter, current.With(call), bodies, token), []),
                IInvocationOperation { TargetMethod.ReducedFrom: { } method } call when call.Instance == current.Operation => (Reads(method.Parameters[0], current.With(call), bodies, token), []),
                IInvocationOperation call when Among(call.TargetMethod, transforms) => ([current.With(call)], []),
                IConditionalAccessOperation conditional when conditional.WhenNotNull == current.Operation || (conditional.WhenNotNull is IInvocationOperation call && Among(call.TargetMethod, transforms)) => ([current.With(conditional)], []),
                (ICoalesceOperation or IConditionalOperation or IInterpolationOperation or IInterpolatedStringOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, Type.SpecialType: SpecialType.System_String }) and var parent => ([current.With(parent)], []),
                _ => ([], []),
            }, depthFirst: true, token).OfType<INamedTypeSymbol>();
        return [new Rule.Census<IOperation>(
            [OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.NameOf],
            (operation, analysis) => operation switch {
                IPropertyReferenceOperation property => Typed(property.Instance) && Overridden(property.Property).Any(member => Among(member, names)),
                IInvocationOperation call => Typed(call.Instance) && Overridden(call.TargetMethod).Any(member => Among(member, names)),
                INameOfOperation named => named.SemanticModel?.GetSymbolInfo(named.Argument.Syntax, analysis.CancellationToken).Symbol is ITypeParameterSymbol,
                _ => false,
            } ? [(analysis.ContainingSymbol, operation)] : [],
            static _ => [],
            (ledger, end) =>
                from source in ledger.Seen.Values.SelectMany(static held => held)
                from made in Stored(source, ledger.Bodies, end.CancellationToken).Take(1)
                select Diagnostic.Create(Descriptors.s_typeNameText, source.Syntax.GetLocation(), source.Syntax, made.Name))];
    }
}

public sealed class SentinelRule() : RuleSource(Descriptors.s_sentinel, Descriptors.s_sentinelRecord) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ControlFlow flow = ControlFlow.For(compilation);
        ConcurrentDictionary<INamedTypeSymbol, bool> data = new(SymbolEqualityComparer.Default);
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        INamedTypeSymbol? option = package.Option;
        Generated generated = Generated.For(compilation);
        ImmutableArray<ISymbol> missingTypes = Declared(compilation, "T:System.Guid", "T:System.DateTime", "T:System.DateTimeOffset");
        ImmutableArray<ISymbol> missingValues = Declared(compilation,
            "F:System.Guid.Empty", "F:System.DateTime.MinValue", "F:System.DateTimeOffset.MinValue");
        ImmutableArray<ISymbol> nan = Declared(compilation, "F:System.Double.NaN", "F:System.Single.NaN");
        INamedTypeSymbol text = compilation.GetSpecialType(SpecialType.System_String);
        ISymbol? empty = Declared(compilation, "F:System.String.Empty").FirstOrDefault();
        ISymbol? length = Declared(compilation, "P:System.String.Length").FirstOrDefault();
        ImmutableArray<IMethodSymbol> emptyTests = Members(text, nameof(string.IsNullOrEmpty), nameof(string.IsNullOrWhiteSpace));
        ImmutableArray<ISymbol> noneValues = Declared(compilation, "F:LanguageExt.Prelude.None", "F:LanguageExt.Option`1.None");
        ImmutableArray<IMethodSymbol> some = Members(package.Prelude, "Some");
        ImmutableArray<ISymbol> callers = Declared(compilation,
            "T:System.Runtime.CompilerServices.CallerArgumentExpressionAttribute", "T:System.Runtime.CompilerServices.CallerMemberNameAttribute", "T:System.Runtime.CompilerServices.CallerFilePathAttribute");
        ImmutableArray<IParameterSymbol> fallbacks = [
            .. Members(option, "IfNone").SelectMany(static method => method.Parameters),
            .. Members(option, "Match").SelectMany(static method => method.Parameters).Where(static parameter => parameter.Type is not INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: > 0 }),
        ];
        bool Data(INamedTypeSymbol made) => data.GetOrAdd(made, held => held.IsRecord || Containers(held.ContainingType).OfType<INamedTypeSymbol>().Any(generated.RegularUnion));
        bool Empty(IOperation value) => Stripped(value) switch {
            { ConstantValue: { HasValue: true, Value: "" } } => true,
            IFieldReferenceOperation reference => Same(reference.Field, empty),
            _ => false,
        };
        static ISymbol? Compared(IOperation value) => Stripped(value) is IMemberReferenceOperation reference ? reference.Member : null;
        ISymbol? Tested(IOperation operation)
            => operation switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary when Empty(binary.RightOperand) => Compared(binary.LeftOperand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } binary when Empty(binary.LeftOperand) => Compared(binary.RightOperand),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, RightOperand.ConstantValue: { HasValue: true, Value: 0 } }
                    when Same(measured, length) => Compared(instance),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, RightOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, LeftOperand.ConstantValue: { HasValue: true, Value: 0 } }
                    when Same(measured, length) => Compared(instance),
                IInvocationOperation call when Among(call.TargetMethod, emptyTests) => Compared(call.Arguments[0].Value),
                IIsPatternOperation {
                    Value: IPropertyReferenceOperation { Property: var measured, Instance: { } instance },
                    Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } }
                        or INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } } }
                        or IRelationalPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } },
                } when Same(measured, length) => Compared(instance),
                IIsPatternOperation { Pattern: IConstantPatternOperation constant, Value: var tested } when Empty(constant.Value) => Compared(tested),
                IPropertySubpatternOperation { Pattern: IConstantPatternOperation constant, Member: IMemberReferenceOperation reference } when Empty(constant.Value) => reference.Member,
                _ => null,
            };
        bool Yielded(IOperation value) => Empty(value) || (Lambda(value) is { } function && Sole(function.Body) is { } returned && Empty(returned));
        bool Spliced(IOperation value) {
            bool Conjoined(IOperation use)
                => Chain(use.Parent, static held => held.Parent)
                    .FirstOrDefault(static held => held is not (IConversionOperation { OperatorMethod: null } or IConditionalOperation or IParenthesizedOperation))
                    switch {
                        IInterpolationOperation { Parent: IInterpolatedStringOperation { Type.SpecialType: SpecialType.System_String } }
                            or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                        IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { Name: nameof(string.Concat), Parameters.Length: > 1 } concat } }
                            => Same(concat.ContainingType, text),
                        _ => false,
                    };
            return Conjoined(value)
                || (Consumer(value) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                    && References(value, local).OfType<ILocalReferenceOperation>().All(Conjoined));
        }

        static bool Converted(IOperation value, IOperation? receiver)
            => value.Parent is IReturnOperation { Parent: IBlockOperation { Operations.Length: 1, Parent: IMethodBodyOperation } }
            && receiver is not null && Stripped(receiver) is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { Parameters.Length: 1 } };
        bool DecodedDefault(IParameterInitializerOperation initializer, ImmutableArray<IOperation> blocks) {
            IParameterSymbol parameter = initializer.Parameter;
            IOperation defaultValue = initializer.Value;
            bool Reads(IOperation value) => Same(Variable(Stripped(value)), parameter);
            bool Defaulted(IOperation compared) => SymbolEqualityComparer.Default.Equals(compared.Type, defaultValue.Type)
                && (compared.ConstantValue is { HasValue: true, Value: var actual } && defaultValue.ConstantValue is { HasValue: true, Value: var expected }
                    ? Equals(actual, expected)
                    : (Stripped(compared), Stripped(defaultValue)) is (IDefaultValueOperation, IDefaultValueOperation));
            bool? AbsentWhen(IOperation condition) => Stripped(condition) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } test
                    when (test.OperatorMethod is null || Among(test.OperatorMethod.ContainingType, missingTypes))
                    && defaultValue.ConstantValue is not { HasValue: true, Value: double.NaN or float.NaN }
                    && ((Reads(test.LeftOperand) && Defaulted(test.RightOperand)) || (Reads(test.RightOperand) && Defaulted(test.LeftOperand))) =>
                    test.OperatorKind is BinaryOperatorKind.Equals,
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation constant } when Reads(value) && Defaulted(constant.Value) => true,
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, emptyTests) && Reads(argument.Value) && Empty(defaultValue) => true,
                _ => null,
            };
            bool Missing(IOperation value) => value.ConstantValue is { HasValue: true, Value: null }
                || (Same(value.Type, option) && Stripped(value) switch {
                    IDefaultValueOperation => true,
                    IConversionOperation { Operand: IMemberReferenceOperation reference } => Among(reference.Member, noneValues),
                    IMemberReferenceOperation reference => Among(reference.Member, noneValues),
                    _ => false,
                });
            bool Held(IOperation value) => Reads(value) || (Same(value.Type, option) && Stripped(value) switch {
                IConversionOperation { Operand: var source, OperatorMethod.ContainingType: var owner } when Same(owner, option) => Reads(source),
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, some) => Reads(argument.Value),
                _ => false,
            });
            IEnumerable<IOperation> body = blocks.Where(static root => root is not (IAttributeOperation or IParameterInitializerOperation)).SelectMany(static root => root.DescendantsAndSelf());
            return body.OfType<IConditionalOperation>().Any(conditional =>
                Extent(conditional) == Root(conditional)
                && conditional.WhenFalse is { } alternative
                && AbsentWhen(conditional.Condition) is { } absent
                && Missing(absent ? conditional.WhenTrue : alternative)
                && Held(absent ? alternative : conditional.WhenTrue))
                && !body.OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter, parameter)
                    && (Written(reference) || reference.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } }));
        }

        ConcurrentDictionary<IParameterSymbol, ImmutableArray<ISymbol>> members = new(SymbolEqualityComparer.Default);
        ImmutableArray<ISymbol> MembersOf(IParameterSymbol parameter, Func<ISymbol, ImmutableArray<IOperation>> bodies)
            => members.GetOrAdd(parameter.OriginalDefinition, held => [
                .. held.ContainingType.GetMembers().Where(member => member is IFieldSymbol or IPropertySymbol && (
                    member.DeclaringSyntaxReferences.Any(declared => held.DeclaringSyntaxReferences.Any(own => own.SyntaxTree == declared.SyntaxTree && own.Span == declared.Span))
                    || bodies(member).Any(initializer => Stripped(initializer) is IParameterReferenceOperation read && Same(read.Parameter, held)))),
                .. bodies(held.ContainingSymbol).SelectMany(static body => body.DescendantsAndSelf()).OfType<ISimpleAssignmentOperation>()
                    .Where(assignment => assignment.Target is IMemberReferenceOperation && Stripped(assignment.Value) is IParameterReferenceOperation read && Same(read.Parameter, held))
                    .Select(static assignment => ((IMemberReferenceOperation)assignment.Target).Member),
            ]);
        IOperation? Absent(IOperation source, ISymbol? member, Ledger<IOperation> ledger, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, IOperation>([ControlFlow.At(source)], current => Stripped(current.Operation) switch {
                var value when (Empty(value) && ((member is IParameterSymbol parameter && MembersOf(parameter, ledger.Bodies).Any(held => ledger.Seen.ContainsKey(held.OriginalDefinition)))
                        || (member is not (null or IParameterSymbol) && ledger.Seen.ContainsKey(member.OriginalDefinition))))
                    || (value is IMemberReferenceOperation sentinel && (Among(sentinel.Member, missingValues)
                        || (Among(sentinel.Member, nan) && Consumer(value) is ICoalesceOperation { WhenNull: var fallback } && Stripped(fallback) == value)))
                    || (value is IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null } && Among(value.Type, missingTypes)) => ([], [value]),
                (ILocalReferenceOperation or IFlowCaptureReferenceOperation) and var value => (flow.Values(current.With(value), token)
                    .Where(static definition => definition.HasValue).Select(static definition => definition.Value), []),
                IMemberReferenceOperation reference => (ledger.Bodies(reference.Member).Select(ControlFlow.At), []),
                ICoalesceOperation coalesce => ([current.With(coalesce.WhenNull)], []),
                IConditionalOperation { WhenFalse: { } alternative } conditional => ([current.With(conditional.WhenTrue), current.With(alternative)], []),
                ISwitchExpressionOperation expression => (expression.Arms.Select(arm => current.With(arm.Value)), []),
                IInvocationOperation call => (call.Arguments.Where(argument => Among(argument.Parameter, fallbacks)).Select(argument => current.With(argument.Value)), []),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } when current.Operation.Parent is IArgumentOperation argument && Among(argument.Parameter, fallbacks) => ([ControlFlow.At(function.Body)], []),
                IBlockOperation body when Sole(body) is { } returned => ([current.With(returned)], []),
                _ => ([], []),
            }, depthFirst: true, token).FirstOrDefault();
        return [
            new Rule.Operations<IOperation>([OperationKind.Coalesce, OperationKind.Invocation], (value, _) => value switch {
                ICoalesceOperation coalesce when Empty(coalesce.WhenNull) && !Spliced(coalesce) && !Converted(coalesce, coalesce.Value) =>
                    [Diagnostic.Create(Descriptors.s_sentinel, coalesce.Syntax.GetLocation(), coalesce.Syntax, coalesce.WhenNull.Syntax)],
                IInvocationOperation call when call.Arguments.FirstOrDefault(argument => Among(argument.Parameter, fallbacks) && Yielded(argument.Value)) is { } absent
                    && !Spliced(call) && !Converted(call, Receiver(call)) =>
                    [Diagnostic.Create(Descriptors.s_sentinel, call.Syntax.GetLocation(), call.Syntax, absent.Value.Syntax)],
                _ => [],
            }),
            new BlockRule(block =>
                from initializer in block.OperationBlocks.OfType<IParameterInitializerOperation>()
                let parameter = initializer.Parameter
                where parameter.ContainingSymbol is IMethodSymbol { IsOverride: false, ExplicitInterfaceImplementations.IsEmpty: true }
                    && initializer.Value.ConstantValue is not { HasValue: true, Value: null }
                    && !Same(parameter.Type, option)
                    && !parameter.GetAttributes().Any(attribute => Among(attribute.AttributeClass, callers))
                    && DecodedDefault(initializer, block.OperationBlocks)
                select Diagnostic.Create(Descriptors.s_sentinel, parameter.Locations.FirstOrDefault(), parameter.ContainingSymbol.Name, initializer.Value.Syntax)),
            new Rule.Census<IOperation>(
                [OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.PropertySubpattern, OperationKind.ObjectCreation, OperationKind.With],
                (operation, _) => operation switch {
                    IObjectCreationOperation or IWithOperation when operation.Type is INamedTypeSymbol made && Data(made) => [(made, operation)],
                    _ when Tested(operation) is { } member => [(member.OriginalDefinition, operation)],
                    _ => [],
                },
                static _ => [],
                (ledger, end) =>
                    from site in ledger.Seen.Values.SelectMany(static held => held).Where(static held => held is IObjectCreationOperation or IWithOperation)
                    let values = site.ChildOperations.OfType<IArgumentOperation>().Where(static argument => !argument.IsImplicit).Select(static argument => (argument.Value, Member: (ISymbol?)argument.Parameter))
                        .Concat(site.ChildOperations.OfType<IObjectOrCollectionInitializerOperation>().SelectMany(static initializer => initializer.Initializers)
                            .OfType<ISimpleAssignmentOperation>().Where(static assignment => assignment.Target is IMemberReferenceOperation)
                            .Select(static assignment => (assignment.Value, Member: (ISymbol?)((IMemberReferenceOperation)assignment.Target).Member)))
                    from absent in values.Select(value => Absent(value.Value, value.Member, ledger, end.CancellationToken)).OfType<IOperation>().Take(1)
                    select Diagnostic.Create(Descriptors.s_sentinelRecord, site.Syntax.GetLocation(), site.Type!.Name, absent.Syntax)),
        ];
    }
}

public sealed class BorrowedMemoryEscapeRule() : RuleSource(Descriptors.s_borrowedMemoryEscape) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? contract = types.GetOrCreateTypeByMetadataName("System.Buffers.IMemoryOwner`1");
        INamedTypeSymbol? stream = types.GetOrCreateTypeByMetadataName("Microsoft.IO.RecyclableMemoryStream");
        INamedTypeSymbol? sequence = types.Resolved(typeof(ReadOnlySequence<>));
        ImmutableArray<IMethodSymbol> segments = [.. Members(stream, "GetReadOnlySequence").Where(method => !Sourced(method) && Same(method.ReturnType, sequence))];
        ImmutableArray<INamedTypeSymbol> owners = [.. types.Present(
            "CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1", "CommunityToolkit.HighPerformance.Buffers.SpanOwner`1").Where(static type => !Sourced(type))];
        ImmutableArray<INamedTypeSymbol> views = types.Present("System.Memory`1", "System.ReadOnlyMemory`1", "System.Span`1", "System.ReadOnlySpan`1", "System.Buffers.ReadOnlySequence`1");
        ImmutableArray<IMethodSymbol> slices = [.. views.SelectMany(static view => Members(view, nameof(Memory<>.Slice)))];
        ImmutableArray<IMethodSymbol> conversions = [.. views.SelectMany(static view => Members(view, WellKnownMemberNames.ImplicitConversionName, WellKnownMemberNames.ExplicitConversionName))];
        ControlFlow flow = ControlFlow.For(compilation);
        bool Borrows(IPropertyReferenceOperation site) => site.Property switch {
            { Name: "Memory", ContainingType: var type } property when contract is not null =>
                Same(type, contract) || Among(type, owners)
                || type.AllInterfaces.Where(face => Same(face, contract))
                    .SelectMany(face => face.GetMembers(property.Name))
                    .Any(member => Overridden(property).Any(candidate => Same(candidate, type.FindImplementationForInterfaceMember(member)))),
            { Name: nameof(Memory<>.Span), ContainingType: var type } => Among(type, owners) || Among(type, views),
            { Name: nameof(ReadOnlySequence<>.First) or "FirstSpan", ContainingType: var type } => Same(type, sequence),
            _ => false,
        };
        static SyntaxNode? Function(SyntaxNode syntax) => syntax.Ancestors().FirstOrDefault(static parent =>
            parent is BaseMethodDeclarationSyntax or AccessorDeclarationSyntax or LocalFunctionStatementSyntax or AnonymousFunctionExpressionSyntax);
        static bool Using(IOperation instance, IReturnOperation returned, CancellationToken token) => Variable(Stripped(instance)) is { } owner
            && ((owner is ILocalSymbol && owner.DeclaringSyntaxReferences is [var declared]
                    && declared.GetSyntax(token) is VariableDeclaratorSyntax {
                        Parent.Parent:
                        LocalDeclarationStatementSyntax { UsingKeyword.RawKind: not 0 } or UsingStatementSyntax
                    } declaration
                    && Function(declaration) == Function(returned.Syntax))
                || Chain(returned.Parent, static parent => parent.Parent)
                    .TakeWhile(static parent => parent is not (ILocalFunctionOperation or IAnonymousFunctionOperation))
                    .OfType<IUsingOperation>().Any(scope => Same(Variable(Stripped(scope.Resources)), owner)
                        && !References(scope, owner).Any(operation => Written(operation) && scope.Body.Syntax.Span.Contains(operation.Syntax.Span))));
        bool Owned(ControlFlow.Value owner, IReturnOperation returned, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, bool>([owner], current =>
                Using(current.Operation, returned, token) ? ([], [true])
                : flow.Sources(current, token) is { IsEmpty: false } sources && sources.All(static source => source.HasValue)
                    ? (sources.Select(static source => source.Value), [])
                    : ([], [false]), depthFirst: true, token).DefaultIfEmpty(defaultValue: false).All(static held => held);
        return [new Rule.Operations<IReturnOperation>([OperationKind.Return], (returned, analysis) =>
            returned.ReturnedValue is { } source && Among(source.Type, views)
            && ControlFlow.Trace<ControlFlow.Value, bool>([ControlFlow.At(source)], current => current.Operation switch {
                    IPropertyReferenceOperation { Instance: { } instance } property when Borrows(property) => Among(instance.Type, views)
                        ? ([current.With(instance)], [])
                        : ([], [Owned(current.With(instance), returned, analysis.CancellationToken)]),
                    IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, segments) =>
                        ([], [Owned(current.With(instance), returned, analysis.CancellationToken)]),
                    IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, slices) => ([current.With(instance)], []),
                    IImplicitIndexerReferenceOperation { IndexerSymbol: IMethodSymbol slice, Instance: var instance } when Among(slice, slices) =>
                        ([current.With(instance)], []),
                    IConversionOperation conversion when conversion.OperatorMethod is null || Among(conversion.OperatorMethod, conversions) =>
                        ([current.With(conversion.Operand)], []),
                    ILocalReferenceOperation or IFlowCaptureReferenceOperation
                        when flow.Values(current, analysis.CancellationToken) is { IsEmpty: false } origins && origins.All(static origin => origin.HasValue) =>
                        (origins.Select(static origin => origin.Value), []),
                    _ => ([], [false]),
                }, depthFirst: true, analysis.CancellationToken).DefaultIfEmpty(defaultValue: false).All(static borrowed => borrowed)
                ? [Diagnostic.Create(Descriptors.s_borrowedMemoryEscape, source.Syntax.GetLocation(), source.Syntax)]
                : [])];
    }
}

public sealed class AdvancedBufferViewRule() : RuleSource(Descriptors.s_advancedBufferView) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? writer = types.Resolved(typeof(IBufferWriter<>));
        INamedTypeSymbol? span = types.Resolved(typeof(Span<>));
        INamedTypeSymbol? memory = types.Resolved(typeof(Memory<>));
        ImmutableArray<INamedTypeSymbol> readable = types.Present("System.Span`1", "System.ReadOnlySpan`1", "System.Memory`1", "System.ReadOnlyMemory`1");
        ImmutableArray<IMethodSymbol> slices = [.. Members(span, nameof(Span<>.Slice)), .. Members(memory, nameof(Memory<>.Slice))];
        ControlFlow flow = ControlFlow.For(compilation);
        bool WriterMethod(IMethodSymbol method)
            => Same(method.ContainingType, writer) || method.ContainingType.AllInterfaces.Where(face => Same(face, writer))
                .SelectMany(face => face.GetMembers(method.Name))
                .Any(contract => Overridden(method).OfType<IMethodSymbol>().Any(candidate => Implements(candidate, contract)));
        bool Advances(IInvocationOperation call)
            => call.TargetMethod.Name is nameof(IBufferWriter<>.Advance) && WriterMethod(call.TargetMethod);

        IEnumerable<IInvocationOperation?> Acquisitions(IOperation view, CancellationToken token)
            => ControlFlow.Trace<ControlFlow.Value, IInvocationOperation?>([ControlFlow.At(view)], current => current.Operation switch {
                IInvocationOperation { TargetMethod.Name: nameof(IBufferWriter<>.GetSpan) or nameof(IBufferWriter<>.GetMemory) } call when WriterMethod(call.TargetMethod)
                    => ([], [call]),
                IInvocationOperation { Instance: { } instance } call when Among(call.TargetMethod, slices) => ([current.With(instance)], []),
                IImplicitIndexerReferenceOperation { IndexerSymbol: IMethodSymbol slice, Instance: var instance } when Among(slice, slices) => ([current.With(instance)], []),
                IPropertyReferenceOperation { Property.Name: nameof(Memory<>.Span), Instance: { } instance } property when Same(property.Property.ContainingType, memory)
                    => ([current.With(instance)], []),
                IPropertyReferenceOperation { Property: { IsIndexer: true, RefKind: RefKind.Ref }, Instance: { } instance } when Same(instance.Type, span)
                    => ([current.With(instance)], []),
                _ => flow.Sources(current, token) is { IsEmpty: false } origins && origins.All(static origin => origin.HasValue)
                    ? (origins.Select(static origin => origin.Value), []) : ([], [null]),
            }, depthFirst: true, token);

        static bool SameReceiver(IOperation? left, IOperation? right, IOperation body, bool constructor) => (left, right) switch {
            (IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }, _) => SameReceiver(operand, right, body, constructor),
            (_, IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }) => SameReceiver(left, operand, body, constructor),
            (IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None, Type.IsReferenceType: true } field, Instance: var first },
                IFieldReferenceOperation { Field: var other, Instance: var second }) when !constructor && Same(field, other)
                => SameReceiver(first, second, body, constructor),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => true,
            (null, null) => true,
            ( { } first, { } second) when Variable(first) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and var variable
                && Same(variable, Variable(second)) => !References(body, variable).Any(static operation => Written(operation)
                    || operation.Parent is IAddressOfOperation or ISimpleAssignmentOperation { IsRef: true } or IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsRef: true } }),
            _ => false,
        };

        bool Advanced(IOperation view, IOperation use, OperationAnalysisContext analysis) => Acquisitions(view, analysis.CancellationToken).ToImmutableArray() is [IInvocationOperation { Instance: { } receiver } origin, ..] acquisitions
            && acquisitions.All(acquired => acquired?.Syntax.Span == origin.Syntax.Span)
            && flow.Find(use, analysis.CancellationToken) is { } scope
            && scope.Reaches(
                from position in scope.Located(use) from state in scope.StatesByBlock[position.Block] select (state, position.Before),
                (state, before) => Enumerable.Range(1, before).Select(back => scope.Events[scope.States[state].Block][before - back]).OfType<IInvocationOperation>()
                    .FirstOrDefault(call => call.Syntax.Span == origin.Syntax.Span
                        || (call.Instance is { } committed && Advances(call)
                            && analysis.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor or MethodKind.StaticConstructor } is var constructor
                            && (SameReceiver(receiver, committed, Root(use), constructor)
                                || (receiver.Type?.IsReferenceType is true && committed.Type?.IsReferenceType is true
                                    && flow.Origins(ControlFlow.At(receiver), analysis.CancellationToken) is [var acquired]
                                    && flow.Origins(new ControlFlow.Value(committed, (scope, state)), analysis.CancellationToken) is [var advanced]
                                    && SameReceiver(acquired.Operation, advanced.Operation, Root(use), constructor))))) switch {
                        { } boundary => (true, boundary.Syntax.Span != origin.Syntax.Span),
                                        null => (!scope.Predecessors.Contains(state), false),
                                    },
                analysis.CancellationToken).DefaultIfEmpty(defaultValue: false).All(static invalid => invalid);

        IEnumerable<Diagnostic> InvalidViews(IOperation body, OperationAnalysisContext analysis)
            => body.DescendantsAndSelf().Select(operation => (operation switch {
                IReturnOperation { ReturnedValue: { } result } when Same(result.Type, span) || Same(result.Type, memory) => (result, result),
                IReturnOperation { ReturnedValue: IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } indexer }
                    when Same(instance.Type, span) && analysis.ContainingSymbol is IMethodSymbol { ReturnsByRef: true } => (instance, indexer),
                IReturnOperation { ReturnedValue: ILocalReferenceOperation { Local.RefKind: RefKind.Ref } local }
                    when analysis.ContainingSymbol is IMethodSymbol { ReturnsByRef: true } => (local, local),
                IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance, Parent: IAssignmentOperation or IIncrementOrDecrementOperation } indexer
                    when Same(instance.Type, span) && Written(indexer) => (instance, indexer.Parent),
                ILocalReferenceOperation { Local.RefKind: RefKind.Ref, Parent: IAssignmentOperation or IIncrementOrDecrementOperation } local
                    when Written(local) && local.Parent is not ISimpleAssignmentOperation { IsRef: true } => (local, local.Parent),
                IInvocationOperation { Instance: { } target, TargetMethod.Name: nameof(Span<>.Clear) or nameof(Span<>.Fill) } call
                    when Same(call.TargetMethod.ContainingType, span) => (target, call),
                IInvocationOperation { Arguments: [{ Value: var destination }], TargetMethod.Name: nameof(Span<>.CopyTo) or nameof(Span<>.TryCopyTo) } call
                    when Among(call.TargetMethod.ContainingType, readable) => (destination, call),
                _ => default,
            }) is ( { } view, { } use) && Extent(use) == body && Advanced(view, use, analysis)
                ? Diagnostic.Create(Descriptors.s_advancedBufferView, view.Syntax.GetLocation(), view.Syntax)
                : null).OfType<Diagnostic>();

        return writer is null ? [] : [new Rule.Operations<IInvocationOperation>([OperationKind.Invocation], (advance, analysis) =>
            Advances(advance) && Extent(advance) is var body
            && body.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(candidate => Advances(candidate) && Extent(candidate) == body) == advance
                ? InvalidViews(body, analysis)
                : [])];
    }
}

public sealed class GraphPartitionRule() : RuleSource(Descriptors.s_graphPartition) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? graph = types.GetOrCreateTypeByMetadataName("QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = types.GetOrCreateTypeByMetadataName("QuikGraph.SUndirectedEdge`1");
        INamedTypeSymbol? algorithms = types.GetOrCreateTypeByMetadataName("QuikGraph.Algorithms.AlgorithmExtensions");
        ImmutableArray<IMethodSymbol> count = Members(algorithms, "ConnectedComponents");
        ImmutableArray<IMethodSymbol> vertices = Members(graph, "AddVertex", "AddVertexRange");
        ImmutableArray<IMethodSymbol> edges = Members(graph, "AddEdge", "AddEdgeRange");
        return graph is not { ContainingAssembly.Name: "QuikGraph" }
            || !Same(graph.ContainingAssembly, algorithms?.ContainingAssembly)
            || !Same(graph.ContainingAssembly, edge?.ContainingAssembly)
            || !Same(graph.ContainingAssembly, types.GetOrCreateTypeByMetadataName("QuikGraph.Collections.ForestDisjointSet`1")?.ContainingAssembly)
            ? []
            : [new Rule.Members<IInvocationOperation>([.. count], (call, _) => Receiver(call) is { } receiver && Stripped(receiver) is ILocalReferenceOperation { Local: var local } read
                && Same(local.Type, graph) && local.Type is INamedTypeSymbol { TypeArguments: [_, var carried] } && Same(carried, edge)
                && Ancestor<IBlockOperation>(call, static _ => true) is { } block
                && block.Operations.Where(statement => statement.Syntax.SpanStart < call.Syntax.SpanStart)
                    .OfType<IVariableDeclarationGroupOperation>().SelectMany(static group => group.Declarations).SelectMany(static declaration => declaration.Declarators)
                    .Any(declared => Same(declared.Symbol, local) && declared.Initializer is { } initializer
                        && Stripped(initializer.Value) is IObjectCreationOperation { Type: var made, Initializer: null, Arguments.IsEmpty: true }
                        && SymbolEqualityComparer.Default.Equals(made, local.Type))
                && PartitionOnly(read, call, block, vertices, edges)
                ? [Diagnostic.Create(Descriptors.s_graphPartition, read.Syntax.GetLocation(), local.Name)]
                : [])];
    }

    private static bool PartitionOnly(ILocalReferenceOperation target, IInvocationOperation result, IBlockOperation block, ImmutableArray<IMethodSymbol> vertices, ImmutableArray<IMethodSymbol> edges) {
        ImmutableArray<IMethodSymbol?> population = [.. from read in References(block, target.Local)
            where read != target
            select Consumer(read) is IInvocationOperation { Instance: { } receiver } call && Stripped(receiver) == read
                && (call.Parent is ISimpleAssignmentOperation { Target: IDiscardOperation } discard ? discard.Parent : call.Parent) is IExpressionStatementOperation { Parent: var scope }
                && scope == block && call.Syntax.SpanStart < result.Syntax.SpanStart
                ? call.TargetMethod
                : null];
        return population is [var first, ..] && Among(first, vertices)
            && population.Any(method => Among(method, edges))
            && population.All(method => Among(method, vertices) || Among(method, edges));
    }
}

public sealed class KdTreeCosineRule() : RuleSource(Descriptors.s_kdTreeCosine) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? factory = types.GetOrCreateTypeByMetadataName("SuperClusterKDTree.KDTree");
        INamedTypeSymbol? tree = types.GetOrCreateTypeByMetadataName("SuperClusterKDTree.KDTree`3");
        INamedTypeSymbol? metrics = types.GetOrCreateTypeByMetadataName("SuperClusterKDTree.DistanceMetrics");
        IFieldSymbol? cosine = metrics?.GetMembers("CosineDistance").OfType<IFieldSymbol>().SingleOrDefault();
        ISymbol? metric = tree?.GetMembers("Metric").SingleOrDefault();
        ImmutableArray<IMethodSymbol> create = Members(factory, "Create");
        ImmutableArray<IMethodSymbol> distances = Members(factory, "CosineDistance");
        ControlFlow flow = ControlFlow.For(compilation);

        bool UsesCosine(IOperation value, CancellationToken token)
            => flow.Origins(ControlFlow.At(value), token) is { IsEmpty: false } origins && origins.All(origin => origin.Operation switch {
                IMethodReferenceOperation method => Among(method.Method, distances),
                IAnonymousFunctionOperation { Symbol.Parameters.Length: 2, Body: var body } function
                    when Sole(body) is IInvocationOperation { Arguments.Length: 2 } call =>
                    Among(call.TargetMethod, distances) && call.Arguments.All(argument =>
                        argument.Parameter?.Ordinal is int ordinal && ordinal >= 0 && ordinal < function.Symbol.Parameters.Length
                        && Same(Variable(Stripped(argument.Value)), function.Symbol.Parameters[ordinal])),
                _ => false,
            });

        return factory is not { ContainingAssembly.Name: "KDTree" }
            || !Same(factory.ContainingAssembly, tree?.ContainingAssembly)
            || !Same(factory.ContainingAssembly, metrics?.ContainingAssembly)
            || cosine is not { HasConstantValue: true }
            ? []
            : [new Rule.Operations<IOperation>([OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.SimpleAssignment], (operation, analysis) =>
                (operation switch {
                    IInvocationOperation call when Among(call.TargetMethod, create) => call.Arguments.FirstOrDefault(argument =>
                        Same(argument.Parameter?.Type, metrics) && argument.Value.ConstantValue is { HasValue: true } held && Equals(held.Value, cosine.ConstantValue))?.Value,
                    IObjectCreationOperation constructed when Same(constructed.Type, tree) => constructed.Arguments.FirstOrDefault(argument =>
                        argument.Parameter?.Type.TypeKind is TypeKind.Delegate && UsesCosine(argument.Value, analysis.CancellationToken))?.Value,
                    ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property, Value: var value } when Same(property.Property, metric) && UsesCosine(value, analysis.CancellationToken) => value,
                    _ => null,
                }) is { } found ? [Diagnostic.Create(Descriptors.s_kdTreeCosine, found.Syntax.GetLocation())] : [])];
    }
}

public sealed class NullForgivingRule() : RuleSource(Descriptors.s_nullForgiving) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        static bool Hosted(ISymbol? member, Func<IMethodSymbol, bool> nonNullable)
            => member is IMethodSymbol method && Fulfills(method, contract => contract is IMethodSymbol signature
                && (!Same(signature, method) || method.IsOverride || !method.ExplicitInterfaceImplementations.IsEmpty)
                && nonNullable(signature));
        return LanguageExtTypes.For(compilation).Prelude is null ? [] : [new SyntaxRule([SyntaxKind.SuppressNullableWarningExpression], static (node, analysis) =>
            node is PostfixUnaryExpressionSyntax { Operand: var operand } forgiven
            && analysis.SemanticModel.GetSymbolInfo(Chain(operand, static expression => (expression as ParenthesizedExpressionSyntax)?.Expression).Last(), analysis.CancellationToken).Symbol switch {
                IMethodSymbol method => method.ReturnNullableAnnotation is NullableAnnotation.Annotated,
                IPropertySymbol property => property.NullableAnnotation is NullableAnnotation.Annotated,
                _ => false,
            }
            && !(Chain(forgiven.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() switch {
                AssignmentExpressionSyntax { Left: var left }
                    when analysis.SemanticModel.GetSymbolInfo(left, analysis.CancellationToken).Symbol is IParameterSymbol { RefKind: RefKind.Out, ContainingSymbol: var owner, Ordinal: var ordinal }
                    => Hosted(owner, signature => signature.Parameters.ElementAtOrDefault(ordinal) is { NullableAnnotation: not NullableAnnotation.Annotated }),
                ReturnStatementSyntax or ArrowExpressionClauseSyntax => Hosted(analysis.SemanticModel.GetEnclosingSymbol(forgiven.SpanStart, analysis.CancellationToken),
                    static signature => signature.ReturnNullableAnnotation is not NullableAnnotation.Annotated),
                _ => false,
            })
                ? [Diagnostic.Create(Descriptors.s_nullForgiving, forgiven.GetLocation(), forgiven)]
                : [])];
    }
}

public sealed class StaleInitializerRule() : RuleSource(Descriptors.s_staleInitializer) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) => [new Rule.Census<Diagnostic?>(
        [OperationKind.With, OperationKind.PropertyInitializer, OperationKind.FieldInitializer],
        static (operation, _) => operation switch {
            IWithOperation { Initializer.Initializers: var changes } =>
                changes.OfType<ISimpleAssignmentOperation>().Select(static change => change.Target).OfType<IPropertyReferenceOperation>().Select(static changed => ((ISymbol)changed.Property.OriginalDefinition, (Diagnostic?)null)),
            IPropertyInitializerOperation { InitializedProperties: [{ SetMethod: null } derived] } initializer => Stale(derived, initializer),
            IFieldInitializerOperation { InitializedFields: [var derived] } initializer => Stale(derived, initializer),
            _ => [],
        },
        static _ => [],
        static (ledger, _) =>
            from copied in ledger.Seen
            where Exposed(copied.Key) || copied.Value.Contains(null)
            from derived in copied.Value.OfType<Diagnostic>()
            group derived by derived.Location into member
            select member.OrderBy(static derived => derived.GetMessage(CultureInfo.InvariantCulture), StringComparer.Ordinal).First())];

    private static IEnumerable<(ISymbol Key, Diagnostic? Seen)> Stale(ISymbol derived, ISymbolInitializerOperation initializer)
        => derived is { IsStatic: false, ContainingType: { IsRecord: true } owner } && initializer.Syntax is EqualsValueClauseSyntax { Value: var value } clause
            ? from input in initializer.Value.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                  .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).Select(static read => read.Parameter.Name).Distinct(StringComparer.Ordinal)
              where !string.Equals(input, derived.Name, StringComparison.Ordinal)
              from state in owner.GetMembers(input).OfType<IPropertySymbol>()
              where state.SetMethod is not null
              select ((ISymbol)state.OriginalDefinition, (Diagnostic?)Edit.Report(
                  Descriptors.s_staleInitializer, derived.Locations[0],
                  clause.Parent is PropertyDeclarationSyntax { AccessorList: { } accessors } && derived is IPropertySymbol { Type: { IsValueType: true } or { SpecialType: SpecialType.System_String } }
                      ? [(Location.Create(clause.SyntaxTree, TextSpan.FromBounds(accessors.SpanStart, value.SpanStart)), $"=> ")]
                      : [],
                  derived.Name, input))
            : [];
}

public sealed class BypassedFactoryRule() : RuleSource(Descriptors.s_bypassedFactory) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        LanguageExtTypes package = LanguageExtTypes.For(compilation);
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        static bool Throws(IMethodSymbol constructor, CancellationToken token)
            => constructor.DeclaringSyntaxReferences.Any(declared => declared.GetSyntax(token).DescendantNodes().Any(static node => node is ThrowStatementSyntax or ThrowExpressionSyntax));
        return outcomes.IsEmpty ? [] : [new Rule.Operations<IObjectCreationOperation>([OperationKind.ObjectCreation], (made, analysis) =>
            made is { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments }
            && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary, ReturnType: INamedTypeSymbol { TypeArguments: [.., var produced] } outcome } factory
            && Same(factory.ContainingType, constructor.ContainingType) && Among(outcome, outcomes) && Same(produced, constructor.ContainingType)
            && constructor.DeclaredAccessibility >= factory.DeclaredAccessibility && constructor.DeclaredAccessibility is not Accessibility.Private
            && arguments.Select(static argument => Variable(Stripped(argument.Value))).ToImmutableArray() is var passed
            && factory.Parameters.Length == passed.Length && factory.Parameters.All(input => passed.Contains(input, SymbolEqualityComparer.Default))
            && factory.Parameters.Any(input => References(made, input).Skip(1).Any())
            && !Throws(constructor, analysis.CancellationToken)
                ? [Diagnostic.Create(Descriptors.s_bypassedFactory, made.Syntax.GetLocation(), Label(factory), constructor.ContainingType.Name)]
                : [])];
    }
}
