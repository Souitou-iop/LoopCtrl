package policy

import (
	"strings"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

func defaultBlockedApps() []string {
	return []string{
		"com.apple.Passwords",
		"com.agilebits.onepassword",
		"com.1password",
		"com.bitwarden",
		"com.lastpass",
		"com.alipay",
		"com.eg.android.AlipayGphone",
		"com.cmbchina.MPBBank",
		"com.icbc",
		"com.ccb",
		"com.bankcomm",
		"com.dbs.sg.dbsmbanking",
		"com.paypal",
		"com.venmo",
		"com.coinbase",
		"com.binance",
		"com.apple.Passbook",
		"com.example.bank",
	}
}

func (e *Engine) isBlockedApp(bundleID, appName string, unblocked map[string]bool) (bool, string) {
	bLow := strings.ToLower(strings.TrimSpace(bundleID))
	nLow := strings.ToLower(strings.TrimSpace(appName))
	if bLow == "" && nLow == "" {
		return false, ""
	}
	if unblocked[bLow] || unblocked[nLow] {
		return false, ""
	}
	for _, pat := range e.BlockedApps {
		p := strings.ToLower(pat)
		if bLow == p || strings.HasPrefix(bLow, p+".") || nLow == p {
			name := appName
			if name == "" {
				name = bundleID
			}
			return true, name
		}
	}
	for _, kw := range []string{"bank", "wallet", "password", "1password", "keychain", "证券", "银行", "钱包", "支付宝"} {
		if (bLow != "" && strings.Contains(bLow, kw)) || (nLow != "" && strings.Contains(nLow, kw)) {
			name := appName
			if name == "" {
				name = bundleID
			}
			return true, name
		}
	}
	return false, ""
}

func isSystemShell(app string) bool {
	a := strings.ToLower(strings.TrimSpace(app))
	return a == "" || a == "com.apple.springboard" || a == "springboard"
}

func inAllowlist(bundleID, appName string, allow []string) bool {
	bLow := strings.ToLower(strings.TrimSpace(bundleID))
	nLow := strings.ToLower(strings.TrimSpace(appName))
	for _, entry := range allow {
		eLow := strings.ToLower(strings.TrimSpace(entry))
		if eLow == "" {
			continue
		}
		if eLow == bLow || eLow == nLow {
			return true
		}
	}
	return false
}

func resolveInputTarget(target *screen.Element, scr screen.Screen) *screen.Element {
	if target != nil {
		return target
	}
	for i := range scr.Elements {
		if scr.Elements[i].Focused {
			return &scr.Elements[i]
		}
	}
	return nil
}

func isSensitiveTarget(target *screen.Element, scr screen.Screen) bool {
	if t := resolveInputTarget(target, scr); t != nil && t.Sensitive {
		return true
	}
	return false
}

func isMutatingTool(tool string) bool {
	switch tool {
	case "phone_tap", "phone_type", "phone_swipe", "phone_key", "phone_launch", "phone_batch", "phone_pinch", "phone_drag", "phone_app", "phone_traffic", "phone_device":
		return true
	default:
		return false
	}
}

func (e *Engine) classifyRisk(ctx ActionContext) (kind, rule, reason string) {
	if ctx.Tool == "phone_type" && ctx.Submit && isMessagingApp(ctx.Screen.BundleID, ctx.Screen.AppName) {
		target := resolveInputTarget(ctx.Target, ctx.Screen)
		if target == nil || !target.IsSearchField() {
			return "Messages", "send_message", "Submitting message in " + appLabel(ctx.Screen)
		}
	}

	if ctx.Tool != "phone_tap" || ctx.Target == nil {
		return "", "", ""
	}

	t := ctx.Target
	if strings.EqualFold(t.Role, "Tab") || strings.EqualFold(t.Role, "TabButton") {
		return "", "", ""
	}
	text := strings.ToLower(strings.TrimSpace(t.Label + " " + t.Identifier))
	if text == "" {
		return "", "", ""
	}

	// Payment detection: payment-specific commit words, or commit button when screen displays an amount.
	if containsAny(text,
		"pay", "checkout", "buy", "purchase", "transfer", "repay", "withdraw", "deposit",
		"支付", "付款", "立即购买", "去结算", "转账", "还款", "充值",
	) {
		return "Payments", "payment", "Payment commit action: " + t.Label
	}
	if isCommitButton(text) && screenHasAmount(ctx.Screen) {
		return "Payments", "payment", "Commit action on screen with monetary amount: " + t.Label
	}

	// Deletion detection.
	if containsAny(text, "delete", "remove", "trash", "erase", "destroy", "删除", "移除", "清空", "注销") {
		return "Deletions", "delete", "Destructive delete action: " + t.Label
	}

	// Messaging / posting detection.
	if isMessagingApp(ctx.Screen.BundleID, ctx.Screen.AppName) &&
		containsAny(text, "send", "reply", "post", "publish", "tweet", "发送", "回复", "发布", "群发") {
		return "Messages", "send_message", "Send message/post in " + appLabel(ctx.Screen) + ": " + t.Label
	}
	if containsAny(text, "send", "发送", "post", "发布") && !strings.Contains(text, "status") {
		return "Messages", "send_message", "Send/post action: " + t.Label
	}

	// General commits (order / confirm / submit).
	if isCommitButton(text) {
		return "Commits", "commit", "Commit action: " + t.Label
	}
	return "", "", ""
}

func isCommitButton(low string) bool {
	return containsAny(low,
		"submit", "confirm", "order", "place order", "book", "reserve",
		"提交", "确认", "下单", "立即下单", "预订",
	)
}

func screenHasAmount(scr screen.Screen) bool {
	for _, el := range scr.Elements {
		if amountRe.MatchString(el.Label) || amountRe.MatchString(el.Value) {
			return true
		}
	}
	for _, o := range scr.OCR {
		if amountRe.MatchString(o.Text) {
			return true
		}
	}
	return false
}

func isMessagingApp(bundleID, appName string) bool {
	combined := strings.ToLower(bundleID + " " + appName)
	return containsAny(combined,
		"whatsapp", "wechat", "weixin", "tencent.mm", "telegram", "lark", "feishu",
		"dingtalk", "instagram", "facebook", "messenger", "slack", "discord",
		"mail", "mobilesms", "messages", "line", "tiktok", "微信", "飞书", "钉钉", "短信",
	)
}

func appLabel(scr screen.Screen) string {
	if scr.AppName != "" {
		return scr.AppName
	}
	if scr.BundleID != "" {
		return scr.BundleID
	}
	return "app"
}

func containsAny(s string, keywords ...string) bool {
	for _, kw := range keywords {
		if strings.Contains(s, kw) {
			return true
		}
	}
	return false
}
