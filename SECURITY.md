# Security and distribution

LoopCtrl is a **sideload-only developer tool**. It is not distributed through
the App Store and cannot be: the iOS app uses private XCTest/SpringBoard APIs,
mounts a Developer Disk Image, and loads an embedded XCTest bundle in-process.
Those are developer-only mechanisms, not public App Store APIs.

- Use LoopCtrl only on devices you own or are explicitly authorized to test.
- Automating a third-party app may violate that app's terms of service. You are
  responsible for how you use the automation API.
- The relay and Headscale transport are end-to-end encrypted; the relay
  operator cannot decrypt request bodies, but can see connection metadata.
  See the Security model in the READMEs.
- No warranty. LoopCtrl is licensed under Apache-2.0; see `LICENSE` and
  `NOTICE.md`.
- Report security issues privately to the maintainer. Do not open a public
  issue containing exploit details or credentials.
