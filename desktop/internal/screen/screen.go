// Package screen defines the platform-agnostic UI element model, deterministic
// reference assignment, LoopCtrl page_source parsing, compact screen diffs, and
// sensitive credential/OTP masking.
package screen

import (
	"fmt"
	"strings"
	"sync"
)

// Point is a 2D point in interface coordinates (points).
type Point struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
}

// Rect is an axis-aligned rectangle in interface coordinates (points).
type Rect struct {
	X float64 `json:"x"`
	Y float64 `json:"y"`
	W float64 `json:"w"`
	H float64 `json:"h"`
}

// Center returns the midpoint of the rectangle.
func (r Rect) Center() Point {
	return Point{X: r.X + r.W/2, Y: r.Y + r.H/2}
}

// Contains reports whether p lies inside r.
func (r Rect) Contains(p Point) bool {
	return p.X >= r.X && p.X <= r.X+r.W && p.Y >= r.Y && p.Y <= r.Y+r.H
}

// Element represents a UI node in the current screen tree.
type Element struct {
	Ref        int    `json:"ref"`
	Role       string `json:"role"`
	Label      string `json:"label,omitempty"`
	Value      string `json:"value,omitempty"`
	Identifier string `json:"identifier,omitempty"`
	Frame      Rect   `json:"frame"`
	HasFrame   bool   `json:"has_frame"`
	Remote     bool   `json:"remote,omitempty"`
	Depth      int    `json:"depth"`
	Focused    bool   `json:"focused,omitempty"`
	Enabled    bool   `json:"enabled"`
	Sensitive  bool   `json:"sensitive,omitempty"`
	Visible    bool   `json:"visible"`
	Ancestry   string `json:"-"`
}

// IsInput reports whether the element is a text input widget.
func (e Element) IsInput() bool {
	r := strings.ToLower(e.Role)
	return strings.Contains(r, "textfield") ||
		strings.Contains(r, "textview") ||
		strings.Contains(r, "searchfield") ||
		strings.Contains(r, "securetextfield") ||
		r == "input"
}

// IsSearchField reports whether the element appears to be a search input.
func (e Element) IsSearchField() bool {
	r := strings.ToLower(e.Role)
	if strings.Contains(r, "searchfield") {
		return true
	}
	if !e.IsInput() {
		return false
	}
	combined := strings.ToLower(e.Label + " " + e.Value + " " + e.Identifier)
	for _, kw := range []string{"search", "搜索", "查找", "find", "filter", "筛选"} {
		if strings.Contains(combined, kw) {
			return true
		}
	}
	return false
}

// OCRItem represents text recognized from screen pixels.
type OCRItem struct {
	Text       string  `json:"text"`
	Confidence float64 `json:"confidence"`
	Frame      Rect    `json:"frame"`
}

// Screen is a normalized snapshot of a device screen.
type Screen struct {
	Width           float64   `json:"width"`
	Height          float64   `json:"height"`
	Scale           float64   `json:"scale,omitempty"`
	AppName         string    `json:"app_name,omitempty"`
	BundleID        string    `json:"bundle_id,omitempty"`
	Orientation     string    `json:"orientation,omitempty"`
	Locked          bool      `json:"locked,omitempty"`
	KeyboardVisible bool      `json:"keyboard_visible,omitempty"`
	TreeAvailable   bool      `json:"tree_available"`
	Settling        bool      `json:"settling,omitempty"`
	Truncated       bool      `json:"truncated,omitempty"`
	Elements        []Element `json:"elements,omitempty"`
	OCR             []OCRItem `json:"ocr,omitempty"`
	Toasts          []string  `json:"toasts,omitempty"`
}

// Refs assigns stable integer references to elements across observations on a device.
type Refs struct {
	mu    sync.Mutex
	byKey map[string]int
	byRef map[int]Element
	next  int
}

// NewRefs constructs an empty reference table.
func NewRefs() *Refs {
	return &Refs{
		byKey: make(map[string]int),
		byRef: make(map[int]Element),
		next:  1,
	}
}

// Assign populates Ref on every element in-place, preserving refs for matching
// elements across consecutive reads and returning the updated slice.
func (r *Refs) Assign(elements []Element) []Element {
	r.mu.Lock()
	defer r.mu.Unlock()

	// Prevent unbounded growth across long-lived sessions.
	if len(r.byKey) > 4000 {
		r.byKey = make(map[string]int, len(elements))
	}

	used := make(map[int]bool, len(elements))
	siblingCounts := make(map[string]int, len(elements))
	current := make(map[int]Element, len(elements))

	out := make([]Element, len(elements))
	for i, el := range elements {
		baseKey := fmt.Sprintf("%s|%s|%s|%s", el.Role, el.Label, el.Identifier, el.Ancestry)
		occ := siblingCounts[baseKey]
		siblingCounts[baseKey] = occ + 1
		key := fmt.Sprintf("%s#%d", baseKey, occ)

		ref, ok := r.byKey[key]
		if !ok || used[ref] {
			ref = r.next
			r.next++
			r.byKey[key] = ref
		}
		used[ref] = true
		el.Ref = ref
		out[i] = el
		current[ref] = el
	}
	r.byRef = current
	return out
}

// Resolve looks up an element by ref from the latest assigned screen.
func (r *Refs) Resolve(ref int) (Element, bool) {
	r.mu.Lock()
	defer r.mu.Unlock()
	el, ok := r.byRef[ref]
	return el, ok
}
