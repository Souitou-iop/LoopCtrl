// Package ui implements LoopCtrl Desktop's cross-platform native desktop GUI
// using github.com/egoist/mygo and github.com/egoist/mygo/ui (pure Go, CGO_ENABLED=0).
package ui

import (
	"bytes"
	"context"
	"image"
	_ "image/jpeg"
	_ "image/png"
	"runtime"
	"strings"
	"sync"
	"time"

	"github.com/egoist/mygo"
	mg "github.com/egoist/mygo/ui"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/agents"
	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

// Options configure the LoopCtrl Desktop UI.
type Options struct {
	Version           string
	Theme             string // "light" | "dark" | "" (system)
	Shortcut          string // Global Stop-All hotkey; "" = default, "-" = disabled
	NoTray            bool
	Hidden            bool
	StartPage         string // "phones" | "activity" | "settings" | "add-phone"
	DataDir           string
	ExportDir         string
	AgentSetup        *agents.Setup
	WebMirrorURLs     func() (viewURL, controlURL string)
	RunPairUSB        func(ctx context.Context) (string, error)
	CreateRelayEnroll func(ctx context.Context, label string) (inviteURL string, err error)
	OnReady           func(main *mygo.Window)
}

type page int

const (
	pagePhones page = iota
	pageAddPhone
	pageActivity
	pageSettings
)

const allPhones = "\x00all"

type app struct {
	api gateway.API
	opt Options
	ctx context.Context
	end context.CancelFunc

	main *mygo.Window
	pan  *mygo.Window
	tray *mygo.Tray

	devices []gateway.DeviceView
	tasks   []gateway.TaskView
	needs   []gateway.NeedView

	page         page
	sel          string
	mirrors      map[string]*mirror
	shots        map[string]*mg.Bitmap
	noting       map[string]bool
	notes        map[string]string
	quickInput   string
	toasts       []string
	shortcutText string
	quitting     bool
	unseen       bool

	add addState
	act activityState
	set settingsState

	postMu   sync.Mutex
	postWin  *mygo.Window
	early    []func()
	postHook func(func()) // Used in headless tests instead of main.Update
	noVideo  bool         // Skips stream opening in headless tests that disable video
}

// Run launches the LoopCtrl Desktop MyGo application and blocks until exit.
func Run(api gateway.API, opt Options) error {
	a := newApp(api, opt)
	if !mygo.App.IsPackaged() {
		mygo.App.SetName("LoopCtrl Desktop")
	}
	if opt.Version != "" {
		mygo.App.SetVersion(opt.Version)
	}
	switch strings.ToLower(opt.Theme) {
	case "light":
		mygo.Theme.SetSource(mygo.ThemeLight)
	case "dark":
		mygo.Theme.SetSource(mygo.ThemeDark)
	}
	mygo.App.OnBeforeQuit(func(*mygo.QuitEvent) { a.quitting = true })
	mygo.App.OnWindowAllClosed(func() {
		if a.opt.NoTray {
			mygo.App.Quit()
		}
	})
	mygo.App.OnActivate(func(bool) { a.showMain() })
	mygo.App.WhenReady(a.ready)

	err := mygo.App.Run()
	a.shutdown()
	return err
}

func newApp(api gateway.API, opt Options) *app {
	ctx, end := context.WithCancel(context.Background())
	a := &app{
		api:     api,
		opt:     opt,
		ctx:     ctx,
		end:     end,
		mirrors: map[string]*mirror{},
		shots:   map[string]*mg.Bitmap{},
		noting:  map[string]bool{},
		notes:   map[string]string{},
		act: activityState{
			mediaBitmaps: map[string]*mg.Bitmap{},
		},
		set: settingsState{
			retentionDays: 30,
		},
	}
	switch opt.StartPage {
	case "activity":
		a.page = pageActivity
	case "settings":
		a.page = pageSettings
	case "add-phone":
		a.page = pageAddPhone
	default:
		a.page = pagePhones
	}
	a.shortcutText = defaultShortcutDisplay(opt.Shortcut)
	return a
}

func (a *app) ready() {
	a.refreshData()

	a.main = mygo.NewWindow(mygo.WindowOptions{
		Title:     "LoopCtrl Desktop",
		Width:     1240,
		Height:    820,
		MinWidth:  960,
		MinHeight: 640,
		Hidden:    a.opt.Hidden,
		StateKey:  "main",
		Content:   mg.View(a.view),
	})
	a.postMu.Lock()
	a.postWin = a.main
	early := a.early
	a.early = nil
	a.postMu.Unlock()
	for _, fn := range early {
		a.post(fn)
	}
	if runtime.GOOS != "darwin" {
		_ = a.main.SetIcon(makeAppIconPNG())
	}
	a.main.OnClose(func(e *mygo.CloseEvent) {
		if !a.quitting && !a.opt.NoTray {
			e.PreventDefault()
			a.main.Hide()
			a.syncPanel()
		}
	})
	a.main.OnHide(func() { a.closeMirrors(); a.syncPanel() })
	a.main.OnShow(func() { a.main.Invalidate(); a.syncPanel() })
	a.main.OnFocus(func() { a.syncPanel() })
	a.main.OnBlur(func() { a.syncPanel() })

	a.pan = mygo.NewWindow(mygo.WindowOptions{
		Title:       "LoopCtrl Approval",
		Width:       400,
		Height:      280,
		Panel:       true,
		Frameless:   true,
		Transparent: true,
		AlwaysOnTop: true,
		SkipTaskbar: true,
		Hidden:      true,
		Content:     mg.View(a.panelView),
	})

	if !a.opt.NoTray {
		a.setupTray()
	}
	a.registerShortcut()
	if a.opt.OnReady != nil {
		a.opt.OnReady(a.main)
	}
	go a.watch()
}

func (a *app) shutdown() {
	a.end()
	a.closeMirrors()
	mygo.GlobalShortcut.UnregisterAll()
	if a.tray != nil {
		a.tray.Destroy()
		a.tray = nil
	}
}

func (a *app) setupTray() {
	menu := mygo.NewMenu([]*mygo.MenuItem{
		{ID: "show", Label: "Show LoopCtrl Desktop", Click: func(*mygo.MenuItem, *mygo.Window) { a.showMain() }},
		mygo.Separator(),
		{ID: "stop_all", Label: "Stop All Agents", Click: func(*mygo.MenuItem, *mygo.Window) { go func() { _ = a.api.StopAll() }() }},
		mygo.Separator(),
		{ID: "quit", Label: "Quit LoopCtrl Desktop", Click: func(*mygo.MenuItem, *mygo.Window) {
			a.quitting = true
			mygo.App.Quit()
		}},
	})
	t, err := mygo.NewTray(mygo.TrayOptions{
		ID:             "loopctrl-desktop",
		Icon:           makeAppIconPNG(),
		IconIsTemplate: true,
		ToolTip:        "LoopCtrl Desktop",
		Menu:           menu,
	})
	if err == nil {
		a.tray = t
	}
}

func (a *app) registerShortcut() {
	acc := a.opt.Shortcut
	if acc == "-" {
		return
	}
	if acc == "" {
		if runtime.GOOS == "darwin" {
			acc = "Alt+Cmd+."
		} else {
			acc = "Ctrl+Alt+."
		}
	}
	_ = mygo.GlobalShortcut.RegisterWith(acc, mygo.GlobalShortcutOptions{
		Description: "Stop all phone agents",
	}, func() {
		go func() {
			_ = a.api.StopAll()
			a.post(func() {
				a.toasts = append(a.toasts, "Emergency stop sent to all devices")
				a.refreshData()
			})
		}()
	})
}

func defaultShortcutDisplay(custom string) string {
	if custom == "-" {
		return ""
	}
	if custom != "" {
		return custom
	}
	if runtime.GOOS == "darwin" {
		return "⌥⌘."
	}
	return "Ctrl+Alt+."
}

func (a *app) showMain() {
	if a.main != nil {
		a.main.Show()
		a.main.Focus()
	}
}

func (a *app) post(fn func()) {
	if a.postHook != nil {
		a.postHook(fn)
		return
	}
	a.postMu.Lock()
	w := a.postWin
	if w == nil {
		a.early = append(a.early, fn)
		a.postMu.Unlock()
		return
	}
	a.postMu.Unlock()
	w.Update(fn)
}

func (a *app) refreshData() {
	a.devices = a.api.Devices()
	a.tasks = a.api.Tasks()
	a.needs = a.api.Needs()
	a.ensureSelection()
	a.syncShots()
}

func (a *app) ensureSelection() {
	if a.sel == allPhones && len(a.devices) >= 2 {
		return
	}
	for _, d := range a.devices {
		if d.Info.ID == a.sel {
			return
		}
	}
	if len(a.devices) > 0 {
		a.sel = a.devices[0].Info.ID
	} else {
		a.sel = ""
	}
}

func (a *app) syncShots() {
	live := map[string]bool{}
	for _, n := range a.needs {
		live[n.ID] = true
		if len(n.Screenshot) > 0 && a.shots[n.ID] == nil {
			if img, _, err := image.Decode(bytes.NewReader(n.Screenshot)); err == nil {
				a.shots[n.ID] = mg.NewBitmap(img)
			}
		}
	}
	for id := range a.shots {
		if !live[id] {
			delete(a.shots, id)
		}
	}
}

func (a *app) syncPanel() {
	if a.pan == nil || a.main == nil {
		return
	}
	asks := a.openApprovals()
	// Show floating approval panel when approvals are waiting and user isn't viewing Phones right now.
	needFloat := len(asks) > 0 && (!a.main.IsVisible() || a.page != pagePhones)
	if needFloat {
		a.pan.ShowInactive()
		a.pan.Invalidate()
	} else {
		a.pan.Hide()
	}
}

func (a *app) watch() {
	ch := a.api.Subscribe(a.ctx)
	ticker := time.NewTicker(2 * time.Second)
	defer ticker.Stop()

	for {
		select {
		case <-a.ctx.Done():
			return
		case _, ok := <-ch:
			if !ok {
				return
			}
			a.post(func() {
				a.refreshData()
				a.syncPanel()
			})
		case <-ticker.C:
			a.post(func() {
				a.refreshData()
				a.syncPanel()
			})
		}
	}
}

func (a *app) openApprovals() []gateway.NeedView {
	var out []gateway.NeedView
	for _, n := range a.needs {
		if n.Kind == gateway.NeedApproval {
			out = append(out, n)
		}
	}
	return out
}

func (a *app) selectedDevice() (gateway.DeviceView, bool) {
	for _, d := range a.devices {
		if d.Info.ID == a.sel {
			return d, true
		}
	}
	return gateway.DeviceView{}, false
}

func (a *app) callAsync(fn func() error, onErrLabel string) {
	go func() {
		err := fn()
		a.post(func() {
			if err != nil {
				a.toasts = append(a.toasts, onErrLabel+": "+err.Error())
			}
			a.refreshData()
			a.syncPanel()
		})
	}()
}
