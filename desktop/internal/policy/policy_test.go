package policy

import (
	"testing"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/screen"
)

func TestBlockedAppsAndCredentialsHardBlock(t *testing.T) {
	eng := DefaultEngine(PresetPaymentsOnly)

	// Finance app blocked on current screen.
	v := eng.Evaluate(ActionContext{
		Tool:   "phone_observe",
		Screen: screen.Screen{BundleID: "com.cmbchina.MPBBank", AppName: "CMB"},
	})
	if v.Decision != Deny || v.Rule != "blocked_app" || !v.HardBlock {
		t.Fatalf("expected hard blocked_app deny, got %+v", v)
	}

	// Launching a bank app blocked.
	v = eng.Evaluate(ActionContext{
		Tool:      "phone_launch",
		LaunchApp: "com.example.bank",
	})
	if v.Decision != Deny || v.Rule != "blocked_app" {
		t.Fatalf("expected blocked_app on launch, got %+v", v)
	}

	// Typing into SecureTextField blocked.
	v = eng.Evaluate(ActionContext{
		Tool: "phone_type",
		Text: "secret123",
		Screen: screen.Screen{
			BundleID: "com.example.account",
			Elements: []screen.Element{
				{Ref: 1, Role: "SecureTextField", Label: "Password", Focused: true, Sensitive: true},
			},
		},
	})
	if v.Decision != Deny || v.Rule != "credentials" || !v.HardBlock {
		t.Fatalf("expected hard credentials deny, got %+v", v)
	}
}

func TestPresetsAndReadOnly(t *testing.T) {
	whatsAppScreen := screen.Screen{
		BundleID: "net.whatsapp.WhatsApp",
		AppName:  "WhatsApp",
	}
	sendBtn := &screen.Element{Ref: 4, Role: "Button", Label: "Send", Identifier: "sendButton"}
	payBtn := &screen.Element{Ref: 3, Role: "Button", Label: "Pay $12.80", Identifier: "payBtn"}
	delBtn := &screen.Element{Ref: 5, Role: "Button", Label: "Delete", Identifier: "deleteBtn"}

	// PaymentsOnly allows Send but asks on Pay.
	pPay := DefaultEngine(PresetPaymentsOnly)
	if v := pPay.Evaluate(ActionContext{Tool: "phone_tap", Screen: whatsAppScreen, Target: sendBtn}); v.Decision != Allow {
		t.Fatalf("PaymentsOnly should allow Send, got %+v", v)
	}
	if v := pPay.Evaluate(ActionContext{Tool: "phone_tap", Screen: screen.Screen{BundleID: "com.example.tradeshop"}, Target: payBtn}); v.Decision != Ask || v.Rule != "payment" {
		t.Fatalf("PaymentsOnly should ask on Pay, got %+v", v)
	}

	// PaymentsMessagesDeletions asks on Send and Delete too.
	pMsg := DefaultEngine(PresetPaymentsMessagesDeletions)
	if v := pMsg.Evaluate(ActionContext{Tool: "phone_tap", Screen: whatsAppScreen, Target: sendBtn}); v.Decision != Ask || v.Rule != "send_message" {
		t.Fatalf("expected ask send_message, got %+v", v)
	}
	if v := pMsg.Evaluate(ActionContext{Tool: "phone_tap", Screen: whatsAppScreen, Target: delBtn}); v.Decision != Ask || v.Rule != "delete" {
		t.Fatalf("expected ask delete, got %+v", v)
	}

	// ReadOnly allows typing in SearchField, denies typing in regular TextField.
	searchScr := screen.Screen{
		BundleID: "com.example.app",
		Elements: []screen.Element{{Ref: 1, Role: "SearchField", Label: "Search", Focused: true}},
	}
	if v := pMsg.Evaluate(ActionContext{Tool: "phone_type", Screen: searchScr, Text: "fob", ReadOnly: true}); v.Decision != Allow {
		t.Fatalf("ReadOnly should allow search input, got %+v", v)
	}
	chatInputScr := screen.Screen{
		BundleID: "net.whatsapp.WhatsApp",
		Elements: []screen.Element{{Ref: 1, Role: "TextField", Label: "Message", Focused: true}},
	}
	if v := pMsg.Evaluate(ActionContext{Tool: "phone_type", Screen: chatInputScr, Text: "hi", ReadOnly: true}); v.Decision != Deny || v.Rule != "Read-only" {
		t.Fatalf("ReadOnly should deny chat typing, got %+v", v)
	}
}
