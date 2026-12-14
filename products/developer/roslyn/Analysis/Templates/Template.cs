namespace Taraz.Analyzers.Templates;

/// <summary>One replacement: the call to write, then each hand-written form it replaces, as lambdas over the same parameters.</summary>
internal sealed record Template(Delegate Call, params Delegate[] Written);

/// <summary>Names the rule a method's templates report under, the method's summary stating why the call wins.</summary>
[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
