"""Check both device IPAs before local signing. Run with the artifact directory."""
from pathlib import Path
import plistlib
import struct
import sys
import zipfile


def check_binary(data, name):
    if data[:4] == bytes.fromhex("cafebabe"):
        for i in range(struct.unpack_from(">I", data, 4)[0]):
            cpu, sub, start, size = struct.unpack_from(">4I", data, 8 + 20*i)
            if cpu == 0x100000c and sub == 0:
                data = data[start:start+size]
                break
    magic, cpu, sub, _, count = struct.unpack_from("<5I", data)
    if (magic, cpu, sub) != (0xfeedfacf, 0x100000c, 0):
        raise ValueError(f"{name}: expected arm64")
    offset = 32
    for _ in range(count):
        cmd, length = struct.unpack_from("<II", data, offset)
        if cmd == 50:
            platform, minimum = struct.unpack_from("<II", data, offset + 8)
            print(name, "arm64 platform", platform, "minimum", hex(minimum))
            if platform != 2 or minimum > 26 << 16:
                raise ValueError(f"{name}: incompatible device binary")
            return
        offset += length
    raise ValueError(f"{name}: no build version")


for app, plugin in [("Stardive", "StardiveWidgets.appex"),
                    ("iCTRLUITests-Runner", "iCTRLUITests.xctest")]:
    if app == "iCTRLUITests-Runner" and sys.argv[2:] == ["--app-only"]:
        continue
    with zipfile.ZipFile(Path(sys.argv[1]) / (app + ".ipa")) as z:
        if z.testzip() or any(n.endswith(".mobileprovision") for n in z.namelist()):
            raise ValueError(f"{app}: corrupted archive or bundled profile")
        root = f"Payload/{app}.app/"
        for folder in (root, root + "PlugIns/" + plugin + "/"):
            info = plistlib.loads(z.read(folder + "Info.plist"))
            check_binary(z.read(folder + info["CFBundleExecutable"]), folder)
            version = tuple(map(int, info["MinimumOSVersion"].split(".")))
            if version > (26, 0, 0):
                raise ValueError(f"{folder}: plist requires {version}")
        if plugin.endswith(".xctest"):
            shim = root + "Frameworks/libXCTCompatShim.dylib"
            check_binary(z.read(shim), shim)
