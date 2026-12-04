package screen

import (
	"fmt"
	"regexp"
	"strings"
)

var otpContextRe = regexp.MustCompile(`(?i)((?:验证码|校验码|动态码|确认码|otp|one[- ]time code|verification code|security code|passcode|pin)[^\d\n]{0,16})(\d{4,8})\b`)

// MaskSensitiveText redacts 4-8 digit one-time codes near OTP/verification
// keywords without touching prices, timestamps, or screen coordinates.
func MaskSensitiveText(s string) string {
	if s == "" {
		return ""
	}
	return otpContextRe.ReplaceAllStringFunc(s, func(match string) string {
		sub := otpContextRe.FindStringSubmatch(match)
		if len(sub) != 3 {
			return match
		}
		return sub[1] + strings.Repeat("*", len(sub[2]))
	})
}

// Header returns the single-line summary header for s.
func Header(s Screen) string {
	var parts []string
	if s.Width > 0 && s.Height > 0 {
		parts = append(parts, fmt.Sprintf("screen %.0fx%.0f", s.Width, s.Height))
	} else {
		parts = append(parts, "screen")
	}
	switch {
	case s.AppName != "" && s.BundleID != "":
		parts = append(parts, fmt.Sprintf("app: %s (%s)", s.AppName, s.BundleID))
	case s.BundleID != "":
		parts = append(parts, fmt.Sprintf("app: %s", s.BundleID))
	case s.AppName != "":
		parts = append(parts, fmt.Sprintf("app: %s", s.AppName))
	}
	if s.Orientation != "" {
		parts = append(parts, s.Orientation)
	}
	if s.Locked {
		parts = append(parts, "locked")
	}
	if s.KeyboardVisible {
		parts = append(parts, "keyboard visible")
	} else {
		parts = append(parts, "keyboard hidden")
	}
	if s.Settling {
		parts = append(parts, "settling")
	}
	if s.Truncated {
		parts = append(parts, "truncated")
	}
	for _, el := range s.Elements {
		if el.Focused && el.Ref > 0 {
			parts = append(parts, fmt.Sprintf("focus [%d]", el.Ref))
			break
		}
	}
	return strings.Join(parts, " · ")
}

func formatElement(el Element) string {
	role := el.Role
	if role == "" {
		role = "element"
	}
	label := MaskSensitiveText(el.Label)
	value := MaskSensitiveText(el.Value)

	var b strings.Builder
	if el.Ref > 0 {
		fmt.Fprintf(&b, "[%d] ", el.Ref)
	}
	b.WriteString(role)
	if label != "" {
		fmt.Fprintf(&b, " %q", label)
	}
	if value != "" && value != label {
		if el.Sensitive {
			b.WriteString(" val:\"******\"")
		} else {
			fmt.Fprintf(&b, " val:%q", value)
		}
	}
	if el.HasFrame {
		c := el.Frame.Center()
		fmt.Fprintf(&b, " @%.0f,%.0f", c.X, c.Y)
	} else if el.Remote {
		b.WriteString(" remote")
	}
	if el.Focused {
		b.WriteString(" focused")
	}
	if !el.Enabled {
		b.WriteString(" disabled")
	}
	if el.Sensitive {
		b.WriteString(" sensitive")
	}
	return b.String()
}

func formatOCR(item OCRItem) string {
	c := item.Frame.Center()
	return fmt.Sprintf("ocr %q @%.0f,%.0f", MaskSensitiveText(item.Text), c.X, c.Y)
}

// Render formats the full screen into compact, model-friendly text.
func Render(s Screen) string {
	lines := make([]string, 0, len(s.Elements)+len(s.OCR)+len(s.Toasts)+2)
	lines = append(lines, Header(s))
	for _, t := range s.Toasts {
		lines = append(lines, fmt.Sprintf("toast: %q", MaskSensitiveText(t)))
	}
	for _, el := range s.Elements {
		lines = append(lines, formatElement(el))
	}
	for _, o := range s.OCR {
		lines = append(lines, formatOCR(o))
	}
	return strings.Join(lines, "\n")
}

// Diff returns only the lines that changed between prev and curr, or the full
// rendered screen when the foreground app, size, orientation, or lock state changed,
// or when the diff is not shorter than the full screen.
func Diff(prev, curr Screen) string {
	if prev.BundleID != curr.BundleID ||
		prev.Orientation != curr.Orientation ||
		prev.Locked != curr.Locked ||
		prev.Width != curr.Width ||
		prev.Height != curr.Height ||
		len(prev.Elements) == 0 {
		return Render(curr)
	}

	full := Render(curr)
	prevSet := make(map[string]bool, len(prev.Elements)+len(prev.OCR))
	currSet := make(map[string]bool, len(curr.Elements)+len(curr.OCR))
	prevLines := make([]string, 0, len(prev.Elements)+len(prev.OCR))
	currLines := make([]string, 0, len(curr.Elements)+len(curr.OCR))

	for _, el := range prev.Elements {
		line := formatElement(el)
		prevSet[line] = true
		prevLines = append(prevLines, line)
	}
	for _, o := range prev.OCR {
		line := formatOCR(o)
		prevSet[line] = true
		prevLines = append(prevLines, line)
	}
	for _, el := range curr.Elements {
		line := formatElement(el)
		currSet[line] = true
		currLines = append(currLines, line)
	}
	for _, o := range curr.OCR {
		line := formatOCR(o)
		currSet[line] = true
		currLines = append(currLines, line)
	}

	var diffLines []string
	prevHeader := Header(prev)
	currHeader := Header(curr)
	if prevHeader != currHeader {
		diffLines = append(diffLines, "~ "+currHeader)
	}
	for _, t := range curr.Toasts {
		diffLines = append(diffLines, fmt.Sprintf("+ toast: %q", MaskSensitiveText(t)))
	}
	for _, line := range prevLines {
		if !currSet[line] {
			diffLines = append(diffLines, "- "+line)
		}
	}
	for _, line := range currLines {
		if !prevSet[line] {
			diffLines = append(diffLines, "+ "+line)
		}
	}
	if len(diffLines) == 0 {
		return currHeader + "\n(no change)"
	}
	diffText := strings.Join(diffLines, "\n")
	if len(diffText) >= len(full) {
		return full
	}
	return diffText
}
