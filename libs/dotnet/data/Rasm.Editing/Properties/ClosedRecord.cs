using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Reflection;
using System.Runtime.CompilerServices;

namespace Rasm.Editing.Properties;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ClosedRecord {
    private static readonly Func<Type, Seq<(string Name, string Identifier, object Item)>> s_members = memoUnsafe(static (Type root) => Held(root));

    // --- [TYPES]

    internal static Seq<Type> Below(Type root, LanguageExt.HashSet<Type> seen = default)
        => seen.Contains(root) ? [] : Derived(root).Bind(held => held.Cons(held.IsAbstract ? Below(held, seen.TryAdd(root)) : [])).Strict();

    private static Seq<Type> Derived(Type root)
        => toSeq(root.CustomAttributes)
            .Filter(static attribute => string.Equals(attribute.AttributeType.FullName, typeof(IsClosedTypeAttribute).FullName, StringComparison.Ordinal))
            .Bind(static attribute => toSeq(attribute.NamedArguments))
            .Filter(static argument => string.Equals(argument.MemberName, nameof(IsClosedTypeAttribute.DerivedTypes), StringComparison.Ordinal))
            .Bind(static argument => argument.TypedValue.Value switch {
                IEnumerable<CustomAttributeTypedArgument> entries => toSeq(entries).Choose(static entry => entry.Value is Type derived ? Some(derived) : None),
                _ => [],
            })
            .Map(held => held.IsGenericTypeDefinition ? held.MakeGenericType(root.GenericTypeArguments) : held);

    internal static bool Offers(Type root, Type held)
        => held is { IsAbstract: false, IsNestedPrivate: false, IsNestedFamily: false, IsNestedFamANDAssem: false } && (held.IsVisible || !root.IsVisible);

    internal static string Identifier(Type root, Type held)
        => held.DeclaringType is { } holder && Derives(holder, root) ? $"{Identifier(root, holder)}.{held.Name}" : held.Name;

    private static bool Derives(Type held, Type root) => held.BaseType is { } parent && (parent.HasSameMetadataDefinitionAs(root) || Derives(parent, root));

    // --- [MEMBERS]

    internal static Seq<(string Name, string Identifier, object Item)> Members(Type root) => s_members(root);

    private static Seq<(string Name, string Identifier, object Item)> Held(Type root) {
        Seq<Type> below = Below(root);
        return below.IsEmpty ? [] : toSeq((from owner in root.Cons(below.Filter(static held => held.IsAbstract))
                                           from member in toSeq(owner.GetMembers(BindingFlags.Public | BindingFlags.Static | BindingFlags.DeclaredOnly))
                                           from item in Read(root, member).ToSeq()
                                           where !Offers(root, item.GetType())
                                           select (Name: member.GetCustomAttribute<DisplayAttribute>()?.GetName() ?? StateShape.Worded(member.Name),
                                               Identifier: owner == root ? member.Name : $"{Identifier(root, owner)}.{member.Name}", Item: item)).DistinctBy(static row => row.Item)).Strict();
    }

    private static Option<object> Read(Type root, MemberInfo member)
        => member switch {
            PropertyInfo { GetMethod.IsPublic: true } property when property.PropertyType.IsAssignableTo(root) && property.GetIndexParameters() is []
                => Try.lift(() => property.GetValue(obj: null)).Run().ToOption().Bind(static held => Optional(held)),
            FieldInfo field when field.FieldType.IsAssignableTo(root) => Optional(field.GetValue(obj: null)),
            _ => None,
        };
}
