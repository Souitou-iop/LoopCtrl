#!/usr/bin/env python3
"""Write the PNG icons derived from the LoopCtrl app icon.

The app icon itself is LoopCtrlApp/AppIcon.icon, an Icon Composer document
(Xcode 26+ compiles it into Assets.car, including the fallback images for
older iOS). Edit it in Icon Composer, then export the iOS "Default" rendition
at 1024 px over Config/AppIcon-iOS-1024.png and run this script.

The export carries the rounded-square mask as alpha. iOS composites a
transparent icon on black and applies its own mask, so the export is
flattened onto white (the icon's own fill) first. Writes:

  - Config/RemoteIcon/AppIcon180.png (the /remote page's 180x180 icon)
  - LoopCtrlKit/RemoteIcon.swift (that icon, base64-inlined for /remote)
  - LoopCtrlApp/Assets.xcassets/AppIconDisplay.imageset (the export as is, mask
    included, at 512 px: the home screen shows the icon at 112 pt, and the
    compiled app icon only hands out its 120 px fallback)

    python3 generate_icon.py   # needs Pillow
"""
import base64
from pathlib import Path

from PIL import Image

REPO = Path(__file__).resolve().parent
EXPORT = REPO / "Config/AppIcon-iOS-1024.png"
FLAT = REPO / "Config/AppIcon-1024.png"
BACKGROUND = (255, 255, 255)
DISPLAY_DIR = REPO / "LoopCtrlApp/Assets.xcassets/AppIconDisplay.imageset"
DISPLAY_SIZE = 512
DISPLAY_CONTENTS = """\
{
  "images" : [
    {
      "filename" : "AppIconDisplay.png",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
REMOTE_ICON_DIR = REPO / "Config/RemoteIcon"
REMOTE_ICON_PNG = REMOTE_ICON_DIR / "AppIcon180.png"
REMOTE_ICON_SWIFT = REPO / "LoopCtrlKit/RemoteIcon.swift"
REMOTE_ICON_TEMPLATE = """\
import Foundation

/// Home Screen icon for the /remote page (GET /remote/icon.png): the app's
/// 180×180 icon, Config/RemoteIcon/AppIcon180.png, inlined like the
/// page itself so the server needs no bundle resources.
enum RemoteIcon {
    static let png: Data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters) ?? Data()

    private static let base64 = \"\"\"
%s
\"\"\"
}
"""


def main() -> None:
    rgba = Image.open(EXPORT).convert("RGBA").resize((1024, 1024), Image.LANCZOS)
    flat = Image.new("RGB", rgba.size, BACKGROUND)
    flat.paste(rgba, mask=rgba.split()[3])
    flat.save(FLAT, "PNG", optimize=True)
    print(f"✅ {FLAT.relative_to(REPO)}")

    DISPLAY_DIR.mkdir(exist_ok=True)
    rgba.resize((DISPLAY_SIZE, DISPLAY_SIZE), Image.LANCZOS).save(
        DISPLAY_DIR / "AppIconDisplay.png", "PNG", optimize=True)
    (DISPLAY_DIR / "Contents.json").write_text(DISPLAY_CONTENTS)
    print(f"✅ {DISPLAY_DIR.relative_to(REPO)}")

    REMOTE_ICON_DIR.mkdir(exist_ok=True)
    rgba.resize((180, 180), Image.LANCZOS).save(REMOTE_ICON_PNG, "PNG", optimize=True)
    print(f"✅ {REMOTE_ICON_PNG.relative_to(REPO)}")

    b64 = base64.b64encode(REMOTE_ICON_PNG.read_bytes()).decode()
    lines = "\n".join(b64[i:i + 100] for i in range(0, len(b64), 100))
    REMOTE_ICON_SWIFT.write_text(REMOTE_ICON_TEMPLATE % lines)
    print(f"✅ {REMOTE_ICON_SWIFT.relative_to(REPO)}")


if __name__ == "__main__":
    main()
