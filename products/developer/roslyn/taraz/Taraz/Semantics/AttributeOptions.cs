using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeOptions {
    extension(AttributeData? attribute) {
        internal TypedConstant Option(ISymbol? option)
            => attribute is { NamedArguments: { IsEmpty: false } arguments } && option is { Name: var name }
                ? arguments.FirstOrDefault(argument => string.Equals(argument.Key, name, StringComparison.Ordinal)).Value : default;
    }
}
