using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.RhinoAccounts;

namespace Rasm.RhinoCommon.PlugIns.Licenses;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Entitlement {
    public sealed record Entitled(Option<string> Signature) : Entitlement;

    public sealed record Denied(Option<string> Reason) : Entitlement;

    public sealed record TransientFailure(Option<string> Reason) : Entitlement;

    public sealed record NotApplicable : Entitlement;
}

public sealed record Authorization(Seq<string> Scope) {
    public Option<string> Prompt { get; init; }
    public Option<NodaTime.Duration> MaxAge { get; init; }
    public bool ShowUI { get; init; }
    public Option<IProgress<RhinoAccoountsProgressInfo>> Progress { get; init; }

    internal Fin<Option<int>> Seconds => MaxAge.Traverse(static age => Conversions.Whole(age, NodaTime.Duration.FromSeconds(1))).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Accounts {

    // --- [ACCOUNT]

    public static IO<Option<T>> LoggedInUser<T>(Func<string, Image, T> read)
        => IO.lift(static () => RhinoApp.UserIsLoggedIn ? Conversions.Present(RhinoApp.LoggedInUserName) : Option<string>.None)
            .Bind(name => name.Traverse(present => use(Products.Of(static () => RhinoApp.LoggedInUserAvatar)).Map(avatar => read(present, avatar)).Bracket()).As());

    // --- [TOKENS]

    public static IO<Option<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)>> TryGetAuthTokens(string clientId, Option<Seq<string>> scope = default)
        => Products.Captured<SecretKey, Option<(IOpenIDConnectToken, IOAuth2Token)>>(RhinoAccountsManager.ExecuteProtectedCode,
            key => IO.lift(() => Optional(scope.Match(
                Some: requested => RhinoAccountsManager.TryGetAuthTokens(clientId, requested, key),
                None: () => RhinoAccountsManager.TryGetAuthTokens(clientId, key))).Map(static pair => pair.ToValueTuple())));

    public static IO<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)> GetAuthTokens(string clientId, string clientSecret, Option<Authorization> request = default)
        => IO.lift(request.Match(Some: static options => options.Seconds, None: static () => Fin.Succ(Option<int>.None)))
            .Bind(seconds => Protected((key, token) => request.Match(
                Some: options => RhinoAccountsManager.GetAuthTokensAsync(clientId, clientSecret, options.Scope, options.Prompt.ValueUnsafe(),
                    seconds.ToNullable(), options.ShowUI, options.Progress.ValueUnsafe(), key, token),
                None: () => RhinoAccountsManager.GetAuthTokensAsync(clientId, clientSecret, key, token))))
            .Map(static pair => pair.ToValueTuple());

    public static IO<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)> UpdateOpenIDConnectToken((IOpenIDConnectToken OpenId, IOAuth2Token OAuth) held)
        => Protected((key, token) => RhinoAccountsManager.UpdateOpenIDConnectTokenAsync(held.OpenId, held.OAuth, key, token)).Map(updated => (updated, held.OAuth));

    public static IO<Unit> RevokeAuthToken(IOAuth2Token oauth) => Protected((key, token) => RhinoAccountsManager.RevokeAuthTokenAsync(oauth, key, token).ToUnit());

    private static IO<T> Protected<T>(Func<SecretKey, CancellationToken, Task<T>> call)
        => cancelToken.Bind(token => Products.Captured<T>(
            answer => IO.liftAsync(() => RhinoAccountsManager.ExecuteProtectedCodeAsync(async key => answer(await call(key, token).ConfigureAwait(false))).ToUnit())));

    // --- [ENTITLEMENT]

    public static IO<Entitlement> CheckEntitlement
        => IO.lift(CloudHostUtils.CheckEntitlement)
            >> IO.lift(static Entitlement () => CloudHostUtils.AppliesToThisInstance switch {
                false => new Entitlement.NotApplicable(),
                true when StartupDenied(owner: null, out string reason) => new Entitlement.Denied(Conversions.Present(reason)),
                true when CloudHostUtils.IsEntitled => new Entitlement.Entitled(Conversions.Present(CloudHostUtils.Signature)),
                true => new Entitlement.TransientFailure(Conversions.Present(CloudHostUtils.DenyReason)),
            });

    [UnsafeAccessor(UnsafeAccessorKind.StaticMethod, Name = "IsStartupDenied")]
    private static extern bool StartupDenied([UnsafeAccessorType("Rhino.Runtime.CloudHostUtils, RhinoCommon")] object? owner, out string reason);
}
