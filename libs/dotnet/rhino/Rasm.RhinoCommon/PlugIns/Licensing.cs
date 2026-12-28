using System.ComponentModel;
using System.Drawing;
using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;
using Rhino.Runtime.RhinoAccounts;
using Rhino.UI;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record LicenseDefinition(Either<LicenseBuildType, LicenseCapabilities> Request, Func<string, IO<LicenseData>> Validate) {
    public Option<string> TextMask { get; init; }

    [Description("Commands of the plug-in that refuse with the reason while no license is held. With none stated here, the plug-in loads with its license alone")]
    public Seq<CommandDefinition> Commands { get; init; }

    public Func<Option<LicenseLease>, IO<Unit>> LeaseChanged { get; init; } = static _ => unitIO;

    internal Fin<Seq<CommandDefinition>> Guarded(Seq<CommandDefinition> registered) {
        FrozenSet<string> licensed = Commands.Map(static command => command.EnglishName).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
        Seq<string> absent = toSeq(licensed.Except(registered.Map(static command => command.EnglishName), StringComparer.OrdinalIgnoreCase)).Strict();
        return Fault.Unless(absent.IsEmpty, RhinoReason.Missing, absent)
            .Map(_ => registered.Map(command => licensed.Contains(command.EnglishName) ? command with { Allowed = Licensing.Allowed >> command.Allowed } : command).Strict());
    }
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
    private sealed record Holding(HostSession Owner, LicenseDefinition License) {
        internal Atom<Fin<Unit>> State { get; } = Atom<Fin<Unit>>(Absent(Owner));

        internal Unit Settle(Fin<Unit> state)
            => State.Swap(_ => state).Match(
                Succ: _ => SessionLogger.Told(Owner, "License held"),
                Fail: error => SessionLogger.Told(Owner, $"License not held: {error.Message}"));

        internal static Error Absent(HostSession owner)
            => Fault.Of(RhinoReason.Missing, LocalText.Of("License of {0}", Conversions.Unset(owner.PlugIn.ToOption().Map(static plugIn => plugIn.Name))).Local);
    }

    private static readonly ConditionalWeakTable<HostSession, Holding> s_held = [];

    private static IO<Holding> Held
        => IO.lift(static () => Session.Current.Bind(static Fin<Holding> (owner) => s_held.TryGetValue(owner, out Holding? held)
            ? held
            : Fault.Of(RhinoReason.Unavailable, typeof(LicenseDefinition))));

    // --- [REQUESTS]

    internal static IO<Unit> Allowed => Held.Bind(static held => IO.lift(held.State.Value));

    internal static IO<Unit> Request(LicenseDefinition license)
        => (from owner in IO.lift(static () => Session.Current)
            from plugIn in IO.lift(owner.PlugIn)
            let held = new Holding(owner, license)
            from kept in IO.lift(() => s_held.AddOrUpdate(owner, held))
            from callbacks in Callbacks(held)
            from accepted in IO.lift(() => license.Request.Match(
                Left: build => plugIn.GetLicense(build, callbacks.Validate, callbacks.Lease),
                Right: capabilities => plugIn.GetLicense(capabilities, license.TextMask.ValueUnsafe(), callbacks.Validate, callbacks.Lease)))
            from settled in IO.lift(() => held.Settle(accepted ? unit : held.State.Value))
            from required in IO.lift(guard(accepted || !license.Commands.IsEmpty, Errors.Cancelled).ToFin())
            select unit).OnMainThread;

    // --- [STATUS]

    public static HostEvent<Option<LicenseStatus>> Status(Guid product)
        => HostEvent.Of<LicenseStateChangedEventArgs>(static handler => RhinoApp.LicenseStateChanged += handler, static handler => RhinoApp.LicenseStateChanged -= handler)
            .Choose(args => Some(args.CallingRhinoCommonAllowed ? Optional(LicenseUtils.GetOneLicenseStatus(product)) : Option<LicenseStatus>.None));

    public static IO<Seq<LicenseStatus>> All => IO.lift(static () => Conversions.Rows(LicenseUtils.GetLicenseStatus())).OnMainThread;

    public static IO<Option<(string Name, string Organization)>> Owner
        => IO.lift(static () => Session.PlugIn.Map(static Option<(string Name, string Organization)> (plugIn) =>
            plugIn.GetLicenseOwner(out string owner, out string organization) ? Some((Name: owner, Organization: organization)) : None)).OnMainThread;

    // --- [ACTIONS]

    public static IO<Unit> Enter(LicenseBuildType build, bool standalone)
        => (from interactive in RhinoProcess.Interactive
            from held in Held
            from plugIn in IO.lift(held.Owner.PlugIn)
            from callbacks in Callbacks(held)
            from entered in IO.lift(() => Fault.Unless(plugIn.AskUserForLicense(
                build, standalone, held.License.TextMask.ValueUnsafe(), RhinoEtoApp.MainWindow, callbacks.Validate, callbacks.Lease), RhinoReason.Declined, build))
            select held.Settle(unit)).OnMainThread;

    public static IO<Unit> Return(Option<Guid> product = default)
        => product.IsSome
            ? Asked(product, LicenseUtils.ReturnLicense)
            : (from held in Held
               from plugIn in IO.lift(held.Owner.PlugIn)
               from returned in Calls.Accepted(plugIn.ReturnLicense)
               select held.Settle(Holding.Absent(held.Owner))).OnMainThread;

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
        => IO.lift(static () => Session.PlugIn).Bind(plugIn => IO.lift(() => plugIn.SetLicenseCapabilities(textMask.ValueUnsafe(), capabilities, license))).OnMainThread;

    private static IO<Unit> Shown(Func<bool> dialog, [CallerMemberName] string operation = "")
        => (RhinoProcess.Interactive >> IO.lift(() => Fault.Unless(dialog(), RhinoReason.Declined, operation))).OnMainThread;

    private static IO<Unit> Asked(Option<Guid> product, Func<Guid, bool> request, [CallerMemberName] string operation = "")
        => Licensed(product).Bind(id => IO.lift(() => Fault.Unless(request(id), RhinoReason.Declined, (operation, id)))).OnMainThread;

    private static IO<Guid> Licensed(Option<Guid> product)
        => IO.lift(() => product.Match(
            Some: static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)),
            None: static () => Session.PlugIn.Map(static plugIn => plugIn.LicenseId)));

    // --- [CALLBACKS]

    private static IO<(ValidateProductKeyDelegate Validate, OnLeaseChangedDelegate Lease)> Callbacks(Holding held)
        => from icon in IconResource.PlugIn(held.Owner.Assembly).Traverse(static art => Icons.DrawingIcon(art, IconSlot.Banner)).As()
           select (Validate: (ValidateProductKeyDelegate)((productKey, out licenseData) => {
               Fin<LicenseData> result = held.Owner.Run(IO.lift(() => held.License.Validate(productKey)).Flatten(), nameof(LicenseDefinition.Validate));
               licenseData = result.IfFail(static error => new LicenseData { ErrorMessage = error.Messages() });
               return result.Match(Succ: static _ => ValidateResult.Success,
                   Fail: error => error.IsCancellation
                       ? ValidateResult.ErrorHideMessage
                       : ignore(held.State.Swap(state => state.IsFail ? error : state)).Return(ValidateResult.ErrorShowMessage));
           }), Lease: (OnLeaseChangedDelegate)((args, out answer) => {
               answer = icon.ValueUnsafe();
               Option<LicenseLease> lease = Kept(args);
               _ = held.Settle(lease.Map(static _ => unit).ToFin(Holding.Absent(held.Owner)));
               _ = held.Owner.Run(IO.lift(() => held.License.LeaseChanged(lease)).Flatten(), nameof(LicenseDefinition.LeaseChanged));
           }));

    [Description("Rhino frees a lease with its event, so a plug-in receives a copy it can hold")]
    private static Option<LicenseLease> Kept(LicenseLeaseChangedEventArgs args) {
        LicenseLease lent = args.Lease;
        Option<LicenseLease> kept = Conversions.Present(lent.LeaseId).Map(id => new LicenseLease(lent.ProductId, lent.GroupName, lent.GroupId, lent.UserName, lent.UserId,
            lent.ProductTitle, lent.ProductVersion, lent.ProductEdition, id, lent.IssuedAt, lent.Expiration, lent.RenewableUntil ?? DateTime.UnixEpoch));
        GC.KeepAlive(args);
        return kept;
    }
}

public static class Accounts {

    // --- [USER]

    public static IO<Option<T>> LoggedInUser<T>(Func<string, Image, T> read)
        => IO.lift(static () => RhinoApp.UserIsLoggedIn ? Conversions.Present(RhinoApp.LoggedInUserName) : Option<string>.None)
            .Bind(name => name.Traverse(present => use(Calls.Of(static () => RhinoApp.LoggedInUserAvatar)).Map(avatar => read(present, avatar)).Bracket()).As())
            .OnMainThread;

    // --- [TOKENS]

    public static IO<Option<(IOpenIDConnectToken OpenId, IOAuth2Token OAuth)>> TryGetAuthTokens(string clientId, Option<Seq<string>> scope = default)
        => Calls.Answered<SecretKey, Option<(IOpenIDConnectToken, IOAuth2Token)>>(RhinoAccountsManager.ExecuteProtectedCode,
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
        => Calls.Answered<T>(answer => IO.liftAsync(environment =>
            RhinoAccountsManager.ExecuteProtectedCodeAsync(async key => answer(await call(key, environment.Token).ConfigureAwait(false)))
                .ToUnit()));

    // --- [ENTITLEMENT]

    [Description("What the marketplace signed for this Rhino, or none where Rhino was not bought there. Fails as declined once the marketplace denied it, and as unavailable while it cannot tell")]
    public static IO<Option<string>> Entitlement
        => IO.lift(CloudHostUtils.CheckEntitlement)
            >> IO.lift(static Fin<Option<string>> () => CloudHostUtils.AppliesToThisInstance switch {
                false => Option<string>.None,
                true when CloudHostUtils.IsStartupDenied(out string reason) => Refused(RhinoReason.Declined, reason),
                true when CloudHostUtils.IsEntitled => Some(Conversions.Unset(Optional(CloudHostUtils.Signature))),
                true => Refused(RhinoReason.Unavailable, CloudHostUtils.DenyReason),
            });

    private static Error Refused(RhinoReason reason, string? said) => Fault.Of(reason, nameof(Entitlement), inner: Conversions.Present(said).Map(static text => Error.New(text)));
}
