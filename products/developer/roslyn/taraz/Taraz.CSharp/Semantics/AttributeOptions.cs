using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Semantics;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AttributeOptions {
    extension(AttributeData? attribute) {
        internal TypedConstant Option(ISymbol? option) => attribute?.NamedArguments.FirstOrDefault(argument => string.Equals(argument.Key, option?.Name, StringComparison.Ordinal)).Value ?? default;
    }
}
