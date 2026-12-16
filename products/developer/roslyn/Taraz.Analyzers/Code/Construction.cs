using System.Buffers;
using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class TypeNameTextRule() : RuleSource(Descriptors.s_typeNameText) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Type(typeof(Type)) is null ? [] : [new Rule.Assembly(() => new Names(host.Table(static held => new TypeNames(held))))];

    private sealed class TypeNames(Host host) {
        private readonly INamedTypeSymbol _text = host.Compilation.GetSpecialType(SpecialType.System_String);

        private INamedTypeSymbol? Reflected { get; } = host.Type(typeof(Type));

        private ImmutableArray<ISymbol> Spellings { get; } = Spelled(host.Type(typeof(Type)));

        private ImmutableArray<IMethodSymbol> Transforms { get; } = Members(
            host.Compilation.GetSpecialType(SpecialType.System_String),
            nameof(string.ToUpperInvariant), nameof(string.ToLowerInvariant), nameof(string.Trim), nameof(string.TrimEnd), nameof(string.TrimStart));

        private ImmutableArray<IMethodSymbol> Failures { get; }
            = host.Table(static held => new LanguageExtTypes(held)).Methods("ToFin", "ToValidation", "ToEither", "Fail", "fail", "guard", "guardnot");

        private LanguageExtTypes Package { get; } = host.Table(static held => new LanguageExtTypes(held));

        internal bool Source(IOperation found, CancellationToken token)
            => found switch {
                IPropertyReferenceOperation { Instance: var receiver, Property: var property } => Typed(receiver) && Overridden(property).Any(member => Among(member, Spellings)),
                IInvocationOperation { Instance: var receiver, TargetMethod: var method } => Typed(receiver) && Overridden(method).Any(member => Among(member, Spellings)),
                INameOfOperation { Argument.Syntax: var named, SemanticModel: { } model } => model.GetSymbolInfo(named, token).Symbol is ITypeParameterSymbol,
                _ => false,
            };

        internal bool Receives(IParameterReferenceOperation read)
            => !Written(read) && !Inside<INameOfOperation>(read)
            && (read.Parameter.Type is ITypeParameterSymbol || host.Compilation.ClassifyCommonConversion(_text, read.Parameter.Type) is { IsImplicit: true, IsUserDefined: false });

        internal ImmutableArray<ISymbol> Ahead(IOperation value, OperationAnalysisContext analysis)
            => [
                .. Reached<(IOperation? Value, Flow.Step? Along, ISymbol? End)>([(value, null, null)], row => row.Value is { } held ? Step(held, row.Along, analysis) : [])
                    .Select(static row => row.End).OfType<ISymbol>(),
            ];

        private IEnumerable<(IOperation? Value, Flow.Step? Along, ISymbol? End)> Step(IOperation value, Flow.Step? along, OperationAnalysisContext analysis)
            => Consumer(value) switch {
                IArgumentOperation { Parent: IObjectCreationOperation { Type: INamedTypeSymbol made } } when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation, Parent: IObjectOrCollectionInitializerOperation { Parent.Type: INamedTypeSymbol made } }
                    when !Rendered(made) && !Failure(value) => [(null, null, made)],
                ISimpleAssignmentOperation { Target: IMemberReferenceOperation { Member: { IsStatic: false, ContainingType: { IsRecord: true } made } stored } }
                    when Backed(stored, made) && !Rendered(made) && !Failure(value) => [(null, null, made)],
                (IVariableInitializerOperation { Parent: IVariableDeclaratorOperation } or ISimpleAssignmentOperation { Target: ILocalReferenceOperation }) and var write
                    => host.Flow(write, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                        .Carries(write is IVariableInitializerOperation { Parent: { } declarator } ? declarator : write, along)
                        .Select(static row => ((IOperation?)row.Read, row.Along, (ISymbol?)null)),
                IArgumentOperation { Parameter: { } parameter, Parent: IInvocationOperation call } when !Failure(value) && !Rendered(call.TargetMethod.ReturnType)
                    => [(null, null, parameter.OriginalDefinition)],
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call
                    when Stripped(receiver) == value && Among(method, Transforms) => [(call, along, null)],
                IInvocationOperation { Instance: { } receiver, TargetMethod.ContainingType.ExtensionParameter: { } given } when Stripped(receiver) == value
                    => [(null, null, given.OriginalDefinition)],
                IConditionalAccessOperation access when access.WhenNotNull == value
                    || (access.WhenNotNull is IInvocationOperation { TargetMethod: var method } && Among(method, Transforms))
                    => [(access, along, null)],
                (ICoalesceOperation or IConditionalOperation or IInterpolationOperation or IInterpolatedStringOperation
                    or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, Type.SpecialType: SpecialType.System_String }) and var joined => [(joined, along, null)],
                _ => [],
            };

        internal bool Entered(IParameterReferenceOperation read, OperationAnalysisContext analysis)
            => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).IsEmpty;

        private bool Typed(IOperation? receiver) => receiver is not null && Reflected is not null && Derives(Stripped(receiver).Type, Reflected);

        private bool Rendered(ITypeSymbol made)
            => !Sourced(made) || Package.Failure(made)
            || made.GetMembers(WellKnownMemberNames.ImplicitConversionName).OfType<IMethodSymbol>().Any(static conversion
                => conversion.Parameters is [{ Type.SpecialType: SpecialType.System_String }]);

        private bool Failure(IOperation value)
            => Inside<IThrowOperation>(value)
            || Ancestor<IArgumentOperation>(value, argument => argument.Parent is IInvocationOperation call && Among(call.TargetMethod, Failures)) is not null;

        private static bool Backed(ISymbol stored, INamedTypeSymbol made)
            => stored is IFieldSymbol || made.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, stored));

        private static ImmutableArray<ISymbol> Spelled(INamedTypeSymbol? type)
            => [
                .. Bases(type).SelectMany(static owner => owner.GetMembers())
                    .Where(static member => member is IPropertySymbol { Name: nameof(Type.Name) or nameof(Type.FullName) or nameof(Type.AssemblyQualifiedName) }),
                .. Members(type, nameof(ToString)).Where(static method => method.Parameters.IsEmpty),
            ];
    }

    private sealed record Names(TypeNames Known) : Ledger {
        private readonly ConcurrentQueue<(SyntaxReference Site, ImmutableArray<ISymbol> Ends)> _sources = new();

        private readonly ConcurrentQueue<(ISymbol Parameter, ImmutableArray<ISymbol> Ends)> _passed = new();

        internal override ImmutableArray<OperationKind> Kinds
            => [OperationKind.PropertyReference, OperationKind.Invocation, OperationKind.NameOf, OperationKind.ParameterReference];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            if (found is IParameterReferenceOperation read && Known.Receives(read) && Known.Ahead(read, analysis) is { IsEmpty: false } passed && Known.Entered(read, analysis))
                _passed.Enqueue((read.Parameter.OriginalDefinition, passed));
            else if (Known.Source(found, analysis.CancellationToken) && Known.Ahead(found, analysis) is { IsEmpty: false } ends)
                _sources.Enqueue((found.Syntax.GetReference(), ends));
        }

        internal override void Close(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> passed = _passed.SelectMany(static row => row.Ends.Select(end => (row.Parameter, End: end)))
                .ToLookup(static row => row.Parameter, static row => row.End, SymbolEqualityComparer.Default);
            foreach ((SyntaxNode site, INamedTypeSymbol made) in _sources.SelectMany(row
                => Reached(row.Ends, held => held is IParameterSymbol ? passed[held] : [], SymbolEqualityComparer.Default)
                    .OfType<INamedTypeSymbol>().Take(1).Select(made => (row.Site.GetSyntax(end.CancellationToken), made))))
                end.ReportDiagnostic(Diagnostic.Create(Descriptors.s_typeNameText, site.GetLocation(), site, made.Name));
        }
    }
}

public sealed class SentinelRule() : RuleSource(Descriptors.s_sentinel, Descriptors.s_sentinelRecord) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        Sentinels known = host.Table(static held => new Sentinels(held));
        return [
            new Rule.Operation([OperationKind.Coalesce, OperationKind.Invocation], (found, analysis) => {
                if (known.Fallback(found) is { } absent)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_sentinel, found.Syntax.GetLocation(), found.Syntax, absent.Syntax));
            }),
            new Rule.Body(block => {
                foreach (IParameterInitializerOperation initializer in block.OperationBlocks.OfType<IParameterInitializerOperation>().Where(held
                    => known.Decoded(held, block.OperationBlocks)))
                    block.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_sentinel, initializer.Parameter.Locations.FirstOrDefault(), initializer.Parameter.ContainingSymbol.Name, initializer.Value.Syntax));
            }),
            new Rule.Assembly(() => new Records(known)),
        ];
    }

    private abstract record Reach {
        internal sealed record Absent(SyntaxReference Value, bool Text) : Reach;

        internal sealed record Follow(ISymbol Member) : Reach;
    }

    private sealed class Sentinels(Host host) {
        private readonly ConcurrentDictionary<INamedTypeSymbol, bool> _data = new(SymbolEqualityComparer.Default);

        private readonly Generated _generated = host.Table(static held => new Generated(held));

        private readonly INamedTypeSymbol _text = host.Compilation.GetSpecialType(SpecialType.System_String);

        private LanguageExtTypes Package { get; } = host.Table(static held => new LanguageExtTypes(held));

        private ImmutableArray<IParameterSymbol> Fallbacks { get; } = Fallen(host.Table(static held => new LanguageExtTypes(held)).Option);

        private ImmutableArray<INamedTypeSymbol> Moments { get; } =
            [.. new[] { host.Type(typeof(Guid)), host.Type(typeof(DateTime)), host.Type(typeof(DateTimeOffset)) }.OfType<INamedTypeSymbol>()];

        private ImmutableArray<ISymbol> Earliest { get; } = host.Members(
            $"F:{typeof(Guid).FullName}.{nameof(Guid.Empty)}", $"F:{typeof(DateTime).FullName}.{nameof(DateTime.MinValue)}",
            $"F:{typeof(DateTimeOffset).FullName}.{nameof(DateTimeOffset.MinValue)}");

        private ImmutableArray<ISymbol> Undefined { get; } = host.Members($"F:{typeof(double).FullName}.{nameof(double.NaN)}", $"F:{typeof(float).FullName}.{nameof(float.NaN)}");

        private ImmutableArray<ISymbol> Blank { get; } = host.Members("F:System.String.Empty");

        private ImmutableArray<ISymbol> Length { get; } = host.Members($"P:{typeof(string).FullName}.{nameof(string.Length)}");

        private ImmutableArray<IMethodSymbol> Blanks { get; }
            = Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.IsNullOrEmpty), nameof(string.IsNullOrWhiteSpace));

        private ImmutableArray<IMethodSymbol> Concats { get; } = Members(host.Compilation.GetSpecialType(SpecialType.System_String), nameof(string.Concat));

        private ImmutableArray<INamedTypeSymbol> Callers { get; } = [
            .. new[] { host.Type(typeof(CallerArgumentExpressionAttribute)), host.Type(typeof(CallerMemberNameAttribute)), host.Type(typeof(CallerFilePathAttribute)) }
                .OfType<INamedTypeSymbol>(),
        ];

        // --- [FALLBACKS]

        internal IOperation? Fallback(IOperation found)
            => found switch {
                ICoalesceOperation { Value: var value, WhenNull: var otherwise } when Empty(otherwise) && !Spliced(found) && !Converted(found, value) => otherwise,
                IInvocationOperation call when call.Arguments.FirstOrDefault(argument
                    => Among(argument.Parameter, Fallbacks) && Yielded(argument.Value)) is { Value: var otherwise }
                    && !Spliced(call) && !Converted(call, Receiver(call)) => otherwise,
                _ => null,
            };

        private bool Yielded(IOperation value) => Empty(value) || (Lambda(value) is { Body: var body } && Sole(body) is { } returned && Empty(returned));

        private bool Spliced(IOperation value)
            => Conjoined(value)
            || (Consumer(value) is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                && References(value, local).OfType<ILocalReferenceOperation>().All(Conjoined));

        private bool Conjoined(IOperation use)
            => Chain(use.Parent, static held => held.Parent)
                .FirstOrDefault(static held => held is not (IConversionOperation { OperatorMethod: null } or IConditionalOperation or IParenthesizedOperation)) switch {
                    IInterpolationOperation { Parent: IInterpolatedStringOperation { Type.SpecialType: SpecialType.System_String } }
                        or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                    IArgumentOperation { Parent: IInvocationOperation { TargetMethod: { Parameters.Length: > 1 } concat } } => Among(concat, Concats),
                    _ => false,
                };

        private static bool Converted(IOperation value, IOperation? receiver)
            => value.Parent is IReturnOperation { Parent: IBlockOperation { Operations.Length: 1, Parent: IMethodBodyOperation } }
            && receiver is not null && Stripped(receiver) is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { Parameters.Length: 1 } };

        private static ImmutableArray<IParameterSymbol> Fallen(INamedTypeSymbol? option)
            => [
                .. Members(option, "IfNone").SelectMany(static method => method.Parameters),
                .. Members(option, "Match").SelectMany(static method => method.Parameters)
                    .Where(static parameter => parameter.Type is not INamedTypeSymbol { DelegateInvokeMethod.Parameters.Length: > 0 }),
            ];

        // --- [DEFAULTS]

        internal bool Decoded(IParameterInitializerOperation initializer, ImmutableArray<IOperation> blocks)
            => initializer.Parameter is { ContainingSymbol: IMethodSymbol { IsOverride: false, ExplicitInterfaceImplementations.IsEmpty: true } } parameter
            && !Null(initializer.Value)
            && !Same(parameter.Type, Package.Option)
            && !parameter.GetAttributes().Any(attribute => Among(attribute.AttributeClass, Callers))
            && Decodes(parameter, initializer.Value, [
                .. blocks.Where(static root => root is not (IAttributeOperation or IParameterInitializerOperation)).SelectMany(static root => root.DescendantsAndSelf()),
            ]);

        private bool Decodes(IParameterSymbol parameter, IOperation fallback, ImmutableArray<IOperation> body)
            => body.OfType<IConditionalOperation>().Any(conditional => Extent(conditional) == Root(conditional)
                    && conditional.WhenFalse is { } alternative
                    && AbsentWhen(conditional.Condition, parameter, fallback) is { } absent
                    && Missing(absent ? conditional.WhenTrue : alternative)
                    && Held(absent ? alternative : conditional.WhenTrue, parameter))
                && !body.OfType<IParameterReferenceOperation>().Any(reference => Same(reference.Parameter, parameter)
                    && (Written(reference) || reference.Parent is IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.RefKind: not RefKind.None } }));

        private bool? AbsentWhen(IOperation condition, IParameterSymbol parameter, IOperation fallback)
            => Stripped(condition) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals } test
                    when (test.OperatorMethod is null || Among(test.OperatorMethod.ContainingType, Moments))
                    && fallback.ConstantValue is not { HasValue: true, Value: double.NaN or float.NaN }
                    && ((Reads(test.LeftOperand, parameter) && Defaulted(test.RightOperand, fallback))
                        || (Reads(test.RightOperand, parameter) && Defaulted(test.LeftOperand, fallback)))
                    => test.OperatorKind is BinaryOperatorKind.Equals,
                IIsPatternOperation { Value: var value, Pattern: IConstantPatternOperation constant } when Reads(value, parameter) && Defaulted(constant.Value, fallback) => true,
                IIsPatternOperation { Value: var value, Pattern: INegatedPatternOperation { Pattern: IConstantPatternOperation constant } }
                    when Reads(value, parameter) && Defaulted(constant.Value, fallback) => false,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var test } => !AbsentWhen(test, parameter, fallback),
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, Blanks) && Reads(argument.Value, parameter) && Empty(fallback) => true,
                _ => null,
            };

        private bool Missing(IOperation value)
            => Null(value)
            || (Same(value.Type, Package.Option) && Stripped(value) switch {
                IDefaultValueOperation => true,
                IConversionOperation { Operand: IMemberReferenceOperation { Member: var member } } => Among(member, Package.Nones),
                IMemberReferenceOperation { Member: var member } => Among(member, Package.Nones),
                _ => false,
            });

        private bool Held(IOperation value, IParameterSymbol parameter)
            => Reads(value, parameter)
            || (Same(value.Type, Package.Option) && Stripped(value) switch {
                IConversionOperation { Operand: var source, OperatorMethod.ContainingType: var owner } when Same(owner, Package.Option) => Reads(source, parameter),
                IInvocationOperation { Arguments: [var argument] } call when Among(call.TargetMethod, Package.Somes) => Reads(argument.Value, parameter),
                _ => false,
            });

        private static bool Reads(IOperation value, IParameterSymbol parameter) => Same(Variable(Stripped(value)), parameter);

        private static bool Defaulted(IOperation compared, IOperation fallback)
            => SymbolEqualityComparer.Default.Equals(compared.Type, fallback.Type)
            && (compared.ConstantValue is { HasValue: true, Value: var actual } && fallback.ConstantValue is { HasValue: true, Value: var expected }
                ? Equals(actual, expected)
                : (Stripped(compared), Stripped(fallback)) is (IDefaultValueOperation, IDefaultValueOperation));

        // --- [RECORDS]

        internal bool Data(INamedTypeSymbol made)
            => _data.GetOrAdd(made, held => held.IsRecord || Containers(held.ContainingType).OfType<INamedTypeSymbol>().Any(_generated.RegularUnion));

        internal ISymbol? Tested(IOperation found)
            => found switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Empty(right)
                    => Compared(left),
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } when Empty(left)
                    => Compared(right),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    LeftOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, RightOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when Among(measured, Length) => Compared(instance),
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    RightOperand: IPropertyReferenceOperation { Property: var measured, Instance: { } instance }, LeftOperand.ConstantValue: { HasValue: true, Value: 0 },
                } when Among(measured, Length) => Compared(instance),
                IInvocationOperation { Arguments: [{ Value: var tested }, ..] } call when Among(call.TargetMethod, Blanks) => Compared(tested),
                IIsPatternOperation {
                    Value: IPropertyReferenceOperation { Property: var measured, Instance: { } instance },
                    Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } }
                        or INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } } }
                        or IRelationalPatternOperation { Value.ConstantValue: { HasValue: true, Value: 0 } },
                } when Among(measured, Length) => Compared(instance),
                IIsPatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Value: var tested } when Empty(constant) => Compared(tested),
                IPropertySubpatternOperation { Pattern: IConstantPatternOperation { Value: var constant }, Member: IMemberReferenceOperation { Member: var member } }
                    when Empty(constant) => member,
                _ => null,
            };

        internal ImmutableArray<Reach> Behind(IOperation value, OperationAnalysisContext analysis)
            => [.. Reached([value], held => Earlier(held, analysis)).SelectMany(Ending)];

        private IEnumerable<IOperation> Earlier(IOperation held, OperationAnalysisContext analysis)
            => Stripped(held) switch {
                var value when Absence(value) is not null => [],
                ILocalReferenceOperation read => host.Flow(read, analysis.GetControlFlowGraph(), analysis.CancellationToken).Definitions(read).Select(Given).OfType<IOperation>(),
                ICoalesceOperation { WhenNull: var otherwise } => [otherwise],
                IConditionalOperation { WhenTrue: var chosen, WhenFalse: { } otherwise } => [chosen, otherwise],
                ISwitchExpressionOperation { Arms: var arms } => arms.Select(static arm => arm.Value),
                IInvocationOperation { Arguments: var arguments } => arguments.Where(argument => Among(argument.Parameter, Fallbacks)).Select(static argument => argument.Value),
                IDelegateCreationOperation { Target: IAnonymousFunctionOperation { Body: var body } }
                    when held.Parent is IArgumentOperation { Parameter: var parameter } && Among(parameter, Fallbacks)
                    => [body],
                IBlockOperation body when Sole(body) is { } returned => [returned],
                _ => [],
            };

        private IEnumerable<Reach> Ending(IOperation held)
            => Stripped(held) switch {
                var value when Absence(value) is { } text => [new Reach.Absent(value.Syntax.GetReference(), text)],
                IMemberReferenceOperation { Member: var member } => [new Reach.Follow(member.OriginalDefinition)],
                _ => [],
            };

        private bool? Absence(IOperation value)
            => value switch {
                _ when Empty(value) => true,
                IMemberReferenceOperation { Member: var member }
                    when Among(member, Earliest) || (Among(member, Undefined) && Consumer(value) is ICoalesceOperation { WhenNull: var otherwise } && Stripped(otherwise) == value)
                    => false,
                IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null } when Among(value.Type, Moments) => false,
                _ => null,
            };

        private bool Empty(IOperation value)
            => Stripped(value) switch {
                { ConstantValue: { HasValue: true, Value: "" } } => true,
                IFieldReferenceOperation { Field: var field } => Among(field, Blank),
                _ => false,
            };

        private static ISymbol? Compared(IOperation value) => Stripped(value) is IMemberReferenceOperation { Member: var member } ? member : null;

        private static IOperation? Given(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => value,
                ISimpleAssignmentOperation { Value: var value } => value,
                _ => null,
            };
    }

    private sealed record Records(Sentinels Known) : Ledger {
        private readonly ConcurrentDictionary<ISymbol, byte> _tested = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentQueue<(ISymbol Member, ISymbol Parameter)> _holders = new();

        private readonly ConcurrentQueue<(ISymbol Member, ImmutableArray<Reach> Reaches)> _bodies = new();

        private readonly ConcurrentQueue<(SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, ImmutableArray<Reach> Reaches)> _values = new();

        internal override ImmutableArray<OperationKind> Kinds => [
            OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.PropertySubpattern, OperationKind.ObjectCreation, OperationKind.With,
            OperationKind.FieldInitializer, OperationKind.PropertyInitializer, OperationKind.Return, OperationKind.SimpleAssignment,
        ];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            if (Known.Tested(found) is { } member) _tested.TryAdd(member.OriginalDefinition, 0);
            foreach ((ISymbol Member, ISymbol Parameter) held in Held(found, analysis.ContainingSymbol)) _holders.Enqueue(held);
            foreach ((ISymbol Member, ImmutableArray<Reach> Reaches) body in Bodies(found, analysis.ContainingSymbol)
                .Select(row => (row.Member, Reaches: Known.Behind(row.Value, analysis))).Where(static row => !row.Reaches.IsEmpty))
                _bodies.Enqueue(body);
            foreach ((SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, ImmutableArray<Reach> Reaches) value in Sites(found)
                .Select(row => (row.Site, row.Made, row.Order, row.Member, Reaches: Known.Behind(row.Value, analysis))).Where(static row => !row.Reaches.IsEmpty))
                _values.Enqueue(value);
        }

        internal override void Close(CompilationAnalysisContext end) {
            ILookup<ISymbol, Reach> bodies = _bodies.SelectMany(static row => row.Reaches.Select(reach => (row.Member, Reach: reach)))
                .ToLookup(static row => row.Member, static row => row.Reach, SymbolEqualityComparer.Default);
            ILookup<ISymbol, ISymbol> holders = _holders.ToLookup(static row => row.Parameter, static row => row.Member, SymbolEqualityComparer.Default);
            foreach ((SyntaxReference site, ISymbol made, Reach.Absent absent) in _values.GroupBy(static row => row.Site).SelectMany(rows => rows.OrderBy(static row => row.Order)
                .SelectMany(row => Reached(row.Reaches, reach => reach is Reach.Follow { Member: var member } ? bodies[member] : [])
                    .OfType<Reach.Absent>().Where(held => !held.Text || Tested(row.Member, holders)).Select(held => (row.Site, row.Made, held)))
                .Take(1)))
                end.ReportDiagnostic(Diagnostic.Create(
                    Descriptors.s_sentinelRecord, site.GetSyntax(end.CancellationToken).GetLocation(), made.Name, absent.Value.GetSyntax(end.CancellationToken)));
        }

        private bool Tested(ISymbol? member, ILookup<ISymbol, ISymbol> holders)
            => member is IParameterSymbol parameter
                ? parameter.ContainingType.GetMembers().Where(held => held is IFieldSymbol or IPropertySymbol && Declares(held, parameter))
                    .Concat(holders[parameter]).Any(held => _tested.ContainsKey(held.OriginalDefinition))
                : member is not null && _tested.ContainsKey(member);

        private static bool Declares(ISymbol held, IParameterSymbol parameter)
            => held.DeclaringSyntaxReferences.Any(declared => parameter.DeclaringSyntaxReferences.Any(own => own.SyntaxTree == declared.SyntaxTree && own.Span == declared.Span));

        private static IEnumerable<(ISymbol Member, ISymbol Parameter)> Held(IOperation found, ISymbol owner)
            => found switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } when Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => fields.Select(field => ((ISymbol)field.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    when Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, (ISymbol)parameter.OriginalDefinition)),
                ISimpleAssignmentOperation {
                    Target: IMemberReferenceOperation {
                        Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }, Member: var member,
                    }, Value: var value
                } when owner is IMethodSymbol { MethodKind: MethodKind.Constructor }
                    && Stripped(value) is IParameterReferenceOperation { Parameter: var parameter }
                    => [(member.OriginalDefinition, parameter.OriginalDefinition)],
                _ => [],
            };

        private static IEnumerable<(ISymbol Member, IOperation Value)> Bodies(IOperation found, ISymbol owner)
            => found switch {
                IFieldInitializerOperation { InitializedFields: var fields, Value: var value } => fields.Select(field => ((ISymbol)field.OriginalDefinition, value)),
                IPropertyInitializerOperation { InitializedProperties: var properties, Value: var value }
                    => properties.Select(property => ((ISymbol)property.OriginalDefinition, value)),
                IReturnOperation { ReturnedValue: { } value } when owner is IMethodSymbol { MethodKind: MethodKind.PropertyGet, AssociatedSymbol: { } property }
                    && !Inside<IAnonymousFunctionOperation>(found) && !Inside<ILocalFunctionOperation>(found) => [(property.OriginalDefinition, value)],
                _ => [],
            };

        private IEnumerable<(SyntaxReference Site, ISymbol Made, int Order, ISymbol? Member, IOperation Value)> Sites(IOperation found)
            => found is IObjectCreationOperation or IWithOperation && found.Type is INamedTypeSymbol made && Known.Data(made)
                && found.Syntax.GetReference() is var site ? Values(found).Select((value, order) => (site, (ISymbol)made, order, value.Member, value.Value)) : [];

        private static IEnumerable<(ISymbol? Member, IOperation Value)> Values(IOperation site)
            => site.ChildOperations.OfType<IArgumentOperation>().Where(static argument => !argument.IsImplicit)
                .Select(static argument => ((ISymbol?)argument.Parameter?.OriginalDefinition, argument.Value))
                .Concat(
                    from assignment in site.ChildOperations.OfType<IObjectOrCollectionInitializerOperation>().SelectMany(static initializer
                        => initializer.Initializers).OfType<ISimpleAssignmentOperation>()
                    let member = (assignment.Target as IMemberReferenceOperation)?.Member.OriginalDefinition
                    where member is not null
                    select (member, assignment.Value));
    }
}

file static class Views {
    internal static IOperation? Source(IOperation operation, ImmutableArray<ISymbol> views)
        => operation switch {
            IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Among(method, views) => instance,
            IImplicitIndexerReferenceOperation { IndexerSymbol: var slice, Instance: var instance } when Among(slice, views) => instance,
            IPropertyReferenceOperation { Instance: { } instance, Property: var property } when Among(property, views) => instance,
            IConversionOperation { OperatorMethod: { } method, Operand: var operand } when Among(method, views) => operand,
            _ => null,
        };
}

public sealed class BorrowedMemoryEscapeRule() : RuleSource(Descriptors.s_borrowedMemoryEscape) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        string sequence = typeof(ReadOnlySequence<>).FullName;
        ImmutableArray<string> views = [typeof(Memory<>).FullName, typeof(ReadOnlyMemory<>).FullName, typeof(Span<>).FullName, typeof(ReadOnlySpan<>).FullName];
        ImmutableArray<ISymbol> returned = host.Members([.. views.Append(sequence).Select(static view => $"T:{view}")]);
        ImmutableArray<ISymbol> lent = host.Members(
            $"P:{typeof(IMemoryOwner<>).FullName}.{nameof(IMemoryOwner<>.Memory)}", "O:Microsoft.IO.RecyclableMemoryStream.GetReadOnlySequence",
            "P:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1.Memory", "P:CommunityToolkit.HighPerformance.Buffers.MemoryOwner`1.Span",
            "P:CommunityToolkit.HighPerformance.Buffers.SpanOwner`1.Span");
        ImmutableArray<ISymbol> narrowed = host.Members([
            .. views.Append(sequence).Select(static view => $"O:{view}.{nameof(Memory<>.Slice)}"),
            .. views.Select(static view => $"O:{view}.{WellKnownMemberNames.ImplicitConversionName}"),
            $"P:{typeof(Memory<>).FullName}.{nameof(Memory<>.Span)}", $"P:{typeof(ReadOnlyMemory<>).FullName}.{nameof(ReadOnlyMemory<>.Span)}",
            $"P:{sequence}.{nameof(ReadOnlySequence<>.First)}", $"P:{sequence}.FirstSpan",
        ]);
        IOperation? Owner(IOperation origin)
            => origin switch {
                IPropertyReferenceOperation { Instance: { } instance, Property: var property } when Fulfilled(property).Any(member => Among(member, lent)) => instance,
                IInvocationOperation { Instance: { } instance, TargetMethod: var method } when Fulfilled(method).Any(member => Among(member, lent)) => instance,
                _ => null,
            };
        return returned.IsEmpty ? [] : [new Rule.Operation([OperationKind.Return], (found, analysis) => {
            if (found is IReturnOperation { ReturnedValue: { } value } && Among(value.Type, returned) && Resources(found).ToImmutableArray() is { IsEmpty: false } resources
                && host.Flow(found, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.Origins(value, held => Views.Source(held, narrowed)) is { IsEmpty: false } origins
                && resources.SelectMany(resource => flow.Origins(resource)).ToImmutableArray() is { IsEmpty: false } released
                && origins.All(origin => Owner(origin) is { } owner && flow.Origins(owner) is { IsEmpty: false } sources
                    && sources.All(source => released.Any(resource => Alike(source, resource)))))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_borrowedMemoryEscape, value.Syntax.GetLocation(), value.Syntax));
        })];
    }

    private static IEnumerable<IOperation> Resources(IOperation returned)
        => Chain(returned.Parent, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
            .SelectMany(held => Scoped(held, returned.Syntax.SpanStart))
            .SelectMany(static resource => resource is IVariableDeclarationGroupOperation { Declarations: var declarations }
                ? declarations.SelectMany(static declaration => declaration.Declarators).Select(static declarator => declarator.Initializer?.Value).OfType<IOperation>()
                : [resource]);

    private static IEnumerable<IOperation> Scoped(IOperation held, int before)
        => held switch {
            IUsingOperation { Resources: var resources } => [resources],
            IBlockOperation { Operations: var steps } => steps.TakeWhile(step => step.Syntax.SpanStart < before).OfType<IUsingDeclarationOperation>()
                .Select(static IOperation (declaration) => declaration.DeclarationGroup),
            _ => [],
        };

    private static bool Alike(IOperation origin, IOperation resource)
        => (origin.Syntax == resource.Syntax && origin.Kind == resource.Kind)
        || (origin is IParameterReferenceOperation { Parameter: var parameter } && Same(Variable(resource), parameter));
}

public sealed class AdvancedBufferViewRule() : RuleSource(Descriptors.s_advancedBufferView) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        string writer = typeof(IBufferWriter<>).FullName;
        string span = typeof(Span<>).FullName;
        string memory = typeof(Memory<>).FullName;
        ImmutableArray<string> readable = [span, typeof(ReadOnlySpan<>).FullName, memory, typeof(ReadOnlyMemory<>).FullName];
        ImmutableArray<ISymbol> advances = host.Members($"O:{writer}.{nameof(IBufferWriter<>.Advance)}");
        ImmutableArray<ISymbol> acquisitions = host.Members($"O:{writer}.{nameof(IBufferWriter<>.GetSpan)}", $"O:{writer}.{nameof(IBufferWriter<>.GetMemory)}");
        ImmutableArray<ISymbol> writable = host.Members($"T:{span}", $"T:{memory}");
        ImmutableArray<ISymbol> narrowed = host.Members(
            $"O:{span}.{nameof(Span<>.Slice)}", $"O:{memory}.{nameof(Memory<>.Slice)}", $"P:{memory}.{nameof(Memory<>.Span)}", $"P:{span}.Item(System.Int32)");
        bool Commits(IInvocationOperation call, IOperation receiver, IOperation scope, Flow flow)
            => call.Instance is { } committed && Fulfilled(call.TargetMethod).Any(member => Among(member, advances))
            && (Shared(receiver, committed, scope)
                || (receiver.Type?.IsReferenceType is true && committed.Type?.IsReferenceType is true
                    && flow.Origins(receiver) is [var acquired] && flow.Origins(committed) is [var advanced] && Shared(acquired, advanced, scope)));
        bool Advanced(IOperation view, IOperation use, Flow flow)
            => flow.Origins(view, held => Views.Source(held, narrowed)) is [IInvocationOperation { Instance: { } receiver } acquired, ..] origins
            && origins.All(origin => origin.Syntax == acquired.Syntax) && Fulfilled(acquired.TargetMethod).Any(member => Among(member, acquisitions))
            && Root(use) is var scope
            && flow.Before(use, held => held is IInvocationOperation call && (call.Syntax == acquired.Syntax || Commits(call, receiver, scope, flow)))
                .Nearest.Any(held => held.Syntax != acquired.Syntax && flow.Reaches(held, use, step => step.Syntax == acquired.Syntax));
        void Check(IOperation? view, IOperation use, OperationAnalysisContext analysis) {
            if (view is not null && Advanced(view, use, host.Flow(use, analysis.GetControlFlowGraph(), analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_advancedBufferView, view.Syntax.GetLocation(), view.Syntax));
        }

        return advances.IsEmpty ? [] : [
            new Rule.Call(host.Members($"O:{span}.{nameof(Span<>.Clear)}", $"O:{span}.{nameof(Span<>.Fill)}"), (found, analysis)
                => Check(found is IInvocationOperation { Instance: { } target } ? target : null, found, analysis)),
            new Rule.Call(host.Members([.. readable.SelectMany(static view
                => new[] { $"O:{view}.{nameof(Span<>.CopyTo)}", $"O:{view}.{nameof(Span<>.TryCopyTo)}" })]), (found, analysis)
                => Check(found is IInvocationOperation { Arguments: [{ Value: var destination }] } ? destination : null, found, analysis)),
            new Rule.Operation(
                [OperationKind.SimpleAssignment, OperationKind.CompoundAssignment,
                    OperationKind.CoalesceAssignment, OperationKind.Increment, OperationKind.Decrement, OperationKind.Return],
                (found, analysis) => Check(View(found, analysis.ContainingSymbol, writable), found, analysis)),
        ];
    }

    private static IOperation? View(IOperation found, ISymbol owner, ImmutableArray<ISymbol> writable)
        => found switch {
            IReturnOperation { ReturnedValue: { } result } when owner is IMethodSymbol { ReturnsByRef: true } && Indexed(result, writable) is { } view => view,
            IReturnOperation { ReturnedValue: { } result } when Among(result.Type, writable) => result,
            ISimpleAssignmentOperation { IsRef: true } => null,
            IAssignmentOperation { Target: var target } => Indexed(target, writable),
            IIncrementOrDecrementOperation { Target: var target } => Indexed(target, writable),
            _ => null,
        };

    private static IOperation? Indexed(IOperation target, ImmutableArray<ISymbol> writable)
        => target switch {
            IPropertyReferenceOperation { Property.IsIndexer: true, Instance: { } instance } when Among(instance.Type, writable) => instance,
            IImplicitIndexerReferenceOperation { Instance: { } instance } when Among(instance.Type, writable) => instance,
            ILocalReferenceOperation { Local.RefKind: RefKind.Ref } local => local,
            _ => null,
        };

    private static bool Shared(IOperation? left, IOperation? right, IOperation body)
        => (left, right) switch {
            (IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }, _) => Shared(operand, right, body),
            (_, IConversionOperation { Conversion: { IsIdentity: true } or { IsReference: true }, Operand: var operand }) => Shared(left, operand, body),
            (IFieldReferenceOperation { Field: { IsReadOnly: true, RefKind: RefKind.None, Type.IsReferenceType: true } field, Instance: var first },
                IFieldReferenceOperation { Field: var other, Instance: var second }) when Same(field, other)
                && !body.DescendantsAndSelf().OfType<IFieldReferenceOperation>().Any(reference => Same(reference.Field, field) && Written(reference))
                => Shared(first, second, body),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance },
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance }) => true,
            (null, null) => true,
            ( { } first, { } second) when Variable(first) is (ILocalSymbol { RefKind: RefKind.None } or IParameterSymbol { RefKind: RefKind.None }) and var variable
                && Same(variable, Variable(second))
                => !References(body, variable).Any(static held => Written(held)
                    || held.Parent is IAddressOfOperation or ISimpleAssignmentOperation { IsRef: true }
                        or IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol.IsRef: true } }),
            _ => false,
        };
}

public sealed class GraphPartitionRule() : RuleSource(Descriptors.s_graphPartition) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? graph = host.Type("T:QuikGraph.UndirectedGraph`2");
        INamedTypeSymbol? edge = host.Type("T:QuikGraph.SUndirectedEdge`1");
        ImmutableArray<ISymbol> vertices = host.Members("O:QuikGraph.UndirectedGraph`2.AddVertex", "O:QuikGraph.UndirectedGraph`2.AddVertexRange");
        ImmutableArray<ISymbol> edges = host.Members("O:QuikGraph.UndirectedGraph`2.AddEdge", "O:QuikGraph.UndirectedGraph`2.AddEdgeRange");
        return graph is null || edge is null || host.Type("T:QuikGraph.Collections.ForestDisjointSet`1") is null
            ? []
            : [new Rule.Call(host.Members("O:QuikGraph.Algorithms.AlgorithmExtensions.ConnectedComponents"), (found, analysis) => {
                if (found is IInvocationOperation call && Receiver(call) is { } receiver
                    && Stripped(receiver) is ILocalReferenceOperation { Local: { Type: INamedTypeSymbol { TypeArguments: [_, var carried] } built } local } read
                    && Same(built, graph) && Same(carried, edge)
                    && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(read)
                        is [IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: var made }]
                    && SymbolEqualityComparer.Default.Equals(made, built)
                    && Ancestor<IBlockOperation>(call, static _ => true) is { } block
                    && Populated(read, call, block, vertices, edges))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_graphPartition, read.Syntax.GetLocation(), local.Name));
            })];
    }

    private static bool Populated(ILocalReferenceOperation read, IInvocationOperation partition,
        IBlockOperation block, ImmutableArray<ISymbol> vertices, ImmutableArray<ISymbol> edges)
        => References(partition, read.Local).Where(held => held != read)
                .Select(held => Consumer(held) is IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call && Stripped(receiver) == held
                    && (call.Parent is ISimpleAssignmentOperation { Target: IDiscardOperation } discard
                        ? discard.Parent : call.Parent) is IExpressionStatementOperation { Parent: var scope }
                    && scope == block && Extent(held) == Extent(partition) && call.Syntax.SpanStart < partition.Syntax.SpanStart
                        ? method
                        : null)
                .ToImmutableArray() is [{ } first, ..] population
            && Among(first, vertices) && population.Any(method => Among(method, edges)) && population.All(method => Among(method, vertices) || Among(method, edges));
}

public sealed class KdTreeCosineRule() : RuleSource(Descriptors.s_kdTreeCosine) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? metrics = host.Type("T:SuperClusterKDTree.DistanceMetrics");
        object? cosine = host.Members("F:SuperClusterKDTree.DistanceMetrics.CosineDistance").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;
        ImmutableArray<ISymbol> distances = host.Members("O:SuperClusterKDTree.KDTree.CosineDistance");
        bool Cosine(IOperation value, OperationAnalysisContext analysis)
            => host.Flow(value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(value) is { IsEmpty: false } origins && origins.All(origin => origin switch {
                IMethodReferenceOperation reference => Among(reference.Method, distances),
                IAnonymousFunctionOperation { Symbol.Parameters: [_, _] parameters, Body: var body }
                    => Sole(body) is IInvocationOperation { Arguments: [_, _] arguments } call && Among(call.TargetMethod, distances)
                    && parameters.All(parameter => arguments.Any(argument => Same(Variable(Stripped(argument.Value)), parameter))),
                _ => false,
            });
        return metrics is null || cosine is null ? [] : [new Rule.Call(
            host.Members("O:SuperClusterKDTree.KDTree.Create", "O:SuperClusterKDTree.KDTree`3.#ctor", "P:SuperClusterKDTree.KDTree`3.Metric"),
            (found, analysis) => {
                if (found switch {
                        IInvocationOperation call => call.Arguments.FirstOrDefault(argument => Same(argument.Parameter?.Type, metrics)
                            && host.Flow(argument.Value, analysis.GetControlFlowGraph(), analysis.CancellationToken).Origins(argument.Value) is { IsEmpty: false } origins
                            && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: var held } && Equals(held, cosine)))?.Value,
                        IObjectCreationOperation made => made.Arguments.FirstOrDefault(argument
                            => argument.Parameter?.Type.TypeKind is TypeKind.Delegate && Cosine(argument.Value, analysis))?.Value,
                        IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation { Value: var value } assigned } reference
                            when assigned.Target == reference && Cosine(value, analysis) => value,
                        _ => null,
                    } is { } metric)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_kdTreeCosine, metric.Syntax.GetLocation()));
            })];
    }
}

public sealed class NullForgivingRule() : RuleSource(Descriptors.s_nullForgiving) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        string remedy = host.Table(static held => new LanguageExtTypes(held)).Prelude is null
            ? "test it for null where it is read"
            : "lift it through `Optional` into `Option` or `Fin` with the failure it stands for";
        return [new Rule.Syntax([SyntaxKind.SuppressNullableWarningExpression], (node, analysis) => {
            if (node is PostfixUnaryExpressionSyntax { Operand: var operand } forgiven && Annotated(operand, analysis) && !Hosted(forgiven, analysis))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_nullForgiving, forgiven.GetLocation(), forgiven, remedy));
        })];
    }

    private static bool Annotated(ExpressionSyntax operand, SyntaxNodeAnalysisContext analysis)
        => analysis.SemanticModel.GetSymbolInfo(Chain(operand, static expression
            => (expression as ParenthesizedExpressionSyntax)?.Expression).Last(), analysis.CancellationToken).Symbol
            switch {
                IMethodSymbol method => method.ReturnNullableAnnotation is NullableAnnotation.Annotated,
                IPropertySymbol property => property.NullableAnnotation is NullableAnnotation.Annotated,
                _ => false,
            };

    private static bool Hosted(PostfixUnaryExpressionSyntax forgiven, SyntaxNodeAnalysisContext analysis)
        => Chain(forgiven.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() switch {
            AssignmentExpressionSyntax { Left: var left, Right: var right } when right.Span.Contains(forgiven.Span)
                && analysis.SemanticModel.GetSymbolInfo(left, analysis.CancellationToken).Symbol
                    is IParameterSymbol { RefKind: RefKind.Out, ContainingSymbol: var owner, Ordinal: var ordinal }
                => Barred(owner, signature => signature.Parameters.ElementAtOrDefault(ordinal) is { NullableAnnotation: not NullableAnnotation.Annotated }),
            ReturnStatementSyntax or ArrowExpressionClauseSyntax
                => Barred(analysis.SemanticModel.GetEnclosingSymbol(forgiven.SpanStart, analysis.CancellationToken), static signature
                    => signature.ReturnNullableAnnotation is not NullableAnnotation.Annotated),
            _ => false,
        };

    private static bool Barred(ISymbol? member, Func<IMethodSymbol, bool> barsNull)
        => member is IMethodSymbol method && Fulfills(method, contract => contract is IMethodSymbol signature
            && (!Same(signature, method) || method.IsOverride || !method.ExplicitInterfaceImplementations.IsEmpty)
            && barsNull(signature));
}

public sealed class StaleInitializerRule() : RuleSource(Descriptors.s_staleInitializer) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) => [new Rule.Assembly(static () => new Copies())];

    private sealed record Copies : Ledger {
        private readonly ConcurrentDictionary<ISymbol, byte> _changed = new(SymbolEqualityComparer.Default);

        private readonly ConcurrentQueue<(ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site)> _reads = new();

        internal override ImmutableArray<OperationKind> Kinds => [OperationKind.With, OperationKind.PropertyInitializer, OperationKind.FieldInitializer];

        internal override void See(IOperation found, OperationAnalysisContext analysis) {
            foreach (ISymbol changed in Changed(found)) _changed.TryAdd(changed, 0);
            foreach ((ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site) read in Read(found)) _reads.Enqueue(read);
        }

        internal override void Close(CompilationAnalysisContext end) {
            ILookup<ISymbol, ISymbol> held = _reads.Where(static read => read.Whole && read.Member is IPropertySymbol { SetMethod: not null })
                .ToLookup(static ISymbol (read) => read.Input, static read => read.Member, SymbolEqualityComparer.Default);
            foreach ((ISymbol Member, ISymbol State, SyntaxReference Site) stale in _reads
                .SelectMany(read => States(read.Input, held).Where(state => Stale(state, read.Member)).Select(state => (read.Member, State: state, read.Site)))
                .GroupBy(static row => row.Member, SymbolEqualityComparer.Default)
                .Select(static member => member.OrderBy(static row => row.State.Name, StringComparer.Ordinal).First()))
                end.ReportDiagnostic(Reported(stale, held, end.Compilation.GetSemanticModel(stale.Site.SyntaxTree), end.CancellationToken));
        }

        private bool Stale(ISymbol state, ISymbol member)
            => state is IPropertySymbol { SetMethod: not null } && !Same(state, member) && (Exposed(state) || _changed.ContainsKey(state.OriginalDefinition));

        private static IEnumerable<ISymbol> Changed(IOperation found)
            => found is IWithOperation { Initializer.Initializers: var changes }
                ? changes.OfType<ISimpleAssignmentOperation>().Select(static change
                    => change.Target).OfType<IMemberReferenceOperation>().Select(static target => target.Member.OriginalDefinition)
                : [];

        private static IEnumerable<(ISymbol Member, IParameterSymbol Input, bool Whole, SyntaxReference Site)> Read(IOperation found)
            => found is ISymbolInitializerOperation { Value: var value, Syntax: EqualsValueClauseSyntax clause } initializer
                && Initialized(initializer) is { IsStatic: false, ContainingType.IsRecord: true } member
                ? Inputs(value).Select(input => (member.OriginalDefinition, input, Same(Variable(Stripped(value)), input), clause.GetReference()))
                : [];

        private static IEnumerable<IParameterSymbol> Inputs(IOperation value)
            => value.DescendantsAndSelf().OfType<IParameterReferenceOperation>().Select(static read => read.Parameter)
                .Where(static input => input.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).Distinct<IParameterSymbol>(SymbolEqualityComparer.Default);

        private static ISymbol? Initialized(ISymbolInitializerOperation initializer)
            => initializer switch {
                IPropertyInitializerOperation { InitializedProperties: [var property] } => property,
                IFieldInitializerOperation { InitializedFields: [var field] } => field,
                _ => null,
            };

        private static IEnumerable<ISymbol> States(IParameterSymbol input, ILookup<ISymbol, ISymbol> held)
            => input.ContainingType.GetMembers(input.Name).Where(static member => member is IPropertySymbol or IFieldSymbol).Concat(held[input]);

        private static Diagnostic Reported((ISymbol Member, ISymbol State, SyntaxReference Site) stale,
            ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => Descriptors.s_staleInitializer.With(stale.Member.Locations[0], model,
                Recomputed(stale.Member, stale.Site, held, model, token), token, stale.Member.Name, stale.State.Name);

        private static ImmutableArray<Edit> Recomputed(ISymbol member, SyntaxReference site, ILookup<ISymbol, ISymbol> held, SemanticModel model, CancellationToken token)
            => member is IPropertySymbol { Type: { IsValueType: true } or { SpecialType: SpecialType.System_String } }
                && site.GetSyntax(token) is EqualsValueClauseSyntax {
                    Value: var value, Parent: PropertyDeclarationSyntax {
                        AccessorList.Accessors: [{ AttributeLists.Count: 0, Modifiers.Count: 0, Keyword.RawKind: (int)SyntaxKind.GetKeyword }],
                    } declaration
                }
                && model.GetOperation(value, token) is { } bound && Runtime.Total(bound)
                && bound.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                    .Where(static read => read.Parameter.ContainingSymbol is IMethodSymbol { MethodKind: MethodKind.Constructor }).ToImmutableArray() is var inputs
                && inputs.SelectMany(read => States(read.Parameter, held).Where(state => !Same(state, member)).Take(1).Select(state => Edits.Replace(read.Syntax, $"{state}")))
                    .ToImmutableArray() is var reads
                && reads.Length == inputs.Length
                    ? [Edits.Replace(declaration,
                        $"{Location.Create(declaration.SyntaxTree, TextSpan.FromBounds(declaration.SpanStart, declaration.Identifier.Span.End))} => {value};"), .. reads]
                    : [];
    }
}

public sealed class BypassedFactoryRule() : RuleSource(Descriptors.s_bypassedFactory) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        ConcurrentDictionary<IMethodSymbol, bool> throwing = new(SymbolEqualityComparer.Default);
        ImmutableArray<INamedTypeSymbol> outcomes = [.. new[] { package.Fin, package.Validation, package.Either, package.Option }.OfType<INamedTypeSymbol>()];
        return outcomes.IsEmpty ? [] : [new Rule.Operation([OperationKind.ObjectCreation], (found, analysis) => {
            if (found is IObjectCreationOperation { Constructor: { } constructor, Arguments: { IsEmpty: false } arguments } made
                && analysis.ContainingSymbol is IMethodSymbol { IsStatic: true, MethodKind: MethodKind.Ordinary,
                    ReturnType: INamedTypeSymbol { TypeArguments: [.., var produced] } outcome } factory
                && Same(factory.ContainingType, constructor.ContainingType) && Among(outcome, outcomes)
                    && SymbolEqualityComparer.Default.Equals(produced, constructor.ContainingType)
                && constructor.DeclaredAccessibility >= factory.DeclaredAccessibility && constructor.DeclaredAccessibility is not Accessibility.Private
                && Forwards(factory, [.. arguments.Select(static argument => Variable(Stripped(argument.Value)))], made)
                && !throwing.GetOrAdd(constructor.OriginalDefinition, held => Throws(held, analysis.CancellationToken)))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_bypassedFactory, made.Syntax.GetLocation(), Label(factory), constructor.ContainingType.Name));
        })];
    }

    private static bool Forwards(IMethodSymbol factory, ImmutableArray<ISymbol?> passed, IOperation made)
        => factory.Parameters.Length == passed.Length && factory.Parameters.All(input => passed.Contains(input, SymbolEqualityComparer.Default))
        && factory.Parameters.Any(input => References(made, input).Skip(1).Any());

    private static bool Throws(IMethodSymbol constructor, CancellationToken token)
        => constructor.DeclaringSyntaxReferences.Select(reference => reference.GetSyntax(token))
            .SelectMany(static declaration => declaration is TypeDeclarationSyntax type
                ? type.Members.SelectMany(static member => member switch {
                    PropertyDeclarationSyntax { Initializer: { } initializer } property when !property.Modifiers.Any(SyntaxKind.StaticKeyword)
                        => [initializer.Value],
                    FieldDeclarationSyntax field when !field.Modifiers.Any(SyntaxKind.StaticKeyword)
                        => field.Declaration.Variables.Select(static variable => variable.Initializer?.Value).OfType<ExpressionSyntax>(),
                    _ => [],
                }).Cast<SyntaxNode>().Concat(type.BaseList?.Types.OfType<PrimaryConstructorBaseTypeSyntax>() ?? [])
                : [declaration])
            .Any(static root => root.DescendantNodesAndSelf(static node => node is not (AnonymousFunctionExpressionSyntax or LocalFunctionStatementSyntax))
                .Any(static node => node is ThrowStatementSyntax or ThrowExpressionSyntax));
}

public sealed class StaticAppKitStateRule() : RuleSource(Descriptors.s_staticAppKitState) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => host.Type("T:AppKit.NSApplication") is { ContainingNamespace: var appKit, ContainingAssembly: var kit }
            ? [
                new Rule.Operation([OperationKind.FieldInitializer, OperationKind.PropertyInitializer], (found, analysis) => {
                    if (analysis.ContainingSymbol is { IsStatic: true } held
                        && Reached(found.ChildOperations, static operation => operation is IAnonymousFunctionOperation or INameOfOperation
                            ? Enumerable.Empty<IOperation>() : operation.ChildOperations)
                            .FirstOrDefault(part => part is IObjectCreationOperation or IInvocationOperation or IPropertyReferenceOperation
                                or IFieldReferenceOperation { Field.IsConst: false }
                                && Target(part)?.ContainingType is { } owner && Same(owner.ContainingAssembly, kit)
                                && SymbolEqualityComparer.Default.Equals(owner.ContainingNamespace, appKit)) is { } built)
                        analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_staticAppKitState, built.Syntax.GetLocation(), held.Name, built.Syntax));
                }),
            ]
            : [];
}
