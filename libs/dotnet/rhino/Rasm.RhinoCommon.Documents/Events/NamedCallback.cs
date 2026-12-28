using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record NamedCallback(string Name) {
    private const string HandledEntry = "handled";

    public IO<Unit> Register(Func<NamedParametersEventArgs, IO<Unit>> react)
        => Scopes.Acquired(IO.lift(() =>
                from valid in Fault.Unless(!string.IsNullOrEmpty(Name) && !Name.Contains('\0', StringComparison.Ordinal), RhinoReason.Unqualified, Name)
                from free in Fault.Unless(Registered(owner: null)?.ContainsKey(Name) is not true, RhinoReason.Taken, Name)
                let handler = new EventHandler<NamedParametersEventArgs>((_, args) => ignore(Session.Run(
                    (IO.lift(() => react(args)).Flatten() >> IO.lift(() => args.Set(HandledEntry, value: true))).OnMainThread, Name)))
                from registered in Try.lift(() => HostUtils.RegisterNamedCallback(Name, handler)).Run().MapFail(error => Remove(handler).Return(error))
                select handler).OnMainThread,
            handler => IO.lift(() => Remove(handler)).OnMainThread).Map(unit);

    [UnsafeAccessor(UnsafeAccessorKind.StaticField, Name = "_namedCallbacks")]
    private static extern ref Dictionary<string, EventHandler<NamedParametersEventArgs>>? Registered([UnsafeAccessorType("Rhino.Runtime.HostUtils, RhinoCommon")] object? owner);

    private Unit Remove(EventHandler<NamedParametersEventArgs> handler)
        => ReferenceEquals(Registered(owner: null)?.GetValueOrDefault(Name), handler) ? fun(() => HostUtils.RemoveNamedCallback(Name))() : unit;

    public static Option<Unit> Handled(NamedParametersEventArgs args) => Conversions.Present(args.TryGetBool(HandledEntry, out bool handled) && handled, unit);

    public IO<T> Call<T>(Action<NamedParametersEventArgs> arguments, Func<NamedParametersEventArgs, Option<T>> read)
        => (from args in use(static () => new NamedParametersEventArgs())
            from entered in IO.lift(() => arguments(args))
            from executed in IO.lift(() => Fault.Unless(HostUtils.ExecuteNamedCallback(Name, args), RhinoReason.Declined, Name))
            from value in IO.lift(Conversions.Required(read(args), subject: Name))
            select value).Bracket().OnMainThread;
}
