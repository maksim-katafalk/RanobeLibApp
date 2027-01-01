"""Render the production navigation styles in a disposable hosted CI simulator."""
import json
import pathlib
import platform
import subprocess
import time
import plistlib

def run(*args, timeout=30):
    return subprocess.check_output(["xcrun", *args], text=True, timeout=timeout).strip()

def check():
    # The first simctl call starts CoreSimulator on cold hosted Macs.
    print("Discovering iOS simulators", flush=True)
    listing = ("simctl", "list", "devices", "available", "-j")
    try:
        raw = run(*listing, timeout=120)
    except subprocess.TimeoutExpired:
        print("::warning::Simulator discovery timed out, retrying once", flush=True)
        raw = run(*listing, timeout=120)
    devices = json.loads(raw)["devices"]
    phones = [(runtime, d) for runtime, rows in devices.items() if ".iOS-" in runtime
              for d in rows if d["name"].startswith("iPhone") and d["state"] == "Shutdown"]
    if not phones:
        print("Navigation simulator unavailable on this runner")
        return
    runtime, device = max(phones, key=lambda entry: (entry[0], entry[1]["name"]))
    print("Navigation simulator", runtime, device["name"], flush=True)
    udid = device["udid"]
    app = pathlib.Path("build/NavigationChecks.app").resolve()
    app.mkdir(exist_ok=True)
    bundle = "app.ranobelib.NavigationChecks"
    (app/"Info.plist").write_bytes(plistlib.dumps(dict(
        CFBundleIdentifier=bundle, CFBundleExecutable=app.stem, CFBundleName=app.stem,
        CFBundlePackageType="APPL", CFBundleVersion="1", CFBundleShortVersionString="1.0",
        UIDeviceFamily=[1], MinimumOSVersion="18.0", UILaunchScreen={},
        UIApplicationSceneManifest=dict(UIApplicationSupportsMultipleScenes=False))))
    run("--sdk", "iphonesimulator", "swiftc", "-sdk", run("--sdk", "iphonesimulator", "--show-sdk-path"),
        "-target", platform.machine()+"-apple-ios18.0-simulator", "-parse-as-library", "-DNAVIGATION_TESTS",
        "OLED.swift", "NavigationChecks.swift", "-o", str(app/app.stem), timeout=80)
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True)
    try:
        # A cold hosted Mac may report "booted" while the simulator is still
        # starting the installation service. Bound that first install separately.
        started = time.monotonic()
        run("simctl", "bootstatus", udid, "-b", timeout=240)
        print(f"Simulator booted in {time.monotonic()-started:.1f}s. Installing navigation fixture", flush=True)
        run("simctl", "install", udid, str(app), timeout=135)
        print("Navigation fixture installed", flush=True)
        data = pathlib.Path(run("simctl", "get_app_container", udid, bundle, "data"))
        print(run("simctl", "launch", udid, bundle, timeout=70), flush=True)
        path = data/"Documents"/"result.txt"
        for _ in range(60):
            if path.exists():
                lines = path.read_text().splitlines()
                print(*lines, sep="\n", flush=True)
                if len(lines) != 4 or any(not r.startswith("PASS") for r in lines):
                    raise SystemExit("Navigation rendering check failed")
                return
            time.sleep(1)
        raise SystemExit("Navigation fixture did not report results")
    finally:
        # Cleanup on this ephemeral runner must not obscure the test result.
        try:
            subprocess.run(["xcrun", "simctl", "shutdown", udid], timeout=30, check=True)
        except subprocess.SubprocessError as error:
            print(f"::warning::Simulator cleanup incomplete ({type(error).__name__})")

if __name__ == "__main__":
    check()
