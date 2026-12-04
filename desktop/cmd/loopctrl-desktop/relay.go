package main

import (
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"time"

	"github.com/Souitou-iop/LoopCtrl/desktop/internal/driver/loopctrl"
)

func runRelay(args []string) int {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: loopctrl-desktop relay <devices|enroll> [flags]")
		return 2
	}
	sub := args[0]
	fs := flag.NewFlagSet("relay "+sub, flag.ContinueOnError)
	relayURL := fs.String("relay-url", os.Getenv("LOOPCTRL_RELAY_URL"), "LoopCtrl Relay base URL")
	relayToken := fs.String("relay-token", os.Getenv("LOOPCTRL_RELAY_OPERATOR_TOKEN"), "LoopCtrl Relay operator token")
	org := fs.String("org", "", "Organization name shown on enrollment card")
	opName := fs.String("name", "LoopCtrl Desktop", "Operator display name")
	expiresIn := fs.Int("expires-in", 600, "Enrollment expiry seconds")
	if err := fs.Parse(args[1:]); err != nil {
		return 2
	}
	if *relayURL == "" {
		fmt.Fprintln(os.Stderr, "error: --relay-url or LOOPCTRL_RELAY_URL is required")
		return 2
	}

	rc := loopctrl.NewRelayClient(loopctrl.RelayConfig{
		BaseURL:              *relayURL,
		OperatorToken:        *relayToken,
		CFAccessClientID:     os.Getenv("CF_ACCESS_CLIENT_ID"),
		CFAccessClientSecret: os.Getenv("CF_ACCESS_CLIENT_SECRET"),
	})
	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
	defer cancel()

	switch sub {
	case "devices":
		devs, err := rc.ListDevices(ctx)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		b, _ := json.MarshalIndent(devs, "", "  ")
		fmt.Println(string(b))
		return 0

	case "enroll":
		opID, _, err := loopctrl.LoadOrCreateOperator("", *opName)
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		resp, err := rc.CreateEnrollment(ctx, loopctrl.EnrollmentRequest{
			Operators:    []loopctrl.RelayOperator{{Name: opID.Name, KeyID: opID.KeyID}},
			Organization: *org,
			ExpiresIn:    *expiresIn,
		})
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			return 1
		}
		b, _ := json.MarshalIndent(resp, "", "  ")
		fmt.Println(string(b))
		return 0

	default:
		fmt.Fprintf(os.Stderr, "unknown relay subcommand %q\n", sub)
		return 2
	}
}
