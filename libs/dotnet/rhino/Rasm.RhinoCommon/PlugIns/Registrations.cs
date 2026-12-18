using System.Reflection;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Engines;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.CustomRenderMeshes;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.PlugIns;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Registration {
    internal sealed record Scan(Type Type, IO<Unit> Prepared, Scanner Scanner) : Registration;

    internal sealed record Direct(Func<PlugIn, IO<Unit>> Register) : Registration;
}

[SmartEnum]
internal sealed partial class Scanner {
    public static readonly Scanner Contents = new(static (owner, assembly) => Registered(assembly, owner, RenderContent.RegisterContent));
    public static readonly Scanner Effects = new(static (owner, assembly) => Registered(assembly, owner, PostEffect.RegisterPostEffect));
    public static readonly Scanner Providers = new(static (owner, assembly) => IO.lift(() => LightManagerSupport.RegisterProviders(assembly, owner)));
    public static readonly Scanner Modes = new(static (owner, assembly) =>
        (from accepted in Scopes.Acquired(
             IO.lift(() => Conversions.Rows(RealtimeDisplayMode.RegisterDisplayModes(assembly, owner)).Map(static mode => mode.GetType()).Strict()),
             registered => unless(registered.IsEmpty,
                 IO.lift(() => RealtimeDisplayMode.UnregisterDisplayModes(new ScannedAssembly(assembly, [.. registered]), owner))).As())
         let missing = toSeq(assembly.GetExportedTypes().Except(accepted)).Strict()
         from complete in IO.lift(Fault.Unless(missing.IsEmpty, RhinoReason.Declined, missing))
         select unit).Scoped());

    [UseDelegateFromConstructor]
    public partial IO<Unit> Register(Guid owner, Assembly assembly);

    private static IO<Unit> Registered(Assembly assembly, Guid id, Func<Assembly, Guid, Type[]?> register)
        => IO.lift(() => toSeq(assembly.GetExportedTypes().Except(register(assembly, id) ?? [])).Strict() switch {
            { IsEmpty: true } => Fin.Succ(unit),
            var missing => Fault.Of(RhinoReason.Declined, missing),
        });
}

file sealed class ScannedAssembly(Assembly body, Type[] types) : Assembly {
    public override string? FullName => body.FullName;

    public override string Location => body.Location;

    public override AssemblyName GetName() => body.GetName();

    public override AssemblyName GetName(bool copiedName) => body.GetName(copiedName);

    public override object[] GetCustomAttributes(bool inherit) => body.GetCustomAttributes(inherit);

    public override object[] GetCustomAttributes(Type attributeType, bool inherit) => body.GetCustomAttributes(attributeType, inherit);

    public override bool IsDefined(Type attributeType, bool inherit) => body.IsDefined(attributeType, inherit);

    public override Type[] GetExportedTypes() => types;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Registrations {

    // --- [STATE]

    private static readonly Atom<(HashSet<Guid> Registered, bool Added)> s_userData = Atom((HashSet<Guid>(), false));

    // --- [ASSEMBLY]

    public static Registration Content<T>() where T : RenderContent => new Registration.Scan(typeof(T), unitIO, Scanner.Contents);

    public static Registration Effect<T>() where T : PostEffect => new Registration.Scan(typeof(T), unitIO, Scanner.Effects);

    public static Registration DefinedEffect<T>() where T : PostEffect, IEffectRegistration => new Registration.Scan(typeof(T), T.Prepare(), Scanner.Effects);

    public static Registration LightManager<T>() where T : LightManagerSupport, new() => new Registration.Scan(typeof(T), unitIO, Scanner.Providers);

    public static Registration DisplayMode<T>() where T : RealtimeDisplayModeClassInfo, new() => new Registration.Scan(typeof(T), unitIO, Scanner.Modes);

    // --- [TYPES]

    public static Registration MeshProvider<T>() where T : RenderMeshProvider, new()
        => new Registration.Direct(static plugIn =>
            (from provider in use(static () => new T())
             from registered in Calls.Accepted(() => RenderMeshProvider.RegisterProvider(provider, plugIn))
             select unit).Scoped());

    public static Registration Engine<T>() where T : RealtimeEngine<T>, IDefined<RealtimeDefinition>, new() => new Registration.Direct(static _ => RealtimeEngine.Register<T>());

    public static Registration Analysis<T>() where T : VisualAnalysisMode, new() => new Registration.Direct(static _ => Calls.Of(static () => VisualAnalysisMode.Register(typeof(T))).Map(unit));

    public static Registration UserData<T>() where T : UserData
        => new Registration.Direct(static plugIn =>
            typeof(T).Assembly == plugIn.Assembly && typeof(T).IsVisible && !typeof(T).IsAbstract
                ? unitIO
                : from name in IO.lift(Conversions.Required(typeof(T).FullName, subject: typeof(T)))
                  let id = Optional(typeof(T).GetCustomAttribute<ClassIdAttribute>(inherit: false))
                      .Bind(static attribute => Conversions.Present(attribute.Id))
                      .IfNone(typeof(T).GUID)
                  from claimed in s_userData.SwapIO(state => state.Registered.Contains(id)
                      ? (state.Registered, false)
                      : (state.Registered.Add(id), true))
                  from registered in when(claimed.Added,
                      IO.lift(() => {
                          RegisterNative(owner: null, name, typeof(T).GUID, id);
                          RegisterType(owner: null, typeof(T));
                      }).OnMainThread
                      | @catch(error => s_userData.SwapIO(state => (state.Registered.Remove(id), false)).Bind(_ => IO.fail<Unit>(error)))).As()
                  select unit);

    public static Registration CustomObject<T>() where T : RhinoObject, new() => new Registration.Direct(static _ => use(static () => new T()).Map(unit).Bracket());

    public static Registration ObjectManager<T>() where T : IDefined<ObjectManagerDefinition> => new Registration.Direct(static _ => T.Definition.Registered);

    // --- [REGISTRATION]

    internal static IO<Unit> Register(PlugIn plugIn, Assembly body, Seq<Registration> rows)
        => toSeq(rows.OfType<Registration.Scan>().GroupBy(static row => row.Scanner))
            .MapM(group => Scanned(body, group.Key, toSeq(group)))
            .Bind(_ => toSeq(rows.OfType<Registration.Direct>()).MapM(row => row.Register(plugIn)))
            .Map(unit);

    private static IO<Unit> Scanned(Assembly body, Scanner scanner, Seq<Registration.Scan> rows)
        => rows.MapM(static row => row.Prepared)
            .Bind(static _ => IO.lift(static () => Session.Product))
            .Bind(owner => scanner.Register(owner, new ScannedAssembly(body, [.. rows.Map(static row => row.Type).Distinct()])));

    // --- [HOST_MEMBERS]

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "RegisterType")]
    private static extern void RegisterType(UserData? owner, Type type);

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "ON_UserData_RegisterCustomUserData")]
    private static extern void RegisterNative([UnsafeAccessorType("UnsafeNativeMethods, RhinoCommon")] object? owner, string name, Guid type, Guid classId);
}
