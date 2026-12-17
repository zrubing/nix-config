window.__ModuleLoader__.load({
	id: "@local/dsh-web-browseros",
	factory: (require) => {
		var module = { exports: {} };
		var exports = module.exports;
		Object.defineProperty(exports, Symbol.toStringTag, { value: "Module" });
		const React = require("react");
		const h = React.createElement;

		const NS = "webBrowseros";
		const SEARCH_PROVIDER_ID = "browseros";
		const FETCH_PROVIDER_ID = "browseros";
		const LEGACY_SEARCH_PROVIDER_ID = "deepseek-route";
		const LEGACY_FETCH_PROVIDER_ID = "http";

		/** Simplified Chinese dictionary (key-set source of truth). */
		const zh = {
			"title": "BrowserOS neo 网页工具",
			"description": "用 BrowserOS neo 接管 web_search 与 web_fetch。打开开关后立即生效（下一次工具调用起），无需重启；关闭则回到默认 provider。",
			"switch.aria": "切换 Web provider 模式",
			"mode.on": "BrowserOS neo 模式",
			"mode.on.desc": "web_search 与 web_fetch 都通过本机 BrowserOS neo 执行。",
			"mode.off": "默认 provider 模式",
			"mode.off.desc": "web_search 使用 DeepSeek 搜索路由，web_fetch 使用 HTTP 抓取。",
			"mode.mixed": "混合模式",
			"mode.mixed.desc": "两个工具当前使用不同 provider；打开开关会把两者都切到 BrowserOS neo。",
			"providers": "web_search：{search} · web_fetch：{fetch}",
			"fallback": "自动（未指定）",
			"status.loading": "正在读取 Web 配置…",
			"status.unavailable": "当前宿主未提供 web 配置，无法切换。",
			"status.readonly": "当前宿主配置为只读，无法切换。",
			"status.saving": "正在切换…",
			"error.rejected": "宿主拒绝了这次修改。",
			"error.failed": "切换失败：{message}"
		};
		/** English dictionary, checked complete against the zh key set. */
		const en = {
			"title": "BrowserOS neo web tools",
			"description": "Route web_search and web_fetch through BrowserOS neo. The switch applies immediately (starting with the next tool call) and needs no restart; turn it off to return to the default providers.",
			"switch.aria": "Switch web provider mode",
			"mode.on": "BrowserOS neo mode",
			"mode.on.desc": "web_search and web_fetch both run through the local BrowserOS neo browser.",
			"mode.off": "Default provider mode",
			"mode.off.desc": "web_search uses the DeepSeek search route and web_fetch uses HTTP fetching.",
			"mode.mixed": "Mixed mode",
			"mode.mixed.desc": "The two tools currently use different providers; switching on moves both to BrowserOS neo.",
			"providers": "web_search: {search} · web_fetch: {fetch}",
			"fallback": "automatic (unset)",
			"status.loading": "Reading web settings…",
			"status.unavailable": "This host does not serve web settings, so the switch is unavailable.",
			"status.readonly": "Host settings are read-only; the switch is unavailable.",
			"status.saving": "Switching…",
			"error.rejected": "The host rejected this change.",
			"error.failed": "Switch failed: {message}"
		};

		const CSS = `
.wbx-section{display:flex;flex-direction:column;gap:16px;padding:4px 0 24px;color:var(--dsw-alias-label-primary)}
.wbx-heading{display:flex;flex-direction:column;gap:6px}
.wbx-title{margin:0;font-size:18px;line-height:26px;font-weight:600}
.wbx-description{margin:0;color:var(--dsw-alias-label-tertiary);font-size:13px;line-height:20px}
.wbx-row{display:flex;align-items:center;justify-content:space-between;gap:16px;padding:14px 16px;border:1px solid var(--dsw-alias-border-l2);border-radius:12px;background:var(--dsw-alias-bg-module-platform)}
.wbx-copy{min-width:0;display:flex;flex-direction:column;gap:4px}
.wbx-label{font-size:14px;line-height:20px;font-weight:500}
.wbx-hint{font-size:12px;line-height:18px;color:var(--dsw-alias-label-tertiary)}
.wbx-meta{font-size:12px;line-height:18px;color:var(--dsw-alias-label-caption);font-family:ui-monospace,SFMono-Regular,Menlo,monospace;word-break:break-word}
.wbx-switch{position:relative;flex:none;width:42px;height:24px;box-sizing:border-box;padding:0;border:1px solid var(--dsw-alias-border-l3);border-radius:999px;background:var(--dsw-alias-interactive-bg-hover);cursor:pointer;outline:none;transition:background .15s,border-color .15s}
.wbx-switch:hover:not(:disabled){border-color:var(--dsw-alias-label-tertiary)}
.wbx-switch:focus-visible{box-shadow:0 0 0 2px var(--dsw-alias-border-l3)}
.wbx-switch:disabled{cursor:default;opacity:.55}
.wbx-switchOn{background:var(--dsw-alias-label-primary);border-color:transparent}
.wbx-thumb{position:absolute;top:2px;left:2px;width:18px;height:18px;border-radius:50%;background:var(--dsw-alias-label-tertiary);transition:transform .15s,background .15s}
.wbx-switchOn .wbx-thumb{transform:translateX(18px);background:var(--dsw-specific-menu)}
.wbx-note{font-size:12px;line-height:18px;color:var(--dsw-alias-label-tertiary)}
.wbx-error{padding:8px 10px;border-radius:8px;background:var(--dsw-alias-interactive-bg-hover-danger);color:var(--dsw-alias-state-error-primary);font-size:12px;line-height:18px}
`;

		/** Settings section with the single web-provider mode switch. */
		function BrowserosSettings(props) {
			const t = props.t;
			const webForm = props.webForm;
			const [saving, setSaving] = React.useState(false);
			const [error, setError] = React.useState(null);
			const subscribe = React.useCallback(listener => webForm.subscribe(listener), [webForm]);
			const getSnapshot = React.useCallback(() => webForm.getSnapshot(), [webForm]);
			const snapshot = React.useSyncExternalStore(subscribe, getSnapshot);
			const value = (snapshot && snapshot.value) || {};
			const search = typeof value.searchProvider === "string" ? value.searchProvider : "";
			const fetchProvider = typeof value.fetchProvider === "string" ? value.fetchProvider : "";
			const isOn = search === SEARCH_PROVIDER_ID && fetchProvider === FETCH_PROVIDER_ID;
			const isMixed = !isOn && (search === SEARCH_PROVIDER_ID || fetchProvider === FETCH_PROVIDER_ID);
			const ready = snapshot && snapshot.status === "ready";
			const writable = Boolean(snapshot && snapshot.writable === true);
			const disabled = !ready || !writable || saving;
			const modeTitle = isOn ? "mode.on" : isMixed ? "mode.mixed" : "mode.off";
			const modeDesc = isOn ? "mode.on.desc" : isMixed ? "mode.mixed.desc" : "mode.off.desc";
			const statusLine = !snapshot || snapshot.status === "loading"
				? t("status.loading")
				: snapshot.status === "unavailable"
					? t("status.unavailable")
					: !writable
						? t("status.readonly")
						: saving
							? t("status.saving")
							: null;
			const onToggle = () => {
				if (disabled) return;
				setSaving(true);
				setError(null);
				Promise.resolve(props.setMode(!isOn)).then((accepted) => {
					if (!accepted) setError(t("error.rejected"));
				}, (reason) => {
					setError(t("error.failed", { message: String(reason && reason.message ? reason.message : reason) }));
				}).finally(() => {
					setSaving(false);
				});
			};
			return h("div", { className: "wbx-section" },
				h("style", null, CSS),
				h("div", { className: "wbx-heading" },
					h("h2", { className: "wbx-title" }, t("title")),
					h("p", { className: "wbx-description" }, t("description"))
				),
				h("div", { className: "wbx-row" },
					h("div", { className: "wbx-copy" },
						h("div", { className: "wbx-label" }, t(modeTitle)),
						h("div", { className: "wbx-hint" }, t(modeDesc)),
						h("div", { className: "wbx-meta" }, t("providers", {
							search: search || t("fallback"),
							fetch: fetchProvider || t("fallback")
						}))
					),
					h("button", {
						type: "button",
						role: "switch",
						"aria-checked": isOn,
						"aria-label": t("switch.aria"),
						disabled,
						className: "wbx-switch" + (isOn ? " wbx-switchOn" : ""),
						onClick: onToggle
					}, h("span", { className: "wbx-thumb" }))
				),
				statusLine !== null ? h("div", { className: "wbx-note" }, statusLine) : null,
				error !== null ? h("div", { className: "wbx-error" }, error) : null
			);
		}

		/** Required client services: slots, locale dictionaries, and settings config forms. */
		const inject = ["slots", "locale", "configForms"];

		/**
		 * Register the `webBrowseros` dictionaries and the Settings section while
		 * the Host serves the `web` settings namespace. The switch writes both
		 * provider fields in one atomic mutation; turning it off writes the
		 * deployment's legacy provider ids explicitly (not unset, because the
		 * BrowserOS bundle's own composition patch sets browseros as the base).
		 */
		function apply(ctx) {
			const t = ctx.locale.bind(NS);
			ctx.effect(() => ctx.locale.register(NS, { zh, en }), "web-browseros: dictionaries");
			const form = ctx.configForms.get("web");
			const setMode = enabled => form.mutate(enabled ? [
				{ op: "set", path: ["searchProvider"], value: SEARCH_PROVIDER_ID },
				{ op: "set", path: ["fetchProvider"], value: FETCH_PROVIDER_ID }
			] : [
				{ op: "set", path: ["searchProvider"], value: LEGACY_SEARCH_PROVIDER_ID },
				{ op: "set", path: ["fetchProvider"], value: LEGACY_FETCH_PROVIDER_ID }
			]);
			ctx.effect(() => ctx.configForms.whileServed(["web"], () => ctx.slots.inject("settings.section", () => ctx.slots.register({
				name: "settings.section",
				id: "web-browseros",
				order: 26,
				label: () => t("title"),
				locale: NS,
				inject: () => ({ webForm: form, setMode })
			}, BrowserosSettings))), "web-browseros: settings section");
		}

		exports.apply = apply;
		exports.inject = inject;
		return module.exports;
	}
});
