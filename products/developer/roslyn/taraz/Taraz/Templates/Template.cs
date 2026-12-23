#nullable enable
namespace Taraz.Templates;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly struct Template {
    public Template(Delegate replacement, params Delegate[] patterns) { }
}

[AttributeUsage(AttributeTargets.Method)]
internal sealed class RuleAttribute(string id) : Attribute {
    public string Id { get; } = id;
}
