#if RHINO_SHELL
using System;
#endif
using System.Collections.Generic;
using System.Reflection;
using System.Reflection.Metadata;

namespace Darbast.Sdk;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AssemblyMetadata {
    internal static IEnumerable<string?> AssemblyValues(this MetadataReader metadata, string key) {
        bool Matches(StringHandle name, StringHandle space)
            => metadata.StringComparer.Equals(name, nameof(AssemblyMetadataAttribute)) && metadata.StringComparer.Equals(space, typeof(AssemblyMetadataAttribute).Namespace!);

        foreach (CustomAttributeHandle handle in metadata.GetAssemblyDefinition().GetCustomAttributes()) {
            CustomAttribute attribute = metadata.GetCustomAttribute(handle);
            if (attribute.Constructor.Kind is not HandleKind.MemberReference) continue;
            EntityHandle parent = metadata.GetMemberReference((MemberReferenceHandle)attribute.Constructor).Parent;
            bool matches = parent.Kind switch {
                HandleKind.TypeReference => metadata.GetTypeReference((TypeReferenceHandle)parent) is var reference && Matches(reference.Name, reference.Namespace),
                HandleKind.TypeDefinition => metadata.GetTypeDefinition((TypeDefinitionHandle)parent) is var definition && Matches(definition.Name, definition.Namespace),
                _ => false,
            };
            if (!matches) continue;
            BlobReader reader = metadata.GetBlobReader(attribute.Value);
            if (reader.ReadUInt16() is 1 && string.Equals(reader.ReadSerializedString(), key, StringComparison.Ordinal)) yield return reader.ReadSerializedString();
        }
    }
}
