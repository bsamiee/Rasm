#nullable enable
namespace Taraz.Templates;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly struct Template(Delegate replacement, params Delegate[] patterns) {
    public Delegate Replacement { get; } = replacement;

    public Delegate[] Patterns { get; } = patterns;
}

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
