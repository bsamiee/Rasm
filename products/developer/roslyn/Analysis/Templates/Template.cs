namespace Taraz.Analyzers.Templates;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Template(Delegate Call, params Delegate[] Written);

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
