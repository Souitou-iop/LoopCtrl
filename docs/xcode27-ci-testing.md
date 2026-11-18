# Xcode 27 CI Test Handoff

This branch is in a **test-first** phase. Do not continue feature work until
the CI build and the LoopCtrlKit tests pass, and the unsigned IPA has been
inspected.

## What CI can prove

The `xcode-27` GitHub-hosted runner is macOS 27 with Xcode 27.2 available.
The App workflow pins `/Applications/Xcode_27.2.app` and runs:

- `make ipa UNSIGNED=1`
- `xcodebuild test -scheme LoopCtrlKitTests -destination platform=macOS`
- IPA structure checks: embedded `LoopCtrlUITests.xctest`, bundled
  `loopctrl` CLI, no `embedded.mobileprovision`
- SHA-256 of the IPA
- upload of the unsigned IPA artifact

The relevant workflow is `.github/workflows/app.yml`, called by
`.github/workflows/ci.yml`.

## What CI cannot prove

GitHub-hosted runners have no attached iPhone. They cannot test:

- the CoreDevice tunnel (RSD / CoreDeviceProxy)
- Indigo HID buttons and touches
- remoteAXService and the AX tree
- the device display stream
- camera or microphone capture
- Device Hub or an Xcode debugging session

Those require a real iPhone and a Mac with Xcode 27. A self-hosted Mac runner
can cover them only with a physically connected, trusted test device; do not
run that runner for untrusted pull requests.

## Triggering the test

Use the private mirror for WIP branches; do not push this branch to the
public repository.

```bash
gh auth login
gh workflow list --repo "$PRIVATE_REPO"
gh workflow run ci.yml --repo "$PRIVATE_REPO" \
  --ref wip/loopctrl-2026-11-11
gh run list --repo "$PRIVATE_REPO" --workflow ci.yml --limit 5
gh run watch <run-id> --repo "$PRIVATE_REPO" --interval 30
```

Download the artifact after a green run:

```bash
gh run download <run-id> --repo "$PRIVATE_REPO" -n loopctrl-ipa
```

## Local equivalents

On a machine with Xcode 27.2:

```bash
xcodegen generate --quiet
make ipa UNSIGNED=1
xcodebuild test -project LoopCtrl.xcodeproj \
  -scheme LoopCtrlKitTests -destination platform=macOS -quiet
```

Xcode 26.7 can be used for a best-effort local compile, but it is not the
supported environment for the iOS 27 CoreDevice path. The project's runner
and private XCTest probes were validated against Xcode 27.1/27.2.

## Acceptance gate

All of the following must be true before the next development pass:

- the `CI` run is green;
- `LoopCtrlKitTests` passes;
- the artifact contains `Payload/LoopCtrl.app/PlugIns/LoopCtrlUITests.xctest/loopctrl`;
- no provisioning profile survived packaging;
- the IPA installs on the test iPhone;
- `device_info` reports the intended `control_engine`, and CoreDevice-specific
  behavior is checked separately on a real device.

If the build fails, record the run URL, the failing step, and the first
actionable compiler/test error. Do not mask failures by changing unrelated
code.
