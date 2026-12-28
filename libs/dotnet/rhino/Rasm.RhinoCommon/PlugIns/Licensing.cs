using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.RhinoAccounts;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union LicenseRequest(LicenseBuildType, LicenseCapabilities);

public sealed record LicenseDefinition(LicenseRequest Request, Func<string, IO<LicenseData>> Validate, Func<Option<LicenseLease>, IO<Unit>> LeaseChanged) {
    public Option<string> TextMask { get; init; }
}

public enum EntitlementState {
    Entitled,
    Denied,
    TransientFailure,
    NotApplicable,
}

public sealed record Authorization(Seq<string> Scope) {
    public Option<string> Prompt { get; init; }
    public Option<NodaTime.Duration> MaxAge { get; init; }
    public bool ShowUI { get; init; }
    public Option<IProgress<RhinoAccoountsProgressInfo>> Progress { get; init; }

    internal Fin<Option<int>> Seconds => MaxAge.Traverse(static age => Conversions.Whole(age, NodaTime.Duration.FromSeconds(1))).As();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Licensing {
    private static readonly AtomHashMap<HostSession, (HostMembers Members, Option<LicenseDefinition> License)> s_bound =
        AtomHashMap<HostSession, (HostMembers, Option<LicenseDefinition>)>();

    internal static IO<Unit> Held(HostSession owner, HostMembers members, Option<LicenseDefinition> license)
        => Scopes.Released(() => s_bound.Remove(owner)) >> IO.lift(() => s_bound.AddOrUpdate(owner, (members, license)));

    private static IO<(HostMembers Members, Option<LicenseDefinition> License)> Bound
        => IO.lift(static () => Session.Current
            .Bind(static owner => s_bound.Find(owner).ToFin(Fault.Of(RhinoReason.Unavailable, owner.Assembly))));

    // --- [REQUESTS]

    internal static IO<Unit> Request(HostMembers members, LicenseDefinition license)
        => Callbacks(license).Bind(callbacks => IO.lift(() => guard(license.Request switch {
            LicenseBuildType build => members.GetLicenseByBuildType(build, callbacks.Validate, callbacks.Lease),
            LicenseCapabilities capabilities => members.GetLicense(capabilities, license.TextMask.ValueUnsafe(), callbacks.Validate, callbacks.Lease),
            null => false,
        }, Errors.Cancelled).ToFin())).OnMainThread;

    // --- [STATUS]

    public static HostEvent<Option<LicenseStatus>> Status(Guid product)
        => HostEvent.Of<LicenseStateChangedEventArgs>(static handler => RhinoApp.LicenseStateChanged += handler, static handler => RhinoApp.LicenseStateChanged -= handler)
            .Choose(args => Some(args.CallingRhinoCommonAllowed ? Optional(LicenseUtils.GetOneLicenseStatus(product)) : Option<LicenseStatus>.None));

    public static IO<Seq<LicenseStatus>> All => IO.lift(static () => Conversions.Rows(LicenseUtils.GetLicenseStatus())).OnMainThread;

    public static IO<Option<(string Name, string Organization)>> Owner
        => Bound.Bind(static bound => IO.lift(() => bound.Members.GetLicenseOwner(out string owner, out string organization) ? Some((owner, organization)) : None)).OnMainThread;

    // --- [ACTIONS]

    public static IO<Unit> Enter(LicenseBuildType build, bool standalone)
        => (from interactive in RhinoProcess.Interactive
            from bound in Bound
            from license in IO.lift(bound.License.ToFin(Fault.Of(RhinoReason.Missing, typeof(LicenseDefinition))))
            from callbacks in Callbacks(license)
            from entered in IO.lift(() => Fault.Unless(bound.Members.AskUserForLicense(
                build, standalone, license.TextMask.ValueUnsafe(), RhinoEtoApp.MainWindow, callbacks.Validate, callbacks.Lease), RhinoReason.Declined, build))
            select entered).OnMainThread;

    public static IO<Unit> Return(Option<Guid> product = default)
        => product.IsSome
            ? Asked(product, LicenseUtils.ReturnLicense)
            : Bound.Bind(static bound => IO.lift(() => Fault.Unless(bound.Members.ReturnLicense(), RhinoReason.Declined, nameof(Return)))).OnMainThread;

    public static IO<Unit> CheckOut(Option<Guid> product = default) => Asked(product, LicenseUtils.CheckOutLicense);

    public static IO<Unit> CheckIn(Option<Guid> product = default) => Asked(product, LicenseUtils.CheckInLicense);

    public static IO<Unit> Convert(Option<Guid> product = default) => Asked(product, LicenseUtils.ConvertLicense);

    public static IO<Unit> Delete(Option<Guid> product = default) => Asked(product, LicenseUtils.DeleteLicense);

    public static IO<Unit> ChangeKey(Option<Guid> product = default)
        => RhinoProcess.Interactive >> IO.lift(() => product.Match(Some: Fin.Succ, None: static () => Session.Product)).Bind(id => Asked(id, RhinoApp.ChangeLicenseKey));

    public static IO<Unit> Buy(Option<Guid> product = default)
        => (RhinoProcess.Interactive >> Licensed(product).Bind(static id => IO.lift(() => LicenseUtils.ShowBuyLicenseUi(id)))).OnMainThread;

    public static IO<Unit> Validate(string cdkey) => Shown(() => LicenseUtils.ShowLicenseValidationUi(cdkey));

    public static IO<Unit> LogIn => Shown(LicenseUtils.LoginToCloudZoo);

    public static IO<Unit> LogOut => Shown(LicenseUtils.LogoutOfCloudZoo);

    public static IO<Unit> SetCapabilities(LicenseCapabilities capabilities, Guid license, Option<string> textMask = default)
        => Bound.Bind(bound => IO.lift(() => bound.Members.SetLicenseCapabilities(textMask.ValueUnsafe(), capabilities, license))).OnMainThread;

    private static IO<Unit> Shown(Func<bool> dialog, [CallerMemberName] string operation = "")
        => (RhinoProcess.Interactive >> IO.lift(() => Fault.Unless(dialog(), RhinoReason.Declined, operation))).OnMainThread;

    private static IO<Unit> Asked(Option<Guid> product, Func<Guid, bool> request, [CallerMemberName] string operation = "")
        => Licensed(product).Bind(id => IO.lift(() => Fault.Unless(request(id), RhinoReason.Declined, (operation, id)))).OnMainThread;

    private static IO<Guid> Licensed(Option<Guid> product)
        => IO.lift(() => product.Match(
            Some: static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)),
            None: static () => Session.PlugIn.Map(static plugIn => plugIn.LicenseId)));

    // --- [CALLBACKS]

    private static IO<(ValidateProductKeyDelegate Validate, OnLeaseChangedDelegate Lease)> Callbacks(LicenseDefinition license)
        => from owner in IO.lift(static () => Session.Current)
           let glyph = IconResource.PlugIn(owner.Assembly)
           from icon in glyph.Traverse(static art => Icons.DrawingIcon(art, IconSlot.Banner)).As()
           select (Validate: (ValidateProductKeyDelegate)((productKey, out licenseData) => {
               Fin<LicenseData> result = owner.Run(IO.lift(() => license.Validate(productKey)).Flatten(), nameof(LicenseDefinition.Validate));
               licenseData = result.IfFail(static error => new LicenseData { ErrorMessage = error.Messages() });
               return result.Match(Succ: static _ => ValidateResult.Success,
                   Fail: static error => error.IsCancellation ? ValidateResult.ErrorHideMessage : ValidateResult.ErrorShowMessage);
           }), Lease: (OnLeaseChangedDelegate)((args, out answer) => {
               answer = icon.ValueUnsafe();
               _ = owner.Run(IO.lift(() => license.LeaseChanged(args.Lease is { LeaseId.Length: > 0 } lease ? Some(lease) : None)).Flatten(),
                   nameof(LicenseDefinition.LeaseChanged));
           }));
}

public static class Accounts {

    // --- [USER]

    public static IO<Option<T>> LoggedInUser<T>(Func<string, Image, T> read)
        => IO.lift(static () => RhinoApp.UserIsLoggedIn ? Conversions.Present(RhinoApp.LoggedInUserName) : Option<string>.None)
            .Bind(name => name.Traverse(present => use(Calls.Of(static () => RhinoApp.LoggedInUserAvatar)).Map(avatar => read(present, avatar)).Bracket()).As())
            .OnMainThread;

    // --- [TOKENS]

    public static IO<Option<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)>> TryGetAuthTokens(string clientId, Option<Seq<string>> scope = default)
        => Calls.Captured<SecretKey, Option<(IOpenIDConnectToken, IOAuth2Token)>>(RhinoAccountsManager.ExecuteProtectedCode,
            key => IO.lift(() => Optional(scope.Match(
                Some: requested => RhinoAccountsManager.TryGetAuthTokens(clientId, requested, key),
                None: () => RhinoAccountsManager.TryGetAuthTokens(clientId, key))).Map(static pair => pair.ToValueTuple())));

    public static IO<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)> GetAuthTokens(string clientId, string clientSecret, Option<Authorization> request = default)
        => when(request.Exists(static options => options.ShowUI), RhinoProcess.Interactive).As()
            >> IO.lift(request.Match(Some: static options => options.Seconds, None: static () => Option<int>.None))
                .Bind(seconds => Protected((key, token) => request.Match(
                    Some: options => RhinoAccountsManager.GetAuthTokensAsync(clientId, clientSecret, options.Scope, options.Prompt.ValueUnsafe(),
                        seconds.ToNullable(), options.ShowUI, options.Progress.ValueUnsafe(), key, token),
                    None: () => RhinoAccountsManager.GetAuthTokensAsync(clientId, clientSecret, key, token))))
                .Map(static pair => pair.ToValueTuple());

    public static IO<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)> UpdateOpenIDConnectToken((IOpenIDConnectToken OpenId, IOAuth2Token OAuth) held)
        => Protected((key, token) => RhinoAccountsManager.UpdateOpenIDConnectTokenAsync(held.OpenId, held.OAuth, key, token)).Map(updated => (updated, held.OAuth));

    public static IO<Unit> RevokeAuthToken(IOAuth2Token oauth) => Protected((key, token) => RhinoAccountsManager.RevokeAuthTokenAsync(oauth, key, token).ToUnit());

    private static IO<T> Protected<T>(Func<SecretKey, CancellationToken, Task<T>> call)
        => Calls.Captured<T>(answer => IO.liftAsync(environment =>
            RhinoAccountsManager.ExecuteProtectedCodeAsync(async key => answer(await call(key, environment.Token).ConfigureAwait(false)))
                .ToUnit()));

    // --- [ENTITLEMENT]

    public static IO<(EntitlementState State, Option<string> Detail)> CheckEntitlement
        => IO.lift(CloudHostUtils.CheckEntitlement)
            >> IO.lift(static (EntitlementState State, Option<string> Detail) () => CloudHostUtils.AppliesToThisInstance switch {
                false => (EntitlementState.NotApplicable, None),
                true when CloudHostUtils.IsStartupDenied(out string reason) => (EntitlementState.Denied, Conversions.Present(reason)),
                true when CloudHostUtils.IsEntitled => (EntitlementState.Entitled, Conversions.Present(CloudHostUtils.Signature)),
                true => (EntitlementState.TransientFailure, Conversions.Present(CloudHostUtils.DenyReason)),
            });
}
