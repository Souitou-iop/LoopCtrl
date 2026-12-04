package screen

import (
	"strings"
	"testing"
)

func TestParseLoopCtrlPageSource(t *testing.T) {
	src := strings.Join([]string{
		"Application, label: 'WhatsApp', id: 'net.whatsapp.WhatsApp', {{0, 0}, {402, 874}}",
		"  NavigationBar, label: 'Chats, Today', {{0, 54}, {402, 44}}",
		"    Button, label: 'New {{Chat}}, VIP', id: 'composeBtn', {{350, 60}, {36, 36}}",
		"  TextField, label: 'Message', value: 'Hello, {{world}}', id: 'composerInput', {{16, 780}, {300, 40}}",
		"  SecureTextField, label: 'PIN', value: '1234', id: 'pinInput', {{40, 300}, {200, 44}}",
		"  StaticText, label: 'Widget title', remote",
		"  StaticText, label: 'Hidden item', no frame",
	}, "\n")

	els := ParseLoopCtrlPageSource(src)
	if len(els) != 7 {
		t.Fatalf("got %d elements, want 7", len(els))
	}
	if els[0].Role != "Application" || els[0].Depth != 0 || !els[0].HasFrame || els[0].Frame.W != 402 {
		t.Fatalf("unexpected root element: %+v", els[0])
	}
	if els[2].Depth != 2 || els[2].Label != "New {{Chat}}, VIP" || els[2].Identifier != "composeBtn" {
		t.Fatalf("label with braces/comma failed: %+v", els[2])
	}
	if els[3].Label != "Message" || els[3].Value != "Hello, {{world}}" || els[3].Identifier != "composerInput" || els[3].Sensitive {
		t.Fatalf("textfield parse failed: %+v", els[3])
	}
	if !els[4].Sensitive || !els[4].IsInput() {
		t.Fatalf("expected SecureTextField to be sensitive input: %+v", els[4])
	}
	if !els[5].Remote || els[5].HasFrame {
		t.Fatalf("expected remote widget element: %+v", els[5])
	}
	if els[6].HasFrame || els[6].Remote {
		t.Fatalf("expected no frame element: %+v", els[6])
	}
}

func TestRefsStabilityAndResolve(t *testing.T) {
	refs := NewRefs()
	s1 := []Element{
		{Role: "Button", Label: "Send", Identifier: "sendBtn", HasFrame: true, Frame: Rect{X: 300, Y: 700, W: 60, H: 40}},
		{Role: "Button", Label: "Send", Identifier: "sendBtn", HasFrame: true, Frame: Rect{X: 300, Y: 760, W: 60, H: 40}},
	}
	assigned1 := refs.Assign(s1)
	if assigned1[0].Ref == assigned1[1].Ref {
		t.Fatalf("duplicate siblings must get distinct refs: %+v", assigned1)
	}

	// Second observation with slight frame shift should preserve exact same refs.
	s2 := []Element{
		{Role: "Button", Label: "Send", Identifier: "sendBtn", HasFrame: true, Frame: Rect{X: 300, Y: 705, W: 60, H: 40}},
		{Role: "Button", Label: "Send", Identifier: "sendBtn", HasFrame: true, Frame: Rect{X: 300, Y: 765, W: 60, H: 40}},
	}
	assigned2 := refs.Assign(s2)
	if assigned2[0].Ref != assigned1[0].Ref || assigned2[1].Ref != assigned1[1].Ref {
		t.Fatalf("refs drifted across refresh: %+v vs %+v", assigned1, assigned2)
	}
	got, ok := refs.Resolve(assigned2[1].Ref)
	if !ok || got.Frame.Y != 765 {
		t.Fatalf("resolve failed: ok=%v el=%+v", ok, got)
	}
}

func TestMaskSensitiveTextAndDiff(t *testing.T) {
	masked := MaskSensitiveText("您的验证码是 482910，5分钟内有效；金额 $12.80")
	if !strings.Contains(masked, "******") || strings.Contains(masked, "482910") {
		t.Fatalf("OTP was not masked: %q", masked)
	}
	if !strings.Contains(masked, "$12.80") {
		t.Fatalf("price should not be masked: %q", masked)
	}

	refs := NewRefs()
	prev := Screen{
		Width: 402, Height: 874, BundleID: "com.example.chat", AppName: "Chat", Orientation: "portrait",
		Elements: refs.Assign([]Element{
			{Role: "StaticText", Label: "Hi", HasFrame: true, Frame: Rect{X: 10, Y: 100, W: 100, H: 20}},
			{Role: "Button", Label: "Old", HasFrame: true, Frame: Rect{X: 10, Y: 200, W: 80, H: 30}},
			{Role: "StaticText", Label: "Keep1", HasFrame: true, Frame: Rect{X: 10, Y: 300, W: 100, H: 20}},
			{Role: "StaticText", Label: "Keep2", HasFrame: true, Frame: Rect{X: 10, Y: 330, W: 100, H: 20}},
			{Role: "StaticText", Label: "Keep3", HasFrame: true, Frame: Rect{X: 10, Y: 360, W: 100, H: 20}},
		}),
	}
	curr := Screen{
		Width: 402, Height: 874, BundleID: "com.example.chat", AppName: "Chat", Orientation: "portrait",
		Elements: refs.Assign([]Element{
			{Role: "StaticText", Label: "Hi", HasFrame: true, Frame: Rect{X: 10, Y: 100, W: 100, H: 20}},
			{Role: "StaticText", Label: "Keep1", HasFrame: true, Frame: Rect{X: 10, Y: 300, W: 100, H: 20}},
			{Role: "StaticText", Label: "Keep2", HasFrame: true, Frame: Rect{X: 10, Y: 330, W: 100, H: 20}},
			{Role: "StaticText", Label: "Keep3", HasFrame: true, Frame: Rect{X: 10, Y: 360, W: 100, H: 20}},
			{Role: "Button", Label: "New", HasFrame: true, Frame: Rect{X: 10, Y: 240, W: 80, H: 30}},
		}),
	}
	diff := Diff(prev, curr)
	if !strings.Contains(diff, `- [2] Button "Old"`) || !strings.Contains(diff, `+ [6] Button "New"`) {
		t.Fatalf("unexpected diff:\n%s", diff)
	}
}
