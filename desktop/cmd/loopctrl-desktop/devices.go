package main

import (
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"net/http"
	"os"
	"strings"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/gateway"
)

func runDevices(args []string) int {
	fs := flag.NewFlagSet("devices", flag.ContinueOnError)
	ctrlURL := fs.String("control-url", "", "Query running daemon Control URL (e.g. http://127.0.0.1:17467)")
	ctrlToken := fs.String("control-token", "", "Bearer token for Control URL")
	useFake := fs.Bool("fake", false, "Include fake phone")
	useMDNS := fs.Bool("mdns", false, "Include mDNS LAN scan")
	relayURL := fs.String("relay-url", os.Getenv("LOOPCTRL_RELAY_URL"), "LoopCtrl Relay base URL")
	relayToken := fs.String("relay-token", envFirst("LOOPCTRL_RELAY_TOKEN", "LOOPCTRL_RELAY_OPERATOR_TOKEN"), "LoopCtrl Relay operator token")
	asJSON := fs.Bool("json", false, "Print JSON")
	var endpoints stringListFlag
	fs.Var(&endpoints, "device", "Explicit LoopCtrl phone endpoint (repeatable)")
	if err := fs.Parse(args); err != nil {
		return 2
	}

	var devs []gateway.DeviceView
	if *ctrlURL != "" {
		req, err := http.NewRequest(http.MethodGet, strings.TrimRight(*ctrlURL, "/")+"/api/v1/devices", nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		if *ctrlToken != "" {
			req.Header.Set("Authorization", "Bearer "+*ctrlToken)
		}
		resp, err := (&http.Client{Timeout: 10 * time.Second}).Do(req)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		defer resp.Body.Close()
		raw, _ := io.ReadAll(resp.Body)
		if resp.StatusCode != http.StatusOK {
			fmt.Fprintf(os.Stderr, "HTTP %d: %s\n", resp.StatusCode, string(raw))
			return 1
		}
		var out struct {
			Devices []gateway.DeviceView `json:"devices"`
		}
		if err := json.Unmarshal(raw, &out); err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		devs = out.Devices
	} else {
		providers, _, _ := buildProviders(*useFake, endpoints, *useMDNS, *relayURL, *relayToken)
		gw := gateway.New(gateway.Options{Providers: providers})
		defer gw.Close()
		devs = gw.Devices()
	}

	if *asJSON {
		b, _ := json.MarshalIndent(devs, "", "  ")
		fmt.Println(string(b))
		return 0
	}
	if len(devs) == 0 {
		fmt.Println("No devices found.")
		return 0
	}
	for _, d := range devs {
		fmt.Printf("%-20s  %-22s  %-7s  %-11s  %s\n", d.Info.ID, d.Info.Name, d.Info.Transport, d.Status, d.Info.Endpoint)
	}
	return 0
}
