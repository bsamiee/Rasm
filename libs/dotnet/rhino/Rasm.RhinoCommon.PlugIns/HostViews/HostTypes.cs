using System.ComponentModel;
using System.Globalization;
using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.PlugIns.HostViews;

[assembly: InternalsVisibleTo(nameof(HostTypes))]

namespace Rasm.RhinoCommon.PlugIns.HostViews;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class HostTypes {
    private static readonly AtomHashMap<(Type Host, Guid Id), Lazy<Type>> s_identified = AtomHashMap<(Type Host, Guid Id), Lazy<Type>>();

    [Description("Public class Rhino creates by itself and finds by its Guid. Asked again for the same id it answers the same class, and what Rhino creates from then on holds the newest arguments")]
    public static Type Identified<THost>(Guid id, string name, params Seq<object> bound) where THost : class
        => Bound<THost>(s_identified.FindOrAdd((typeof(THost), id), () => new Lazy<Type>(() => Derived<THost>(name,
            new CustomAttributeBuilder(typeof(GuidAttribute).GetConstructors()[0], [id.ToString("D", CultureInfo.InvariantCulture)]), bound))).Value, bound);

    [Description("Public class over a host class. Its constructor takes the parameters left after the bound arguments, which every instance receives first")]
    public static Type Derived<THost>(string name, CustomAttributeBuilder attribute, params Seq<object> bound) where THost : class {
        TypeBuilder type = AssemblyBuilder.DefineDynamicAssembly(new AssemblyName(nameof(HostTypes)), AssemblyBuilderAccess.Run)
            .DefineDynamicModule(nameof(HostTypes))
            .DefineType(name, TypeAttributes.Public | TypeAttributes.Sealed, typeof(THost));
        type.SetCustomAttribute(attribute);
        Seq<ParameterInfo> parameters = Parameters<THost>();
        Seq<Type> taken = parameters.Skip(bound.Count).Map(static parameter => parameter.ParameterType).Strict();
        ILGenerator built = type.DefineConstructor(MethodAttributes.Public, CallingConventions.HasThis, [.. taken]).GetILGenerator();
        built.Emit(OpCodes.Ldarg_0);
        parameters.Take(bound.Count).Iter(parameter =>
            built.Emit(OpCodes.Ldsfld, type.DefineField(parameter.Name!, parameter.ParameterType, FieldAttributes.Public | FieldAttributes.Static)));
        toSeq(Enumerable.Range(1, taken.Count)).Iter(position => built.Emit(OpCodes.Ldarg, (short)position));
        built.Emit(OpCodes.Call, Inherited<THost>());
        built.Emit(OpCodes.Ret);
        return Bound<THost>(type.CreateType(), bound);
    }

    private static Type Bound<THost>(Type type, Seq<object> bound) where THost : class
        => Parameters<THost>().Zip(bound).Iter(held => type.GetField(held.First.Name!)!.SetValue(obj: null, held.Second)).Return(type);

    private static Seq<ParameterInfo> Parameters<THost>() where THost : class => toSeq(Inherited<THost>().GetParameters()).Strict();

    private static ConstructorInfo Inherited<THost>() where THost : class => typeof(THost).GetConstructors(BindingFlags.Instance | BindingFlags.NonPublic)[0];
}
