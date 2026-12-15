using System.Drawing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.RhinoAccounts;

namespace Rasm.RhinoCommon.PlugIns.Licenses;

// --- [MODELS] --------------------------------------------------------------------------

public closed record Entitlement {
    public sealed record Entitled(Option<string> Signature) : Entitlement;

    public sealed record Denied(Option<string> Reason) : Entitlement;

    public sealed record NotApplicable : Entitlement;
}

public sealed record AuthTokens(IOpenIDConnectToken OpenId, IOAuth2Token OAuth) {
    internal static AuthTokens Of(Tuple<IOpenIDConnectToken, IOAuth2Token> held) => new(held.Item1, held.Item2);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Accounts {

    // --- [ACCOUNT]

    public static IO<Option<T>> LoggedInUser<T>(Func<string, Image, T> read)
        => IO.lift(static () => Conversions.Present(RhinoApp.LoggedInUserName))
            .Bind(name => name.TraverseM(present => use(Products.Of(static () => RhinoApp.LoggedInUserAvatar)).Map(avatar => read(present, avatar)).Bracket()).As());

    // --- [TOKENS]

    public static IO<Option<AuthTokens>> TryGetAuthTokens(string clientId, Option<Seq<string>> scope = default)
        => Protected(key => Optional(scope.Match(
            Some: requested => RhinoAccountsManager.TryGetAuthTokens(clientId, requested, key),
            None: () => RhinoAccountsManager.TryGetAuthTokens(clientId, key))).Map(AuthTokens.Of));

    public static IO<AuthTokens> GetAuthTokens(string clientId, string clientSecret)
        => Protected((key, token) => RhinoAccountsManager.GetAuthTokensAsync(clientId, clientSecret, key, token)).Map(AuthTokens.Of);

    public static IO<AuthTokens> GetAuthTokens(
        string clientId, string clientSecret, Seq<string> scope, Option<string> prompt, Option<NodaTime.Duration> maxAge, bool showUI, Option<IProgress<RhinoAccoountsProgressInfo>> progress)
        => IO.lift(maxAge.Traverse(static age => Conversions.Whole(age, NodaTime.Duration.FromSeconds(1))).As())
            .Bind(seconds => Protected((key, token) => RhinoAccountsManager.GetAuthTokensAsync(
                clientId, clientSecret, scope, prompt.ValueUnsafe(), seconds.ToNullable(), showUI, progress.ValueUnsafe(), key, token)))
            .Map(AuthTokens.Of);

    public static IO<AuthTokens> UpdateOpenIDConnectToken(AuthTokens held)
        => Protected((key, token) => RhinoAccountsManager.UpdateOpenIDConnectTokenAsync(held.OpenId, held.OAuth, key, token)).Map(updated => held with { OpenId = updated });

    public static IO<Unit> RevokeAuthToken(IOAuth2Token oauth)
        => Protected((key, token) => RhinoAccountsManager.RevokeAuthTokenAsync(oauth, key, token).ToUnit());

    private static IO<T> Protected<T>(Func<SecretKey, T> call)
        => Products.Captured<SecretKey, T>(RhinoAccountsManager.ExecuteProtectedCode, key => IO.lift(() => call(key)));

    private static IO<T> Protected<T>(Func<SecretKey, CancellationToken, Task<T>> call)
        => cancelToken.Bind(token => Products.Captured<T>(
            answer => IO.liftAsync(() => RhinoAccountsManager.ExecuteProtectedCodeAsync(async key => answer(await call(key, token).ConfigureAwait(false))).ToUnit())));

    // --- [ENTITLEMENT]

    public static IO<Entitlement> CheckEntitlement
        => IO.lift(CloudHostUtils.CheckEntitlement)
            >> IO.lift(static Entitlement () => (CloudHostUtils.AppliesToThisInstance, CloudHostUtils.IsEntitled) switch {
                (false, _) => new Entitlement.NotApplicable(),
                (true, true) => new Entitlement.Entitled(Conversions.Present(CloudHostUtils.Signature)),
                (true, false) => new Entitlement.Denied(Conversions.Present(CloudHostUtils.DenyReason)),
            });
}
