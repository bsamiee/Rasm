namespace Taraz.Analyzers.Templates;

internal sealed record Template(Delegate Call, params Delegate[] Written);

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id, string reason) : Attribute {
    public string Id { get; } = id;
    public string Reason { get; } = reason;
}
