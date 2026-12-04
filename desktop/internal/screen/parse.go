package screen

import (
	"fmt"
	"strconv"
	"strings"
)

// ParseLoopCtrlPageSource parses LoopCtrl's rendered view tree text into structured Elements.
//
// Format produced by CoreDeviceActionHandler.swift / ActionHandler.swift:
//
//	<indent><Type>, label: '<label>'[, value: '<val>'][, id: '<id>'], {{x, y}, {w, h}}
//
// Lines without coordinates end with ", remote" or ", no frame".
func ParseLoopCtrlPageSource(source string) []Element {
	if strings.TrimSpace(source) == "" {
		return nil
	}
	lines := strings.Split(source, "\n")
	out := make([]Element, 0, len(lines))

	type ancestor struct {
		depth int
		tag   string
	}
	var stack []ancestor

	for _, raw := range lines {
		if strings.TrimSpace(raw) == "" {
			continue
		}
		spaces := len(raw) - len(strings.TrimLeft(raw, " "))
		depth := spaces / 2
		line := strings.TrimSpace(raw)

		el, ok := parsePageSourceLine(line, depth)
		if !ok {
			continue
		}

		for len(stack) > 0 && stack[len(stack)-1].depth >= depth {
			stack = stack[:len(stack)-1]
		}
		parts := make([]string, 0, len(stack))
		for _, s := range stack {
			parts = append(parts, s.tag)
		}
		el.Ancestry = strings.Join(parts, ">")
		stack = append(stack, ancestor{
			depth: depth,
			tag:   fmt.Sprintf("%s:%s:%s", el.Role, el.Label, el.Identifier),
		})
		out = append(out, el)
	}
	return out
}

func parsePageSourceLine(line string, depth int) (Element, bool) {
	el := Element{
		Depth:   depth,
		Enabled: true,
		Visible: true,
	}

	prefix := line
	switch {
	case strings.HasSuffix(line, ", remote"):
		el.Remote = true
		prefix = strings.TrimSuffix(line, ", remote")
	case strings.HasSuffix(line, ", no frame"):
		prefix = strings.TrimSuffix(line, ", no frame")
	default:
		// Cut from the LAST ", {{" (same invariant as ObserveFormat.swift) because
		// labels or values can themselves contain "{{" or commas.
		idx := strings.LastIndex(line, ", {{")
		if idx >= 0 && strings.HasSuffix(line, "}") {
			frameStr := line[idx+2:]
			if rect, ok := parseRect(frameStr); ok {
				el.Frame = rect
				el.HasFrame = true
				prefix = line[:idx]
			}
		}
	}

	// Prefix must begin with "<Type>, label: '...'"
	roleIdx := strings.Index(prefix, ", label: '")
	if roleIdx <= 0 {
		// Accept bare type lines if any occur in legacy output.
		comma := strings.Index(prefix, ",")
		if comma > 0 {
			el.Role = strings.TrimSpace(prefix[:comma])
		} else {
			el.Role = strings.TrimSpace(prefix)
		}
		if el.Role == "" {
			return Element{}, false
		}
		el.Sensitive = isSensitiveElement(el)
		return el, true
	}

	el.Role = strings.TrimSpace(prefix[:roleIdx])
	rest := prefix[roleIdx+len(", label: '"):]
	el.Label, el.Value, el.Identifier = extractQuotedFields(rest)
	el.Sensitive = isSensitiveElement(el)
	return el, true
}

// extractQuotedFields parses the remainder after "label: '" where fields are
// single-quoted and joined by ", value: '" and/or ", id: '".
func extractQuotedFields(rest string) (label, value, id string) {
	valMarker := "', value: '"
	idMarker := "', id: '"

	valPos := strings.Index(rest, valMarker)
	idPos := strings.Index(rest, idMarker)

	// Find label end.
	switch {
	case valPos >= 0 && (idPos < 0 || valPos < idPos):
		label = rest[:valPos]
		afterVal := rest[valPos+len(valMarker):]
		idInAfter := strings.Index(afterVal, idMarker)
		if idInAfter >= 0 {
			value = afterVal[:idInAfter]
			id = strings.TrimSuffix(afterVal[idInAfter+len(idMarker):], "'")
		} else {
			value = strings.TrimSuffix(afterVal, "'")
		}
	case idPos >= 0:
		label = rest[:idPos]
		id = strings.TrimSuffix(rest[idPos+len(idMarker):], "'")
	default:
		label = strings.TrimSuffix(rest, "'")
	}
	return label, value, id
}

// parseRect parses "{{x, y}, {w, h}}".
func parseRect(s string) (Rect, bool) {
	s = strings.TrimSpace(s)
	if !strings.HasPrefix(s, "{{") || !strings.HasSuffix(s, "}}") {
		return Rect{}, false
	}
	inner := s[2 : len(s)-2]
	mid := strings.Index(inner, "}, {")
	if mid < 0 {
		return Rect{}, false
	}
	xy := strings.Split(inner[:mid], ",")
	wh := strings.Split(inner[mid+4:], ",")
	if len(xy) != 2 || len(wh) != 2 {
		return Rect{}, false
	}
	x, err1 := strconv.ParseFloat(strings.TrimSpace(xy[0]), 64)
	y, err2 := strconv.ParseFloat(strings.TrimSpace(xy[1]), 64)
	w, err3 := strconv.ParseFloat(strings.TrimSpace(wh[0]), 64)
	h, err4 := strconv.ParseFloat(strings.TrimSpace(wh[1]), 64)
	if err1 != nil || err2 != nil || err3 != nil || err4 != nil {
		return Rect{}, false
	}
	return Rect{X: x, Y: y, W: w, H: h}, true
}

func isSensitiveElement(el Element) bool {
	roleLower := strings.ToLower(el.Role)
	if strings.Contains(roleLower, "securetextfield") {
		return true
	}
	if !el.IsInput() {
		return false
	}
	combined := strings.ToLower(el.Label + " " + el.Value + " " + el.Identifier)
	for _, kw := range []string{
		"password", "passcode", "pin", "otp", "verification code",
		"one-time code", "security code", "cvv", "cvc",
		"密码", "口令", "验证码", "动态码", "校验码", "交易密码", "支付密码",
	} {
		if strings.Contains(combined, kw) {
			return true
		}
	}
	return false
}
