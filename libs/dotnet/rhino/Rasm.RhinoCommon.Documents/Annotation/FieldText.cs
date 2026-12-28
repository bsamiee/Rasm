using System.Globalization;
using System.Linq.Expressions;
using System.Text.RegularExpressions;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [TYPES] ---------------------------------------------------------------------------

file sealed class FieldCalls : ExpressionVisitor {
    private bool _found;

    internal static bool In(Expression node) {
        FieldCalls calls = new();
        _ = calls.Visit(node);
        return calls._found;
    }

    protected override Expression VisitMethodCall(MethodCallExpression node) {
        _found |= node.Method.DeclaringType == typeof(TextFields);
        return base.VisitMethodCall(node);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static partial class FieldText {
    private const char Mark = '\uffff';

    private static readonly Seq<string> s_refused = ["import", "exec", "clr"];
    private static readonly string s_percent = $"%<{Quoted("%")}>%";
    private static readonly HashMap<ExpressionType, string> s_operators = HashMap(
        (ExpressionType.Add, "+"), (ExpressionType.Subtract, "-"), (ExpressionType.Multiply, "*"), (ExpressionType.Divide, "/"));

    // --- [FORMULAS]

    public static Fin<string> Of(Expression<Func<FormattableString>> text)
        => from written in text.Body is MethodCallExpression { Arguments: [ConstantExpression { Value: string format }, var values] }
               ? Fin.Succ((Format: format, Holes: values is NewArrayExpression array ? toSeq(array.Expressions) : Seq<Expression>()))
               : Fault.Of(RhinoReason.Unsupported, text.ToString())
           from formulas in written.Holes.Traverse(static hole => FieldCalls.In(hole) ? Formula(hole).Map(Some) : Option<string>.None).As()
           select string.Format(CultureInfo.InvariantCulture, written.Format, [
                   .. written.Holes.Zip(formulas, static (hole, formula) => formula.Match<object>(Some: static found => $"{Mark}<{found}>{Mark}", None: () => Value(hole) ?? "")),
               ])
               .Replace("%", s_percent, StringComparison.Ordinal)
               .Replace(Mark, '%');

    public static IO<string> Follow<TArgs>(RhinoDoc doc, string key, HostEvent<TArgs> changed, Func<RhinoDoc, string> read) {
        IO<Unit> write = IO.lift(() => read(doc)).OnMainThread
            .Bind(value => UserText.Write(doc, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>((key, Some(value)))));
        return from text in IO.lift(Of(() => $"{TextFields.DocumentText(key)}"))
               from written in write
               from followed in changed.PerTurn().Within(_ => write)
               select text;
    }

    private static Fin<string> Formula(Expression node)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert, Operand: var operand, Type: var type } =>
                Formula(operand).Map(value => type == typeof(double) ? $"float({value})" : value),
            MethodCallExpression { Method: var method, Arguments: var arguments } when method.DeclaringType == typeof(TextFields) =>
                toSeq(arguments).Traverse(Formula).As().Map(values => $"{method.Name}({string.Join(',', values)})"),
            BinaryExpression { NodeType: var kind, Left: var left, Right: var right } when s_operators.ContainsKey(kind) =>
                (Formula(left), Formula(right)).Apply((first, second) => $"({first}{s_operators[kind]}{second})").As(),
            _ when FieldCalls.In(node) => Fault.Of(RhinoReason.Unsupported, node.ToString()),
            _ => Value(node) switch {
                null => "None",
                string text => Quoted(text),
                IFormattable number => number.ToString(format: null, CultureInfo.InvariantCulture),
                var other => Quoted($"{other}"),
            },
        };

    private static object? Value(Expression node) => Expression.Lambda<Func<object?>>(Expression.Convert(node, typeof(object))).Compile(preferInterpretation: true)();

    private static string Quoted(string text)
        => s_refused.Fold($"u\"{string.Concat(text.Select(static unit => unit switch {
            '\\' => @"\\",
            '"' => "\\\"",
            '%' => @"\x25",
            '\r' => @"\r",
            '\n' => @"\n",
            '\t' => @"\t",
            < ' ' => $"\\x{(int)unit:x2}",
            _ => unit.ToString(CultureInfo.InvariantCulture),
        }))}\"", static (held, word) => held.Replace(word, $"\\x{(int)word[0]:x2}{word[1..]}", StringComparison.Ordinal));

    // --- [EVALUATION]

    public static IO<string> Format(RhinoDoc doc, string text, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => Calls.Accepted(() => (TextFields.TryFormat(text, doc, obj.ValueUnsafe(), topParent.ValueUnsafe(), immediateParent.ValueUnsafe(), out string result), result)).OnMainThread;

    public static IO<Option<string>> Evaluate(
        RhinoDoc doc, string formula, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => Format(doc, formula, obj, topParent, immediateParent).Map(static text => Some(text).Filter(Known));

    public static IO<Seq<Option<string>>> Parse(RhinoDoc doc, string text)
        => Calls.Accepted(() => (TextFields.TryParse(string.Concat(Fields.Matches(text).Select(static field => field.Value).Where(static field => field != s_percent)),
                doc, out System.Collections.Generic.List<string> values), values))
            .Map(static values => toSeq(values).Map(static value => Optional(value).Filter(Known)).Strict()).OnMainThread;

    private static bool Known(string value) => value is not ("####" or "#####");

    [GeneratedRegex("%<.*?>%", RegexOptions.CultureInvariant | RegexOptions.Singleline)]
    private static partial Regex Fields { get; }
}
