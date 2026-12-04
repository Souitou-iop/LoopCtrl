// Package android is reserved for the Android device driver (未来支持计划 / Future Support Plan).
//
// The current desktop main track targets desktop + iOS via internal/driver/loopctrl.
// When Android support is added in a future milestone, this package will implement
// driver.Provider and driver.Device over adb + scrcpy + companion app without
// requiring changes to internal/gateway, internal/policy, internal/mcp, or CY-Horizon:
//
//   - driver.Provider: Discover (USB + wireless debugging) and Open
//   - driver.Device: Observe, Tap, Swipe, Type, Key, LaunchApp, ListApps, Screenshot, Touch, OpenStream
//   - Optional interfaces: driver.Waker, driver.Unlocker, driver.Backgrounder, driver.Files
package android
