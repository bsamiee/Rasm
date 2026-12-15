namespace Taraz.Analyzers.Templates;

internal sealed record Template(Delegate Call, params Delegate[] Written);

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
