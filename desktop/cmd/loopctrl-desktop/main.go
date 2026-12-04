// Command loopctrl-desktop is the unified pure-Go engine for LoopCtrl's
// standalone desktop client (P1 MyGo Native UI), headless daemon, MCP server,
// and CY-Horizon integration sidecar.
package main

import (
	"fmt"
	"os"
)

const version = "0.2.0"

func main() {
	os.Exit(runCLI(os.Args[1:]))
}

func runCLI(args []string) int {
	if len(args) == 0 {
		return runApp(nil)
	}
	switch args[0] {
	case "app":
		return runApp(args[1:])
	case "daemon":
		return runDaemon(args[1:])
	case "mcp":
		return runMCP(args[1:])
	case "devices":
		return runDevices(args[1:])
	case "relay":
		return runRelay(args[1:])
	case "version", "--version", "-v":
		fmt.Printf("loopctrl-desktop %s\n", version)
		return 0
	case "help", "--help", "-h":
		printUsage()
		return 0
	default:
		fmt.Fprintf(os.Stderr, "unknown command %q\n\n", args[0])
		printUsage()
		return 2
	}
}

func printUsage() {
	fmt.Print(`loopctrl-desktop — Unified LoopCtrl Desktop Client, Gateway & MCP Server

Usage:
  loopctrl-desktop [app]     [flags]   Launch cross-platform MyGo Desktop GUI (default)
  loopctrl-desktop daemon    [flags]   Run headless Gateway + MCP HTTP + Control API + WebMirror
  loopctrl-desktop mcp       [flags]   Run stdio MCP server (embedded or proxied to --mcp-url)
  loopctrl-desktop devices   [flags]   List discovered devices
  loopctrl-desktop relay     <cmd>     Manage self-hosted Relay (devices | enroll)
  loopctrl-desktop version             Print version
`)
}
