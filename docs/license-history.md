# License history

This file records the upstream relicensing evidence. It is not a substitute
for legal advice.

## iCTRL relicensed under Apache-2.0

The iCTRL tree that LoopCtrl was split from was relicensed in:

- Commit: `f2521ec348a40d0cff49aa0ece42dd22c1091e10`
- Date: 2026-10-09
- Author: ethan
- Tag: `v1.32.0`

The commit message states:

> Relicense under Apache-2.0
>
> The AGPL followed from vendoring ldid for on-device signing. That code is
> gone, nothing in the tree derives from AGPL-licensed code (StikDebug inspired
> the DDI mounting, but DDIMounter is an independent implementation against the
> MIT idevice API), and there is a single copyright holder. Copies obtained
> under the AGPL stay AGPL; new versions are Apache-2.0.

## What this means

- `v1.32.0` and later trees are Apache-2.0.
- Tags published before the relicensing remain under the terms they were
  published with; `v1.16.0` is AGPL-3.0. Those terms do not change
  retroactively.
- The current LoopCtrl `NOTICE.md` attribution to iCTRL is required and should
  be kept.
- If iCTRL had contributors other than the single copyright holder, their
  permission should be recorded separately.
