"""Write Mini.app/Contents/Info.plist for the mini-appkit example (run from examples/mini-appkit)."""
import os
import plistlib

os.makedirs("Mini.app/Contents/MacOS", exist_ok=True)
p = {
    "CFBundleExecutable": "Mini",
    "CFBundleIdentifier": "com.example.mini",
    "CFBundleName": "Mini",
    "CFBundleDisplayName": "Mini Mac Test",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": "1.0",
    "CFBundleVersion": "1",
    "LSMinimumSystemVersion": "14.0",
    "NSPrincipalClass": "NSApplication",
    "LSApplicationCategoryType": "public.app-category.action-games",
}
with open("Mini.app/Contents/Info.plist", "wb") as f:
    plistlib.dump(p, f)
print("wrote Mini.app/Contents/Info.plist")
