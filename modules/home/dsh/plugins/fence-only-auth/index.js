/**
 * dsh-fence-only-auth — admit every request that already passed the Host/Origin
 * fence.
 *
 * ## Why this exists
 *
 * Up to 0.2.2 the browser-cookie check lived inside
 * @deepseek-ai/dsh-client-connection's `admit()` body, so "内部网络不要 token"
 * could only be expressed by rewriting that compiled function. That held until
 * 0.2.3-alpha.2, which moved credential verification out into the
 * `connection.authentication` registry. Both entry points now read:
 *
 *   admit(request):            fence -> disposed -> authentication.authenticate(request)
 *   webserver/authorize:       fence -> anonymous route? allow : authentication.authenticate(…)
 *
 * and the registry documents itself as "credential verification, independent of
 * Connection's transport and source policy" — the source policy is applied by
 * the caller, before the registry. So an unconditional provider is precisely
 * "no credential required behind the fence"; the fence (loopback / bind address
 * / trustedHosts, same-origin) stays the only gate, which is what this
 * deployment wants.
 *
 * ## Why a provider instead of the old patch
 *
 * The patch reached into `admit()`'s body and had to be re-derived on every
 * upstream rewrite of that function (0.2.1-alpha.4, then 0.2.3-alpha.2). The
 * registry is a supported extension point — @deepseek-ai/dsh-host-authentication-desktop
 * registers the same shape — and a provider that drifts fails loudly (inject
 * stays unresolved, createPeer/register are missing) instead of silently
 * reinstating token login.
 *
 * ## What this does NOT replace
 *
 * The default @deepseek-ai/dsh-host-authentication-token row stays mounted:
 * requests carrying its browser cookie or an API operator credential are still
 * verified (and the `?token=` entry printed by `dsh web` keeps working), because
 * providers are tried in registration order and a cookie holder is answered
 * before this one. This provider only covers everything else.
 */

/** Cordis plugin name used by loader diagnostics. */
export const name = "fence-only-auth";

/**
 * `connection` owns Peer creation, `connection.authentication` the registry.
 * Injecting both is what makes the registration live exactly as long as this
 * plugin: the registry ties it to the calling scope.
 */
export const inject = ["connection", "connection.authentication"];

/**
 * Register one owner Peer as the verifier of last resort.
 *
 * `authenticate()` answers unconditionally on purpose: by contract it is only
 * reached for requests that already satisfied the source policy, and the
 * caller drops the Peer if it was disposed meanwhile.
 *
 * @param ctx - plugin context (cordis).
 */
export function apply(ctx) {
	const peer = ctx.connection.createPeer({ principal: { kind: "owner" } });
	ctx.connection.authentication.register({
		authenticate() {
			return peer;
		},
	});
}
