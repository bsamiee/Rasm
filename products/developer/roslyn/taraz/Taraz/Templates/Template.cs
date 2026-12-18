namespace Taraz.Templates;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Template(Delegate Replacement, params Delegate[] Patterns);

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
